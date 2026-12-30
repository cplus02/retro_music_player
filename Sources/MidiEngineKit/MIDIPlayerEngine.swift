// SPDX-License-Identifier: GPL-3.0-or-later
// MIDIPlayerEngine facade actor — state machine, latest-wins loads,
// candidate isolation, transport/mixer, queries, streams (§2.3, §7.4).
//
// MIDIPlayerEngine is control-side only: it prepares everything (parse → prescan → route →
// engines → keyframes → backends) and drives AudioEngine's RT core exclusively through
// AudioCommands (results return via completions). Actor methods suspend (never
// block), so background loads interleave with live transport (§2.3 latest-wins
// requires exactly this: controls act on the current generation mid-load).
//
// Key contracts (see SequencerEngine–PlaybackClock worklogs for rationale):
// - Payload retention: MIDIPlayerEngine holds current + previous payloads; the previous
//   drops only after its retirement completion (nothing deallocs on RT).
// - Synthetic resets: every song's streams get per-port reset inputs prepended
//   (unless the file sets up within 480 ticks) — establishes FluidSynthBackend drums and
//   default selections, and cleans narrow-gate-reused backends. Without this,
//   setup-less files would play drums as piano.
// - Transport survives commits (SequencerEngine preserves); mutes/solos clear (MIDIPlayerEngine
//   explicitly unmutes the previous set post-commit).
// - Pacing: seeks/folds needing MT-32 digest go through the command channel gate (MT32Backend
//   implements; Phase 1 backends never pace — the default gate resumes
//   immediately, which is correct, not a stub).

import Foundation
import MidiAudio
import MidiBackends
import MidiCompat
import MidiEngineCore
import MidiSequencer
import Synchronization

/// Small async mutex for hot swaps (control-side only; actor reentrancy
/// would otherwise let two handoffs interleave).
private final class SoundFontSwapLock: @unchecked Sendable {
    private struct State {
        var busy = false
        var waiters: [CheckedContinuation<Void, Never>] = []
    }
    private let state = Mutex(State())

    func acquire() async {
        await withCheckedContinuation { continuation in
            let acquired = state.withLock { state -> Bool in
                if !state.busy {
                    state.busy = true
                    return true
                }
                state.waiters.append(continuation)
                return false
            }
            if acquired { continuation.resume() }
        }
    }

    func release() {
        let next = state.withLock { state -> CheckedContinuation<Void, Never>? in
            if state.waiters.isEmpty {
                state.busy = false
                return nil
            }
            return state.waiters.removeFirst()
        }
        next?.resume()
    }
}

public actor MIDIPlayerEngine {
    private let audio: AudioEngine
    private let publisher: TelemetryPublisher
    private var soundFontProfile: SoundFontProfile
    private var pacingGate: any PacingGate
    private let startAudio: Bool
    /// Serializes manual pumps (tests + the MT32PacingGate share it).
    private nonisolated let pumpLock = NSLock()
    /// Render core alias for the nonisolated test pump (AudioEngine's core is
    /// Sendable; the pump must not serialize behind actor work — completions
    /// flow from render, so an isolated pump deadlocks `load` headless).
    private nonisolated let unsafeCore: EngineRenderCore
    /// Runs this actor's isolated code on its own thread: `runCommand` waits
    /// synchronously for the render thread, and that wait must never occupy
    /// a cooperative-pool thread (see DedicatedThreadExecutor).
    private let executor = DedicatedThreadExecutor()
    public nonisolated var unownedExecutor: UnownedSerialExecutor {
        executor.asUnownedSerialExecutor()
    }
    deinit {
        executor.stop()
        // End the telemetry streams so consumers' loops terminate.
        let publisher = publisher
        Task { await publisher.finish() }
    }

    private var state: MIDIPlayerState = .idle
    private var generation: UInt64 = 0
    private var current: ActiveSong?
    private var candidateTask: Task<ActiveSong, Error>?
    private var candidateGeneration: UInt64 = 0
    /// Only this seek may resume the render core after awaiting hardware pacing.
    private var pacedSeek: UInt64?
    private var updateHandlerSet = false
    /// Test seam: awaited at prepare start (revoke-timing tests hold it).
    private var prepareGate: (@Sendable () async -> Void)?

    // Retained settings (spec matrix: these survive across songs).
    private var savedSelection: BackendSelection = .automatic
    private var savedLoopMode: LoopMode = .off
    private var savedTranspose: Int8 = 0
    private var savedTempoScale: Double = 1.0
    private var savedStandardOverride: MIDIStandard?
    /// The loaded song's own standard (playlist override). Never saved; a new
    /// load replaces it, and nil means "follow the global lock / detection".
    private var liveSongStandard: MIDIStandard?
    /// What the current song actually interprets with: song override, then
    /// the global lock, then detection (nil).
    private var effectiveStandardOverride: MIDIStandard? {
        liveSongStandard ?? savedStandardOverride
    }
    private var savedMT32ROMDirectory: URL?
    private var savedMT32MachineID: String?
    /// User-selected WOPL bank for ymf262 (nil = bundled DMXOPL
    /// builtin, ymfmidi model; a selected file keeps the AIL model).
    private var savedOplBankPath: String?
    /// OPL3 synthesis mode for ymf262 (default `.professional`); stored
    /// only, applied on the next load / rebuild (see `setOplMode`).
    private var savedOplMode: OPL3Mode = .professional
    /// FluidSynth options (default `.default`); stored only, applied
    /// on the next load / rebuild (see `setFluidSynthOptions`).
    private var savedFluidOptions: FluidSynthOptions = .default
    /// Last fold-pacing freeze ID for which a resume waiter was spawned (§6.4).
    /// Keyed by monotonic ID (not a boolean rising edge) so consecutive fast
    /// folds that complete and re-freeze between telemetry polls never deadlock.
    private var handledPacingFreezeID: UInt64 = 0
    /// Render callbacks unavailable (sleep/device loss): commands fail
    /// fast with audioDeviceUnavailable instead of stalling on timeouts.
    /// Cleared by wake, unload, or a successful audio start.
    private var deviceDown = false
    /// Master gain set while the render shell was not running (applied by
    /// `ensureAudio` once it starts; see `setMasterGainDB`).
    private var pendingMasterGain: Float?
    public private(set) var mixerSettings = MixerSettings()
    private var pendingMixer: MixerSnapshot?
    /// Orphan completions skipped by `awaitCompletion` (test visibility).
    private var staleCompletionsDiscarded = 0
    /// Channel mute/solo state (value on the actor; see `Mixer.swift`).
    private var mixer = Mixer()
    /// SoundFont hot-swap/MT-32 ROM/setBackend hot-swap coordination (latest-wins + serialized handoff).
    private var soundFontEditGeneration: UInt64 = 0
    private var mt32EditGeneration: UInt64 = 0
    private var backendEditGeneration: UInt64 = 0
    /// §5 dynamic SoundFont fallback: one control-side pin/apply at a time.
    private var servicingPendingPresets = false
    /// Slot-0 synth a failed preset service left released while the device
    /// was down; re-acquired on the next device-back event.
    private var pendingReacquire: (backend: FluidSynthBackend, songGeneration: UInt64)?
    /// Test seam: fails the preset service right after the synth was
    /// released, so the diagnostic + re-acquire path is testable.
    private var presetServiceFailure = false
    private let hotSwapLock = SoundFontSwapLock()
    private var soundFontSwapGate: (@Sendable () async -> Void)?
    private var mt32SwapGate: (@Sendable () async -> Void)?
    private var soundFontSwapBudgetLimit: Int?
    private var mt32HandoffFailure = false
    /// Backend construction (live by default; tests inject a factory
    /// carrying a fake MT-32 emulator — ROM-free MT-32 integration tests).
    private let backendFactory: any BackendFactory

    /// - Parameter startAudio: false keeps AVAudioEngine untouched (headless
    ///   tests pump `core` manually; production always passes true).
    public init(
        soundFontProfile: SoundFontProfile = SoundFontProfile(defaultStack: []),
        pacingGate: (any PacingGate)? = nil,
        startAudio: Bool = true,
        fluidOptions: FluidSynthOptions = .default
    ) {
        self.audio = AudioEngine()
        self.unsafeCore = audio.core
        self.publisher = TelemetryPublisher(core: audio.core)
        self.soundFontProfile = soundFontProfile
        self.pacingGate = pacingGate ?? ImmediatePacingGate()
        self.backendFactory = LiveBackendFactory()
        self.startAudio = startAudio
        self.savedFluidOptions = fluidOptions
        Task { await publisher.start() }
        audio.onDeviceEvent = { [weak self] event in
            Task { await self?.noteDeviceEvent(event) }
        }
    }

    init(
        soundFontProfile: SoundFontProfile = SoundFontProfile(defaultStack: []),
        pacingGate: (any PacingGate)? = nil,
        backendFactory: any BackendFactory,
        startAudio: Bool = true,
        fluidOptions: FluidSynthOptions = .default
    ) {
        self.audio = AudioEngine()
        self.unsafeCore = audio.core
        self.publisher = TelemetryPublisher(core: audio.core)
        self.soundFontProfile = soundFontProfile
        self.pacingGate = pacingGate ?? ImmediatePacingGate()
        self.backendFactory = backendFactory
        self.startAudio = startAudio
        self.savedFluidOptions = fluidOptions
        Task { await publisher.start() }
        audio.onDeviceEvent = { [weak self] event in
            Task { await self?.noteDeviceEvent(event) }
        }
    }

    // MARK: - Load (latest-wins, candidate isolation, §7.4 commit)

    /// Clears the candidate reference only when it still belongs to
    /// `expectedGeneration`. A superseded load unwinding after a newer
    /// load/unload installed its own candidate must not clear that
    /// candidate (the reference also gates pending-preset servicing).
    private func clearCandidateTask(ifGenerationIs expectedGeneration: UInt64) {
        guard candidateGeneration == expectedGeneration else { return }
        candidateTask = nil
        candidateGeneration = 0
    }

    /// Loads a song (latest-wins: supersedes any uncommitted candidate, which
    /// fails with `.cancelled`; late completions never resurrect).
    public func load(url: URL, options: LoadOptions = LoadOptions()) async throws {
        try Task.checkCancellation()
        // Load params update the retained settings (§2.3: params ride in;
        // nil keeps the saved value — clearing a lock needs setStandardOverride).
        if let transpose = options.transpose {
            savedTranspose = min(12, max(-12, transpose))
        }
        if let scale = options.tempoScale {
            savedTempoScale = min(4, max(0.25, scale))
        }
        if let loop = options.loopMode { savedLoopMode = loop }
        if let backend = options.backend { savedSelection = backend }
        if let locked = options.standardOverride { savedStandardOverride = locked }
        let selection = options.backend ?? savedSelection
        // Single-song override > global lock > detection. `songStandard` is
        // per-load only: it must not stick to the next song.
        let locked = options.songStandard ?? options.standardOverride ?? savedStandardOverride
        if !updateHandlerSet {
            updateHandlerSet = true
            await publisher.setUpdateHandler { [weak self] update in
                Task { await self?.noteTransportUpdate(update) }
            }
        }
        generation += 1
        let myGeneration = generation
        candidateTask?.cancel()
        candidateTask = nil
        if current == nil {
            transition(to: .loading)
        }
        let profile = soundFontProfile
        // FluidSynth's MTS tables are shared by all ports in a synth. A
        // port reset cannot erase them, so never lend this song's instance
        // to a different song if it could have received a tuning message.
        let mayHaveChangedTuning =
            current?.backendIDs.first == .fluidsynth
            && current?.streams.contains(where: { stream in
                stream.contains { event in
                    if case .sysEx(_, .mtsPassthrough, _) = event.input { return true }
                    return false
                }
            }) == true
        let liveBackends = mayHaveChangedTuning ? nil : current?.backends
        let liveIDs = current?.backendIDs
        let liveStacks = current?.stackPaths
        let liveCatalogs = current?.catalogs
        let liveDLS = current?.embeddedDLS
        // Bug 2 (v1.8): LoadOptions ROM values are per-song overrides only.
        // Never fold them into the saved settings (setMT32ROM owns those).
        let mt32ExplicitROMOverride =
            options.mt32ROMDirectory != nil || options.mt32MachineID != nil
        let mt32ROMDirectory = options.mt32ROMDirectory ?? savedMT32ROMDirectory
        let mt32MachineID = options.mt32MachineID ?? savedMT32MachineID
        let oplBankPath = savedOplBankPath
        let oplMode = savedOplMode
        let effectiveFluidOptions = options.fluidOptions ?? savedFluidOptions
        let task = Task<ActiveSong, Error> {
            var song = try await Self.prepare(
                url: url, options: options, selection: selection, lockedStandard: locked,
                generation: myGeneration, profile: profile, liveBackends: liveBackends,
                liveIDs: liveIDs, liveStacks: liveStacks, liveCatalogs: liveCatalogs,
                liveDLS: liveDLS, gate: prepareGate,
                mt32ROMDirectory: mt32ROMDirectory, mt32MachineID: mt32MachineID,
                mt32ExplicitROMOverride: mt32ExplicitROMOverride,
                backendFactory: backendFactory,
                oplBankPath: oplBankPath, oplMode: oplMode,
                fluidOptions: effectiveFluidOptions
            )
            song.generation = myGeneration
            return song
        }
        candidateTask = task
        candidateGeneration = myGeneration
        var song: ActiveSong
        do {
            song = try await task.value
        } catch {
            // Abandoned load (§2.3: failures only surface from load() — first
            // loads return to idle, live songs keep their state; never stuck
            // in loading, never failed without an active song).
            clearCandidateTask(ifGenerationIs: myGeneration)
            if myGeneration == generation, current == nil {
                transition(to: .idle)
            }
            if error is CancellationError {
                throw EngineError.cancelled
            }
            throw error
        }
        clearCandidateTask(ifGenerationIs: myGeneration)
        // v1.7 A3: a Profile edit that saved while this candidate was still
        // preparing does not revoke the load; re-prepare once with the latest
        // saved profile, then commit.
        if options.soundFonts == nil,
            song.backendIDs.first == .fluidsynth || song.backendIDs.first == .emu88
        {
            var reattempts = 0
            do {
                while song.soundFontProfileUsed != soundFontProfile, reattempts < 2 {
                    let latest = soundFontProfile
                    song = try await Self.prepare(
                        url: url, options: options, selection: selection, lockedStandard: locked,
                        generation: myGeneration, profile: latest, liveBackends: liveBackends,
                        liveIDs: liveIDs, liveStacks: liveStacks, liveCatalogs: liveCatalogs,
                        liveDLS: liveDLS, gate: nil,
                        mt32ROMDirectory: mt32ROMDirectory, mt32MachineID: mt32MachineID,
                        mt32ExplicitROMOverride: mt32ExplicitROMOverride,
                        backendFactory: backendFactory,
                        oplBankPath: oplBankPath, oplMode: oplMode,
                        fluidOptions: options.fluidOptions ?? savedFluidOptions
                    )
                    song.generation = myGeneration
                    reattempts += 1
                }
            } catch {
                if myGeneration == generation, current == nil {
                    transition(to: .idle)
                }
                if error is CancellationError {
                    throw EngineError.cancelled
                }
                throw error
            }
        }
        // A bank or mode change during preparation must reach the committed FM instance.
        if song.backendIDs.first == .ymf262 {
            do {
                var preparedBankPath = oplBankPath
                while song.oplMode != savedOplMode || preparedBankPath != savedOplBankPath {
                    guard myGeneration == generation else { throw EngineError.cancelled }
                    let latestMode = savedOplMode
                    let latestBankPath = savedOplBankPath
                    song = try await Self.prepare(
                        url: url, options: options, selection: selection, lockedStandard: locked,
                        generation: myGeneration, profile: soundFontProfile,
                        liveBackends: liveBackends,
                        liveIDs: liveIDs, liveStacks: liveStacks, liveCatalogs: liveCatalogs,
                        liveDLS: liveDLS, gate: nil,
                        mt32ROMDirectory: mt32ROMDirectory, mt32MachineID: mt32MachineID,
                        mt32ExplicitROMOverride: mt32ExplicitROMOverride,
                        backendFactory: backendFactory,
                        oplBankPath: latestBankPath, oplMode: latestMode,
                        fluidOptions: options.fluidOptions ?? savedFluidOptions
                    )
                    song.generation = myGeneration
                    preparedBankPath = latestBankPath
                }
            } catch {
                if myGeneration == generation, current == nil {
                    transition(to: .idle)
                }
                if error is CancellationError {
                    throw EngineError.cancelled
                }
                throw error
            }
        }
        // A FluidSynth options change during preparation must reach the committed instance.
        if options.fluidOptions == nil, song.backendIDs.first == .fluidsynth {
            do {
                while song.fluidOptions != savedFluidOptions {
                    guard myGeneration == generation else { throw EngineError.cancelled }
                    let latestFluidOptions = savedFluidOptions
                    song = try await Self.prepare(
                        url: url, options: options, selection: selection, lockedStandard: locked,
                        generation: myGeneration, profile: soundFontProfile,
                        liveBackends: liveBackends,
                        liveIDs: liveIDs, liveStacks: liveStacks, liveCatalogs: liveCatalogs,
                        liveDLS: liveDLS, gate: nil,
                        mt32ROMDirectory: mt32ROMDirectory, mt32MachineID: mt32MachineID,
                        mt32ExplicitROMOverride: mt32ExplicitROMOverride,
                        backendFactory: backendFactory,
                        oplBankPath: oplBankPath, oplMode: oplMode,
                        fluidOptions: latestFluidOptions
                    )
                    song.generation = myGeneration
                }
            } catch {
                if myGeneration == generation, current == nil {
                    transition(to: .idle)
                }
                if error is CancellationError {
                    throw EngineError.cancelled
                }
                throw error
            }
        }
        guard myGeneration == generation else {
            throw EngineError.cancelled  // revoked while preparing (never resurrect)
        }
        if case .fixed(.ymf262) = selection, song.backendIDs.first != .ymf262 {
            savedSelection = .fixed(.ymf262)
        }
        // Commit awaits completions, which flow from render — the engine must
        // be running first (boots paused: silence until play(); headless tests
        // no-op here and pump manually). Without this, first load stalls ~25 s
        // on command timeouts (caught by midi-cli play).
        do {
            try ensureAudio()
            try await commit(song, standard: options.songStandard)
        } catch {
            if myGeneration == generation, current == nil {
                transition(to: .idle)
            }
            throw error
        }
        // A newer candidate alone does not displace this committed song.
        guard current?.generation == myGeneration else { throw EngineError.cancelled }
        if options.trimLeadingSilence {
            try await trimLeadingSilence()
        }
    }

    /// Cancels everything and returns to idle (AudioEngine clears + flatlines p.8).
    public func unload() async {
        generation += 1
        pacedSeek = nil
        candidateTask?.cancel()
        candidateTask = nil
        mixer.clear()
        // An unanswered command may still execute later. Do not tear down
        // its resources while a render callback owns them.
        var canDetach = deviceDown
        if !deviceDown, let sequence = audio.core.commands.post(
            .unload, generation: generation, timeout: 5)
        {
            canDetach = awaitCompletion(sequence: sequence, timeout: 5)
        }
        if canDetach { try? audio.core.detachStoppedSong() }
        deviceDown = false
        pendingReacquire = nil
        adoptPacingGate(for: [])
        current = nil
        liveSongStandard = nil
        transition(to: .idle)
    }

    /// Offline WAV render: builds a fresh candidate with an independent
    /// backend stack (never the live synth — export must not disturb playback)
    /// and renders it through PlaybackClock's exporter. The blocking render loop runs
    /// in a detached background task; the actor only prepares.
    /// Generation 0: export never commits. A specified
    /// `loadOptions.playbackSource` that preparation could not apply
    /// throws `PlaybackSourceUnavailableError` (no file is written)
    /// rather than rendering the fallback routing.
    public func renderOffline(
        url: URL, loadOptions: LoadOptions, to outputURL: URL,
        exportOptions optionsIn: ExportOptions, oplSettings: OPL3Settings? = nil
    ) async throws {
        var stagedOptions = optionsIn
        if stagedOptions.applySoundStage, stagedOptions.mixerSettings == nil {
            stagedOptions.mixerSettings = mixerSettings  // snapshot at export start
        }
        let exportOptions = stagedOptions
        let selection = loadOptions.backend ?? savedSelection
        let locked =
            loadOptions.songStandard ?? loadOptions.standardOverride
            ?? savedStandardOverride
        let effectiveOplSettings =
            oplSettings
            ?? OPL3Settings(
                mode: savedOplMode, bankPath: savedOplBankPath)
        let song = try await Self.prepare(
            url: url, options: loadOptions, selection: selection, lockedStandard: locked,
            generation: 0, profile: soundFontProfile, liveBackends: nil,
            liveIDs: nil, liveStacks: nil, liveCatalogs: nil, liveDLS: nil,
            mt32ROMDirectory: loadOptions.mt32ROMDirectory ?? savedMT32ROMDirectory,
            mt32MachineID: loadOptions.mt32MachineID ?? savedMT32MachineID,
            mt32ExplicitROMOverride:
                loadOptions.mt32ROMDirectory != nil || loadOptions.mt32MachineID != nil,
            backendFactory: backendFactory,
            oplBankPath: effectiveOplSettings.bankPath, oplMode: effectiveOplSettings.mode,
            fluidOptions: loadOptions.fluidOptions ?? savedFluidOptions
        )
        // A specified per-song source must render as specified: preparation
        // falls back to the surrounding routing when it cannot apply the
        // request (invalid string, unavailable exact model/backend), and
        // live playback keeps that fallback — but an offline file must
        // never silently contain another source's audio, so reject here,
        // before the exporter touches the output path.
        let playbackRequest = PlaybackSourceRequest.parse(loadOptions.playbackSource)
        if playbackRequest != .none {
            let modelMatches =
                playbackRequest.modelID == nil
                || song.playbackModelID == playbackRequest.modelID
            guard !song.playbackFellBack,
                song.playbackBackend == playbackRequest.backendID,
                song.backendIDs.first == playbackRequest.backendID,
                modelMatches
            else {
                throw PlaybackSourceUnavailableError(
                    requested: song.playbackSourceRaw ?? loadOptions.playbackSource ?? "",
                    backendID: playbackRequest.backendID)
            }
        }
        let payload = song.makeCommitPayload()
        // Export backends need the song arena too (raw SysEx + MTS handles
        // resolve against it; without this, exports silently drop SysEx).
        for backend in song.backends {
            (backend as? ArenaConsumingBackend)?.setActiveArena(song.arena)
        }
        // run the blocking loop off-actor so the facade stays
        // responsive (pause/seek/load act immediately mid-export). The
        // detached job neither inherits the caller's cancellation nor wakes
        // a waiter when cancelled, so cancellation is forwarded explicitly:
        // onCancel fires the moment the caller cancels, and the exporter
        // surfaces CancellationError at the next 4096-frame block.
        let job = Task.detached(priority: .userInitiated) {
            try OfflineAudioExporter.export(
                payload: payload, to: outputURL, options: exportOptions
            )
        }
        return try await withTaskCancellationHandler {
            try await job.value
        } onCancel: {
            job.cancel()
        }
    }

    private func applyRetainedTransport() throws {
        // Retained transport re-applied (idempotent: SequencerEngine preserves across
        // adopts, so this only matters for the first song — uniform anyway).
        try runCommand(.transpose(savedTranspose))
        try runCommand(.tempoScale(savedTempoScale))
        try runCommand(.loopMode(savedLoopMode))
        // Mutes/solos clear on song change (destinations may differ): unmute
        // whatever the previous song muted, then drop the sets.
        for key in mixer.mutedKeys {
            try runCommand(.mute(Mixer.channelMute(from: key, enabled: false)))
        }
        for key in mixer.soloKeys {
            try runCommand(.solo(Mixer.channelMute(from: key, enabled: false)))
        }
        mixer.clear()
    }

    private func commit(_ song: ActiveSong, standard: MIDIStandard?) async throws {
        for case let mu as MU2000Backend in song.backends { mu.startStreaming() }
        // Land stopped (§2.3: every load ends in ready, never auto-playing —
        // pause BEFORE the swap so not one block of the new song sounds).
        // (AudioEngine's RT commit itself swaps-and-continues by contract; the stop
        // is MIDIPlayerEngine's Facade-level decision, not the render core's.)
        try runCommand(.pause, timeout: 5)
        if pacedSeek != nil {
            // The pause acknowledgement is a barrier: finish the deferred seek
            // reservation on RT before replacing its song while stopped.
            try runCommand(.resumeFromPacing)
            pacedSeek = nil
        }
        if let snapshot = pendingMixer {
            try runCommand(.setMixer(snapshot))
            pendingMixer = nil
        }
        do {
            try audio.core.commitPausedSong(song.makeCommitPayload(), arena: song.arena)
        } catch {
            if state == .playing { try? runCommand(.play) }
            throw EngineError.audioDeviceUnavailable
        }
        // The exclusive gate already retired the previous slots on this thread.
        // Keep the new owner even if a subsequent device command fails.
        current = song
        liveSongStandard = standard
        pendingReacquire = nil
        adoptPacingGate(for: song.backends)
        do {
            try applyRetainedTransport()
        } catch {
            transition(to: .failed(.audioDeviceUnavailable))
            throw error
        }
        state = .ready
        await publisher.adoptReadySong(
            generation: song.generation, enrichment: song.telemetryEnrichment()
        )
    }

    /// Swaps the pacing gate for the adopted backends (MT-32 songs wait on
    /// the real drain; everything else resumes immediately). The pump lets
    /// ready/no-callback seeks drive renders themselves (device untouched).
    private func adoptPacingGate(for backends: [any AudioSynthBackend]) {
        guard backends.contains(where: { $0 is PacingBackend }) else {
            pacingGate = ImmediatePacingGate()
            return
        }
        pacingGate = MT32PacingGate(
            backends: backends,
            isCallbackRunning: { [audio] in audio.isRunning },
            pump: { [weak self] in self?.pumpRender(frames: 4096) }
        )
    }

    /// §7.4 handoff shared by SoundFont hot-swap/MT-32 ROM/setBackend: release → acquire → optional
    /// routing/tracker submit → adoptLoopData → Chase. `candidate` is a
    /// provisional ActiveSong carrying the new backend + rebuilt tables.
    /// Any failure rolls the released old instance back in and re-chases it;
    /// `current` and saved settings stay untouched until the caller commits.
    private enum HandoffOutcome {
        case committed
        case supersededBySongChange
        case supersededByUnload
    }

    private func handoffBackend(
        from old: ActiveSong, to candidate: inout ActiveSong,
        pacingIsMT32: Bool, newRouting: PortRouting?, newTracker: ActiveNoteTracker?,
        scSeek: (segment: Int, tick: UInt32, resume: Bool)? = nil
    ) async throws -> HandoffOutcome {
        let position = audio.core.currentTransportUpdate().position
        let segment = scSeek?.segment ?? position.segment
        let tick = scSeek?.tick ?? UInt32(max(0, position.tick))
        let sc = candidate.backends.first as? Emu88Backend
        let resumeSC = sc != nil && state == .playing && (scSeek?.resume ?? true)
        if let sc {
            guard let index = candidate.prepared.segments.firstIndex(where: { $0.index == segment })
            else { throw EngineError.invalidSequenceIndex(segment) }
            // Only stream zero omits its leading setup packets. A single-segment
            // backend switch already preloaded them inside the fallback guard.
            if index == 0, scSeek != nil || candidate.prepared.segments.count > 1 {
                try sc.preload(song: candidate.prepared, arena: candidate.arena, forRestore: true)
            }
            try sc.restorePackets(candidate.streams[index], before: tick, arena: candidate.arena)
        }
        // MT-32 fresh device: send the song's setup (custom timbres etc.) now,
        // silently and faster than real time, while the candidate is still
        // exclusive — exactly what `load` does. Left to the seek below, the
        // transport would sit frozen until the wire pacing drained in real
        // time (~15 s on a timbre-heavy song, e.g. stuck at 0:00 after
        // switching the control ROM). The seek's diff then only adds what
        // the setup did not already cover.
        if pacingIsMT32,
            let segmentPosition = candidate.prepared.segments.firstIndex(
                where: { $0.index == position.segment }),
            segmentPosition < candidate.keyframes.count
        {
            let setup = MT32ROMCoordinator.mt32SetupWrites(
                keyframes: candidate.keyframes[segmentPosition],
                segments: candidate.prepared.segments,
                segmentIndex: segmentPosition, backendCount: candidate.backends.count
            )
            _ = MT32SilentDrive.drive(backends: candidate.backends, writes: setup)
        }
        var releasedOld = false
        var acquiredCandidate = false
        do {
            // Freeze dispatch until the exact target cursor and the device are both installed.
            if resumeSC { try runCommand(.pause) }
            for index in old.backends.indices {
                try runCommand(.releaseBackend(index))
            }
            releasedOld = true
            // Arena before acquire: the candidate has not been adopted or
            // sounded yet, so flipping its mode/voices cannot race the
            // render thread (batch-6 R2).
            for backend in candidate.backends {
                (backend as? ArenaConsumingBackend)?.setActiveArena(candidate.arena)
            }
            if sc == nil {
                try runCommand(.acquireBackend(0, backend: candidate.backends[0]))
                acquiredCandidate = true
            }
            if pacingIsMT32, mt32HandoffFailure {
                throw EngineError.backendInitFailed(
                    "injected MT-32 handoff failure")
            }
            if let newRouting {
                try runCommand(.setRouting(newRouting, perSegmentStandards: candidate.perSegmentStandards))
            }
            if let newTracker { try runCommand(.adoptTracker(newTracker)) }
            // Pre-seek: conservative false — the candidate backend is fresh
            // and must receive everything until its seek chase proves
            // otherwise (a stale true would starve it of setup).
            try runCommand(
                .adoptLoopData(
                    applies: candidate.loopApplies,
                    needsPacing: candidate.loopNeedsPacing,
                    setupSysExPreloaded: false
                ))
            if pacingIsMT32 { adoptPacingGate(for: candidate.backends) }
            // applySeek parks the OLD pedals. Do that on the null slot, not on
            // firmware whose CC64 and other controls have already been restored.
            try await applySeekToSegment(segment, tick: tick, song: candidate)
            if let sc {
                try runCommand(.acquireBackend(0, backend: sc))
                acquiredCandidate = true
            }
            // Recomputed, never inherited. Written back to the candidate so
            // the committed ActiveSong mirrors the device (later
            // adoptLoopData sends and song rebuilds read it from there).
            let preloaded =
                pacingIsMT32 && MT32SilentDrive.drained(candidate.backends)
            candidate.setupSysExPreloaded = preloaded
            try runCommand(
                .adoptLoopData(
                    applies: candidate.loopApplies,
                    needsPacing: candidate.loopNeedsPacing,
                    setupSysExPreloaded: preloaded
                ))
            if resumeSC { try runCommand(.play) }
        } catch {
            // A concurrent load/unload committed while Chase was awaiting
            // pacing: the newer owner already replaced the audio core. Never
            // roll the old stack back in (that would resurrect it).
            if let superseded = supersededHandoff(old: old) {
                abandonCandidateIfUnloaded()
                return superseded
            }
            // Best-effort rollback: never publish a half-swapped song.
            if acquiredCandidate {
                _ = try? runCommand(.releaseBackend(0), timeout: 5)
            }
            if releasedOld || acquiredCandidate {
                _ = try? runCommand(
                    .acquireBackend(0, backend: old.backends[0]), timeout: 5
                )
            }
            if newRouting != nil {
                _ = try? runCommand(
                    .setRouting(old.routing, perSegmentStandards: old.perSegmentStandards), timeout: 5)
            }
            if newTracker != nil {
                _ = try? runCommand(.adoptTracker(old.tracker), timeout: 5)
            }
            _ = try? runCommand(
                .adoptLoopData(
                    applies: old.loopApplies, needsPacing: old.loopNeedsPacing,
                    setupSysExPreloaded: old.setupSysExPreloaded
                ), timeout: 5
            )
            adoptPacingGate(for: old.backends)
            _ = try? await applySeekToSegment(
                position.segment, tick: UInt32(max(0, position.tick)), song: old
            )
            if resumeSC { try? runCommand(.play) }
            throw error
        }
        if let superseded = supersededHandoff(old: old) {
            abandonCandidateIfUnloaded()
            return superseded
        }
        if !pacingIsMT32 { adoptPacingGate(for: candidate.backends) }
        pendingReacquire = nil
        return .committed
    }

    /// nil when `old` is still the live song; otherwise how it was replaced.
    private func supersededHandoff(old: ActiveSong) -> HandoffOutcome? {
        guard current?.generation == old.generation else {
            return current == nil ? .supersededByUnload : .supersededBySongChange
        }
        return nil
    }

    /// The candidate may have been acquired after a concurrent `unload()`
    /// cleared the core; detach it so nothing keeps rendering/retained.
    private func abandonCandidateIfUnloaded() {
        guard current == nil else { return }
        _ = try? runCommand(.releaseBackend(0), timeout: 5)
        adoptPacingGate(for: [])
    }

    private func ensureAudio() throws {
        guard startAudio else { return }  // headless tests pump manually
        do {
            try audio.start()
        } catch {
            // No transition here: load-time failure unwinds to idle (§2.3 —
            // no active song, nothing failed at runtime), play-time failure
            // moves to failed (playCurrent transitions). Either way the
            // device just proved itself down.
            deviceDown = true
            throw EngineError.audioDeviceUnavailable
        }
        deviceDown = false  // a live device clears any earlier outage
        if let gain = pendingMasterGain {
            pendingMasterGain = nil
            _ = try? runCommand(.setMasterGain(gain), timeout: 2)
        }
        if let snapshot = pendingMixer {
            try runCommand(.setMixer(snapshot), timeout: 2)
            pendingMixer = nil
        }
    }

    /// Posts one command and awaits its sequenced completion (command channel 1:1).
    /// Device-down and timed-out commands throw audioDeviceUnavailable —
    /// never silently stall or desync the return protocol.
    /// The wait blocks this actor's dedicated thread (never a cooperative-
    /// pool thread); callers stay non-reentrant, which the multi-step
    /// commit/handoff sequences rely on.
    private func runCommand(_ command: AudioCommand, timeout: TimeInterval = 5) throws {
        if deviceDown {
            throw EngineError.audioDeviceUnavailable
        }
        guard
            let sequence = audio.core.commands.post(
                command, generation: generation, timeout: timeout)
        else {
            throw EngineError.audioDeviceUnavailable
        }
        guard awaitCompletion(sequence: sequence, timeout: timeout) else {
            throw EngineError.audioDeviceUnavailable
        }
    }

    /// Waits for the completion of `sequence`, discarding older ones.
    /// AudioEngine posts its own pause/play from notification threads
    /// (config change, sleep) and never reads their completions; this actor
    /// is the only reader, so those orphans arrive ahead of ours. Matching
    /// on sequence keeps every wait paired with its own command (otherwise
    /// each orphan makes all later awaits return one command early and the
    /// handoff commits before RT finished release/acquire/seek).
    private func awaitCompletion(sequence: UInt64, timeout: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while true {
            let remaining = max(0, deadline.timeIntervalSinceNow)
            guard let done = audio.core.commands.receiveCompletion(timeout: remaining) else {
                return false
            }
            if done.sequence == sequence {
                if case .failed = done.payload { return false }
                return true
            }
            staleCompletionsDiscarded += 1
        }
    }

    public func play() async throws {
        switch state {
        case .idle, .loading:
            guard current != nil else {
                throw EngineError.invalidStateTransition(from: "\(state)", action: "play")
            }
            // Background load in flight: act on the current generation.
            try playCurrent()
        case .ready, .paused:
            try playCurrent()
        case .playing:
            return  // no-op success
        case .ended:
            try await seekToStart()
            try playCurrent()
        case .failed:
            // Retry after the cause clears (song + position kept).
            try ensureAudio()
            try playCurrent()
        }
    }

    private func playCurrent() throws {
        // Degenerate empty song (zero-track Type 2): nothing to play.
        if let song = current, song.prepared.segments.isEmpty {
            throw EngineError.invalidSequenceIndex(0)
        }
        do {
            try ensureAudio()
        } catch {
            // Active song, dead device: runtime failure (§2.3 failed).
            transition(to: .failed(.audioDeviceUnavailable))
            throw error
        }
        try runCommand(.play)
        transition(to: .playing)
    }

    public func pause() throws {
        switch state {
        case .playing:
            try runCommand(.pause)
            transition(to: .paused)
            // §5: queued unpinned presets are safe to pin only once stopped.
            servicePendingFluidPresetsIfNeeded()
        case .paused:
            return  // no-op success
        case .ready where current == nil:
            throw EngineError.invalidStateTransition(from: "\(state)", action: "pause")
        case .ready:
            // Fresh ready (position zero, nothing sounding): pause errors too —
            // the matrix says ready→error, paused→no-op. Only playing pauses.
            throw EngineError.invalidStateTransition(from: "\(state)", action: "pause")
        case .idle, .loading:
            guard current != nil else {
                throw EngineError.invalidStateTransition(from: "\(state)", action: "pause")
            }
            throw EngineError.invalidStateTransition(from: "\(state)", action: "pause")
        case .ended, .failed:
            throw EngineError.invalidStateTransition(from: "\(state)", action: "pause")
        }
    }

    public func stop() async throws {
        switch state {
        case .idle, .loading:
            guard current != nil else {
                throw EngineError.invalidStateTransition(from: "\(state)", action: "stop")
            }
            try await stopCurrent()
        case .ready, .paused, .playing, .ended:
            try await stopCurrent()
        case .failed:
            throw EngineError.invalidStateTransition(from: "\(state)", action: "stop")
        }
    }

    /// RT halt first (pause freezes dispatch + tap), then rewind to zero.
    /// Pause-before-seek keeps the command channel 1:1 completion order trivially safe
    /// (the reverse would interleave a deferred pacing completion).
    private func stopCurrent() async throws {
        try runCommand(.pause)
        try await seekToStart()
        transition(to: .ready)
    }

    public func seek(to seconds: Double) async throws {
        guard let song = current else {
            throw EngineError.invalidStateTransition(from: "\(state)", action: "seek")
        }
        let position = song.prepared.positionForSongSeconds(seconds)
        try await seekToSegment(
            position.segment, tick: UInt32(max(0, position.tick)), song: song
        )
        if state == .ended {
            transition(to: .paused)  // next play() resumes from the new spot
        }
    }

    public func seek(segment: Int, tick: UInt32) async throws {
        guard let song = current else {
            throw EngineError.invalidStateTransition(from: "\(state)", action: "seek")
        }
        guard song.prepared.segments.contains(where: { $0.index == segment }) else {
            throw EngineError.invalidSequenceIndex(segment)
        }
        try await seekToSegment(segment, tick: tick, song: song)
        if state == .ended {
            transition(to: .paused)
        }
    }

    private func seekToStart() async throws {
        guard let song = current else {
            throw EngineError.invalidStateTransition(from: "\(state)", action: "seek")
        }
        guard let first = song.prepared.segments.first else {
            throw EngineError.invalidSequenceIndex(0)
        }
        try await seekToSegment(first.index, tick: 0, song: song, resumeSC: false)
    }

    private func seekToSegment(
        _ segment: Int, tick: UInt32, song: ActiveSong, resumeSC: Bool = true
    ) async throws {
        guard let sc = song.backends.first as? Emu88Backend else {
            try await applySeekToSegment(segment, tick: tick, song: song)
            return
        }
        guard let owner = current, owner.generation == song.generation,
              owner.backends.first === sc else { throw EngineError.cancelled }
        var candidate = song
        candidate.backends = [try sc.freshCandidate()]
        let result = try await handoffBackend(
            from: owner, to: &candidate, pacingIsMT32: false, newRouting: nil, newTracker: nil,
            scSeek: (segment, tick, resumeSC))
        guard case .committed = result else { throw EngineError.cancelled }
        current = candidate
    }

    private func applySeekToSegment(_ segment: Int, tick: UInt32, song: ActiveSong) async throws {
        guard
            let position = song.prepared.segments.firstIndex(where: { $0.index == segment })
        else {
            throw EngineError.invalidSequenceIndex(segment)
        }
        let prepared = song.prepared.segments[position]
        let stream = song.streams[position]
        var eventIndex = stream.count
        var low = 0
        var high = stream.count
        while low < high {
            let middle = (low + high) / 2
            if stream[middle].tick < tick {
                low = middle + 1
            } else {
                high = middle
            }
        }
        eventIndex = low
        let songSeconds = prepared.startSeconds + prepared.tempoMap.tickToSongSeconds(tick)
        var engines: [CompatEngine] = []
        var applies: [(events: [CompatEvent], calls: [CompatBackendCall])] = []
        var pacingRestores: [PacingRestorePlan?] = []
        var needsPacing = false
        // Seek setup union (per-segment): the prefix alone can exclude the
        // song setup (seek-to-0 targets nothing!); unioning setup keeps
        // diffs correct — and silent when already shadowed (the common case).
        let setupUnion = MT32ROMCoordinator.mt32SetupWrites(
            keyframes: song.keyframes[position], segments: song.prepared.segments,
            segmentIndex: position, backendCount: song.backends.count
        )
        // Chase replays from the TARGET segment's own base engines.
        let segBases = song.baseEngines[position]
        for (backendIndex, base) in segBases.enumerated() {
            let target = StateChaser.computeTargetState(
                atTick: tick, events: song.prepared.segments[position].events,
                keyframes: song.keyframes[position][backendIndex], routing: song.routing,
                arena: song.arena, baseEngine: base
            )
            engines.append(StateChaser.prepareEngine(base: base, target: target))
            let backend = song.backends[backendIndex]
            if backend is Emu88Backend {
                // Keep the CompatEngine mirror, but never synthesize default CCs
                // over the original ordered firmware setup.
                applies.append((events: [], calls: []))
                pacingRestores.append(nil)
                continue
            }
            let apply = StateChaser.applyEvents(
                target: target,
                caps: [BackendCapabilities](
                    repeating: backend.capabilities, count: target.ports.count
                ),
                defaultSelection: { port, isDrum in
                    base.defaultCatalogSelection(port: UInt8(port), isDrum: isDrum)
                }
            )
            // MT-32 seeks always gate: even an "empty" prefix can demand a
            // device reset (dirty live + nothing wanted), and only the RT
            // diff knows. Clean+empty diffs idle within a block or two.
            var writes: [MT32TargetWrite] = []
            var chase: [MT32ChaseShort] = []
            var immediate = apply
            if song.backendIDs[backendIndex] == .mt32 {
                needsPacing = true
                // MT-32 DT1 target rides in the package (command channel diffs on render —
                // ordered, raceless, devices preserved).
                writes = MT32ROMCoordinator.restoreWrites(setup: setupUnion[backendIndex], target: target)
                // Chase shorts ride paced (after the diff — never under a
                // reset, which would wipe them); drums stay immediate (no-op).
                let split = MT32ROMCoordinator.splitMT32Chase(
                    apply.events,
                    explicitLevels: MT32ROMCoordinator.explicitMT32LevelControllers(
                        events: song.prepared.segments[position].events, beforeTick: tick
                    )
                )
                immediate.events = split.immediate
                chase = split.chase
            }
            applies.append(immediate)
            pacingRestores.append(
                song.backendIDs[backendIndex] == .mt32
                    ? PacingRestorePlan(writes: writes, chaseShorts: chase) : nil)
        }
        if deviceDown {
            throw EngineError.audioDeviceUnavailable
        }
        guard
            let seekSequence = audio.core.commands.post(
                .seek(
                    package: SeekPackage(
                        engines: engines, applies: applies, pacingRestores: pacingRestores,
                        segment: position,
                        eventIndex: eventIndex, songSeconds: songSeconds, tick: tick
                    ), expectPacing: needsPacing
                ), generation: generation, timeout: 10
            )
        else {
            throw EngineError.audioDeviceUnavailable
        }
        pacedSeek = needsPacing ? seekSequence : nil
        if needsPacing {
            // The gate reads backend drain state, which only exists once the
            // render thread has actually applied the .seek (begun the diff).
            // With a live callback, wait for that first — otherwise the gate
            // sees the pre-seek "idle" state, reports drained at once, and
            // resume lands in the same block: sound starts before the MT-32
            // timbres/programs were restored.
            var cancelled = false
            do {
                try await awaitSeekApplied(sequence: seekSequence)
                guard pacedSeek == seekSequence else { throw EngineError.cancelled }
                try await pacingGate.waitForDrain()
            } catch is CancellationError {
                cancelled = true
            } catch EngineError.cancelled {
                cancelled = true
            } catch is MT32DriveError {
                // Resume ungated when the device drain budget is spent.
            }
            // A newer seek, commit or unload owns the core and settles our old
            // completion. Cancellation alone must still unfreeze our own seek.
            guard pacedSeek == seekSequence else { throw EngineError.cancelled }
            pacedSeek = nil
            guard
                let resumeSequence = audio.core.commands.post(
                    .resumeFromPacing, generation: generation, timeout: 5
                )
            else {
                throw EngineError.audioDeviceUnavailable
            }
            if !audio.isRunning {
                // No callback: apply the resume now or the completion below
                // stalls the full 10 s (and the freeze never lifts).
                pumpRender()
            }
            // command channel 1:1 protocol: the seek's completion lands first (full await
            // semantics), the resume's own right after — consume both so the
            // return reservation is released.
            guard awaitCompletion(sequence: seekSequence, timeout: 10) else {
                throw EngineError.audioDeviceUnavailable
            }
            guard awaitCompletion(sequence: resumeSequence, timeout: 10) else {
                throw EngineError.audioDeviceUnavailable
            }
            if cancelled { throw EngineError.cancelled }
            return
        }
        guard awaitCompletion(sequence: seekSequence, timeout: 10) else {
            throw EngineError.audioDeviceUnavailable
        }
    }

    /// Waits (render callback running only) until the render thread reports
    /// the given seek as applied. With no callback the pacing gate pumps the
    /// render itself, which applies the seek, so there is nothing to wait for.
    private func awaitSeekApplied(sequence: UInt64) async throws {
        let deadline = Date().addingTimeInterval(10)
        while audio.isRunning, audio.core.appliedSeekSequence < sequence {
            if Task.isCancelled { throw EngineError.cancelled }
            if Date() > deadline { throw EngineError.audioDeviceUnavailable }
            try? await Task.sleep(nanoseconds: 1_000_000)
        }
    }

    // MARK: - Mixer + settings (§2.3 matrix, literal)

    public func setTempoScale(_ scale: Double) throws {
        let clamped = Mixer.clampedTempoScale(scale)
        savedTempoScale = clamped
        guard current != nil else { return }  // idle/loading: saved for next load
        try runCommand(.tempoScale(clamped))
    }

    public func setTranspose(_ semitones: Int8) throws {
        let clamped = Mixer.clampedTranspose(semitones)
        savedTranspose = clamped
        guard current != nil else { return }
        try runCommand(.transpose(clamped))
    }

    public func setLoopMode(_ mode: LoopMode) throws {
        savedLoopMode = mode
        guard current != nil else { return }
        try runCommand(.loopMode(mode))
    }

    public func setMute(sourcePort: UInt8, sourceChannel: UInt8, muted: Bool) throws {
        guard let song = current else {
            throw EngineError.invalidStateTransition(from: "\(state)", action: "setMute")
        }
        guard
            let target = Mixer.muteTarget(
                routing: song.routing, sourcePort: sourcePort, sourceChannel: sourceChannel,
                enabled: muted)
        else {
            return  // dropped channel: no-op success (nothing to mute)
        }
        mixer.setMuted(muted, key: target.key)
        try runCommand(.mute(target.command))
    }

    public func setSolo(sourcePort: UInt8, sourceChannel: UInt8, soloed: Bool) throws {
        guard let song = current else {
            throw EngineError.invalidStateTransition(from: "\(state)", action: "setSolo")
        }
        guard
            let target = Mixer.muteTarget(
                routing: song.routing, sourcePort: sourcePort, sourceChannel: sourceChannel,
                enabled: soloed)
        else {
            return
        }
        mixer.setSoloed(soloed, key: target.key)
        try runCommand(.solo(target.command))
    }

    public func setStandardOverride(_ standard: MIDIStandard?) async throws {
        savedStandardOverride = standard
        guard current != nil else { return }  // idle/loading: saved for next load
        try await applyEffectiveStandardChange()
    }

    /// Per-song standard while playing (playlist override). Applies to this
    /// song only and never becomes the saved global lock.
    public func setSongStandard(_ standard: MIDIStandard?) async throws {
        liveSongStandard = standard
        guard current != nil else { return }
        try await applyEffectiveStandardChange()
    }

    /// Effective standard change while playing: same engine → relock only;
    /// different engine (MT-32 ↔ others) → backend handoff at the current
    /// position (a short interruption, same as a manual engine switch).
    private func applyEffectiveStandardChange() async throws {
        guard let song = current else { return }
        let romDirectory = song.mt32ROMOverrideDirectory ?? savedMT32ROMDirectory
        let romMachine = song.mt32ROMOverrideMachineID ?? savedMT32MachineID
        let target = resolveBackend(
            savedSelection, song: song, manualStandard: effectiveStandardOverride,
            mt32ROMDirectory: romDirectory, mt32MachineID: romMachine
        )
        // Relock-only keeps the loaded catalogs. A locked standard whose
        // SoundFont stack was never resolved (e.g. GM1 lock on an XG song)
        // has no catalog: its channels would resolve to nothing and go
        // silent, so rebuild the backend to load that stack instead.
        let lockNeedsStack: Bool = {
            guard target == .fluidsynth, let locked = effectiveStandardOverride else {
                return false
            }
            return song.resolvedStacks[locked] == nil
        }()
        // A GM2 lock (or unlocking back to GM2) can require another 88 model.
        let needsGM2 = effectiveStandardOverride.map { $0 == .gm2 } ?? song.detectedStandards.contains(.gm2)
        if song.backendIDs == [target], !lockNeedsStack, !(target == .emu88 && needsGM2) {
            try await relockCurrentSong(standard: effectiveStandardOverride)
        } else {
            try await setBackend(savedSelection, force: true, persistSelection: false)
        }
    }

    /// Relocks the live engines and rebuilds keyframes/loop data. Locks apply
    /// to every port (song-wide override); no backend is swapped.
    private func relockCurrentSong(standard: MIDIStandard?) async throws {
        guard let song = current else { return }
        backendEditGeneration &+= 1
        let edit = backendEditGeneration
        await hotSwapLock.acquire()
        defer { hotSwapLock.release() }
        func stillCurrent() -> Bool {
            edit == backendEditGeneration && current?.generation == song.generation
                && current?.backends.first === song.backends.first
        }
        guard stillCurrent() else { throw EngineError.cancelled }
        // Locks ride in engines wholesale: relock every segment's bases +
        // rebuild keyframes detached (~100 ms compute must not stall the
        // actor), rebuild the loop-start chase, submit it, then re-chase to
        // now. Locks apply to every port (song-wide override).
        let rebuilt = try await Task<RebuiltEngines, Error>.detached {
            let lockedBases: [[CompatEngine]] = song.baseEngines.map { segBases in
                segBases.map { base in
                    var engine = base
                    for port in 0..<engine.portCount {
                        engine.setLockedStandard(port: UInt8(port), standard: standard)
                    }
                    return engine
                }
            }
            var keyframes: [[KeyframeIndex]] = []
            var budget = MemoryBudget()
            for (position, segment) in song.prepared.segments.enumerated() {
                var perEngine: [KeyframeIndex] = []
                for backendIndex in lockedBases[position].indices {
                    perEngine.append(
                        try KeyframeIndex.build(
                            events: segment.events, tempoMap: segment.tempoMap,
                            routing: song.routing, arena: song.arena,
                            baseEngine: lockedBases[position][backendIndex],
                            loop: segment.loop, budget: &budget
                        ))
                }
                keyframes.append(perEngine)
            }
            return RebuiltEngines(baseEngines: lockedBases, keyframes: keyframes)
        }.value
        // A detached rebuild can finish after another load, seek or backend edit.
        guard stillCurrent() else { throw EngineError.cancelled }
        var live = song
        live.baseEngines = rebuilt.baseEngines
        live.keyframes = rebuilt.keyframes
        let loopData = SongPreparer.buildLoopData(
            prepared: song.prepared, keyframes: live.keyframes, baseEngines: live.baseEngines,
            backends: song.backends, isMT32: song.backendIDs.first == .mt32, arena: song.arena
        )
        live.loopApplies = loopData.applies
        live.loopNeedsPacing = loopData.needsPacing
        // SC installs the new loop plan as part of its transactional handoff.
        // Do not mutate the old song before the candidate is ready.
        if !(live.backends.first is Emu88Backend) {
            try runCommand(
                .adoptLoopData(
                    applies: live.loopApplies, needsPacing: live.loopNeedsPacing,
                    setupSysExPreloaded: live.setupSysExPreloaded
                ))
        }
        let update = audio.core.currentTransportUpdate()
        try await seekToSegment(
            update.position.segment, tick: UInt32(max(0, update.position.tick)), song: live
        )
        guard current?.generation == song.generation else { throw EngineError.cancelled }
        // SC seek already committed a fresh backend. Never replace it with the
        // pre-seek instance, nor suspend on the publisher before the seek.
        if !(live.backends.first is Emu88Backend) { current = live }
        await publisher.adoptSong(
            generation: song.generation, enrichment: live.telemetryEnrichment()
        )
    }

    public func setBackend(
        _ selection: BackendSelection, force: Bool = false,
        persistSelection: Bool = true
    ) async throws {
        backendEditGeneration &+= 1
        let myEdit = backendEditGeneration
        if persistSelection { savedSelection = selection }
        guard current != nil else { return }  // idle/loading: saved for next load
        await hotSwapLock.acquire()
        defer { hotSwapLock.release() }
        guard myEdit == backendEditGeneration else { throw EngineError.cancelled }
        guard let song = current else { return }
        // Bug 2 (v1.8): explicit per-song LoadOptions override wins; otherwise
        // always read the latest saved ROM directory + machine.
        let romDirectory = song.mt32ROMOverrideDirectory ?? savedMT32ROMDirectory
        let romMachine = song.mt32ROMOverrideMachineID ?? savedMT32MachineID
        var target = resolveBackend(
            selection, song: song, manualStandard: effectiveStandardOverride,
            mt32ROMDirectory: romDirectory, mt32MachineID: romMachine
        )
        let emu88RequiresGM2 =
            effectiveStandardOverride.map { $0 == .gm2 }
            ?? song.detectedStandards.contains(.gm2)
        // resolveBackend falls through to the normal routing when a GM2
        // requirement blocks the exact emu88 model; that rebuild must not
        // re-apply the blocked model (nor keep it sounding via the
        // same-backend early return below).
        let playbackEmu88GM2Blocked =
            !song.playbackFellBack && song.playbackBackend == .emu88 && emu88RequiresGM2
            && (song.playbackModelID.map { !RolandROMs.supportsGM2($0) }
                ?? !backendFactory.emu88SupportsGM2)
        if !force, !playbackEmu88GM2Blocked, song.backendIDs.count == 1,
            song.backendIDs.first == target
        {
            if target != .mt32 { return }  // same backend: no churn
            // setBackend may switch machines on a live MT-32 (A6.6); skip
            // only when the effective set is identical.
            if let currentSet = song.mt32ROMSet {
                if let wanted = try? MT32ROMCoordinator.resolveMT32ROMSet(
                    directory: romDirectory, machineID: romMachine)
                {
                    if wanted.machineID == currentSet.machineID,
                        wanted.controlSHA1 == currentSet.controlSHA1,
                        wanted.pcmSHA1 == currentSet.pcmSHA1
                    {
                        return
                    }
                } else if backendFactory.hasInjectedMT32Emulator,
                    currentSet.machineID == (romMachine ?? "test")
                {
                    return
                }
            }
        }
        // An applied exact emu88 model rebuilds as .fixed: a build failure
        // throws (the old exact instance keeps sounding) rather than
        // silently switching this song to FluidSynth mid-playback. A
        // GM2-blocked model is not applied at all (nil above).
        let playbackEmu88Model: String? =
            (!playbackEmu88GM2Blocked && !song.playbackFellBack
                && song.playbackBackend == .emu88)
            ? song.playbackModelID : nil
        let emu88 = try backendFactory.buildEmu88Candidate(
            playbackEmu88Model != nil ? .fixed(.emu88) : selection, target: &target,
            arena: song.arena, sourcePortCount: song.metadata.standards.count,
            requiresGM2: emu88RequiresGM2,
            emu88ModelID: playbackEmu88Model
        ) { backend in
            // A Type 2 song may change segments while keyframes are built.
            // Defer its setup until handoff has the actual destination.
            if song.prepared.segments.count == 1 {
                try backend.preload(song: song.prepared, arena: song.arena)
            }
        }
        let resolved: ResolvedSoundFontStacks
        let wantedStack: [String]
        var resolutionDiagnostics: [Diagnostic] = []
        if target == .fluidsynth {
            let resolution = try SoundFontManager.resolveSoundFontStacks(
                profile: soundFontProfile,
                usedStandards: SoundFontManager.usedStandards(
                    for: song, locked: effectiveStandardOverride),
                explicit: song.explicitSoundFontPaths,
                embeddedDLS: song.embeddedDLS != nil
            )
            resolved = resolution.stacks
            wantedStack = resolved.union
            resolutionDiagnostics = resolution.diagnostics
        } else {
            resolved = ResolvedSoundFontStacks(
                byStandard: [:], missingByStandard: [:], union: [], identities: [:]
            )
            wantedStack = []
        }
        // Candidate first (control-side; any failure leaves the old backend
        // playing — nothing live was touched yet).
        let buildOplMode = savedOplMode
        let buildFluidOptions = savedFluidOptions
        let built = try emu88 ?? backendFactory.build(
            target,
            context: BackendBuildContext(
                stackPaths: wantedStack, dls: song.embeddedDLS, auUnit: song.auUnit,
                mt32ROMDirectory: romDirectory, mt32MachineID: romMachine,
                emu88ModelID: playbackEmu88Model,
                oplBankPath: savedOplBankPath, oplMode: buildOplMode,
                fluidOptions: buildFluidOptions)
        )
        if let mu = built.backend as? MU2000Backend {
            var budget = MemoryBudget()
            try mu.prepare(song.prepared, song.arena, original: song.originalSMF, budget: &budget)
            mu.startStreaming()
        }
        let resolvedID = built.resolvedID
        if resolvedID != target, persistSelection {
            savedSelection = .fixed(resolvedID)
        }
        // Re-route for the new port capacity: fresh routing + tracker
        // rescan + per-segment engines/keyframes/chase. Source standards come
        // from the song's per-segment tables (seg0 shapes the shared mapping).
        let newRouting = PortRouting.build(
            sourcePortCount: song.metadata.standards.count,
            sourceStandards: song.metadata.standards,
            backends: [built.backend.supportedPortCount], policy: .fold
        )
        var scanBudget = MemoryBudget()
        let concatenated = song.prepared.segments.flatMap { $0.events }
        let newTracker = try ActiveNoteTracker.scan(
            events: concatenated, routing: newRouting, budget: &scanBudget
        )
        let catalogsByStandard = SoundFontManager.catalogsByStandard(
            resolved: resolved, catalogs: built.catalogs,
            dls: built.catalogs[FluidSynthBackend.memoryDLSSource],
            dlsOnTop: song.embeddedDLS != nil
        )
        let locked = effectiveStandardOverride
        let segmentStandards = song.perSegmentSource.map { newRouting.initialStandards(for: $0) }
        let rebuilt = try await Task<RebuiltEngines, Error>.detached {
            let bases: [[CompatEngine]] = segmentStandards.map { initials in
                var segRouting = newRouting
                segRouting.initialStandards = initials
                return SongPreparer.buildEngines(
                    backends: [built.backend], catalogsByStandard: catalogsByStandard,
                    routing: segRouting, lockedStandard: locked
                )
            }
            var keyframes: [[KeyframeIndex]] = []
            var budget = MemoryBudget()
            for (position, segment) in song.prepared.segments.enumerated() {
                var perEngine: [KeyframeIndex] = []
                for backendIndex in bases[position].indices {
                    perEngine.append(
                        try KeyframeIndex.build(
                            events: segment.events, tempoMap: segment.tempoMap,
                            routing: newRouting, arena: song.arena,
                            baseEngine: bases[position][backendIndex],
                            loop: segment.loop, budget: &budget
                        ))
                }
                keyframes.append(perEngine)
            }
            return RebuiltEngines(baseEngines: bases, keyframes: keyframes)
        }.value
        // §5: pin the new song's presets on the still-offline candidate.
        if let fluid = built.backend as? FluidSynthBackend,
            fluid.isDynamicSampleLoading
        {
            let required = SongPreparer.collectFluidPresetKeys(
                prepared: song.prepared, routing: newRouting,
                backends: [built.backend], baseEngines: rebuilt.baseEngines,
                keyframes: rebuilt.keyframes, arena: song.arena)
            fluid.pinPresets(required)
        }
        var live = song
        live.backends = [built.backend]
        live.backendIDs = [resolvedID]
        if let notice = built.fmNotice {
            live.diagnostics.append(
                Diagnostic(severity: .warning, code: .fmBankUnreadable, engineMessage: notice))
        }
        live.catalogs = built.catalogs
        live.stackPaths = wantedStack
        live.soundFontProfileUsed = soundFontProfile
        live.explicitSoundFontPaths = song.explicitSoundFontPaths
        live.resolvedStacks = resolved.byStandard
        live.missingStacks = resolved.missingByStandard
        live.stackIdentities = resolved.identities
        live.soundFontReport =
            target == .fluidsynth
            ? SoundFontManager.soundFontReport(
                routing: newRouting, resolved: resolved,
                embeddedDLS: song.embeddedDLS != nil)
            : nil
        live.mt32ROMSet = built.mt32ROMSet
        live.oplMode = buildOplMode
        live.fluidOptions = buildFluidOptions
        live.routing = newRouting
        live.perSegmentStandards = segmentStandards
        live.diagnostics += newRouting.diagnostics
        live.diagnostics += resolutionDiagnostics
        live.tracker = newTracker
        live.baseEngines = rebuilt.baseEngines
        live.keyframes = rebuilt.keyframes
        let loopData = SongPreparer.buildLoopData(
            prepared: song.prepared, keyframes: live.keyframes, baseEngines: live.baseEngines,
            backends: live.backends, isMT32: target == .mt32, arena: song.arena
        )
        live.loopApplies = loopData.applies
        live.loopNeedsPacing = loopData.needsPacing
        guard myEdit == backendEditGeneration, current?.generation == song.generation else {
            throw EngineError.cancelled
        }
        // §7.4 handoff + PortRouting/loop chase submits + Chase, with rollback.
        let handoff = try await handoffBackend(
            from: song, to: &live, pacingIsMT32: target == .mt32,
            newRouting: newRouting, newTracker: newTracker
        )
        guard case .committed = handoff else { return }
        current = live
        await publisher.adoptSong(
            generation: song.generation, enrichment: live.telemetryEnrichment()
        )
    }

    // MARK: - SoundFont hot-swap SoundFont runtime API (v1.7)

    /// Updates the SoundFont profile. Live FluidSynth songs hot-swap through
    /// a background candidate; failures roll back sound + saved profile.
    public func setSoundFontProfile(
        _ profile: SoundFontProfile
    ) async throws -> SoundFontApplyResult {
        soundFontEditGeneration &+= 1
        let myEdit = soundFontEditGeneration
        guard let initial = current else {
            soundFontProfile = profile
            return .savedOnly
        }
        guard initial.backendIDs.count == 1, initial.backendIDs[0] == .fluidsynth,
            initial.explicitSoundFontPaths == nil
        else {
            soundFontProfile = profile
            return .savedOnly
        }
        let capturedEngineGeneration = generation
        let capturedSongGeneration = initial.generation
        let used = SoundFontManager.usedStandards(for: initial, locked: effectiveStandardOverride)
        let resolution = try SoundFontManager.resolveSoundFontStacks(
            profile: profile, usedStandards: used,
            explicit: initial.explicitSoundFontPaths,
            embeddedDLS: initial.embeddedDLS != nil
        )
        if !SoundFontManager.effectiveStacksChanged(
            oldStacks: initial.resolvedStacks,
            oldIdentities: initial.stackIdentities,
            new: resolution.stacks, usedStandards: used
        ) {
            soundFontProfile = profile
            return .unchanged
        }

        await hotSwapLock.acquire()
        defer { hotSwapLock.release() }
        guard myEdit == soundFontEditGeneration else {
            throw EngineError.cancelled
        }
        guard let song = current else { throw EngineError.cancelled }
        guard song.generation == capturedSongGeneration,
            generation == capturedEngineGeneration
        else {
            return .cancelledBySongChange
        }
        guard song.backendIDs.count == 1, song.backendIDs[0] == .fluidsynth,
            song.explicitSoundFontPaths == nil
        else {
            soundFontProfile = profile
            return .savedOnly
        }
        let liveUsed = SoundFontManager.usedStandards(for: song, locked: effectiveStandardOverride)
        let liveResolution = try SoundFontManager.resolveSoundFontStacks(
            profile: profile, usedStandards: liveUsed,
            explicit: nil, embeddedDLS: song.embeddedDLS != nil
        )
        if !SoundFontManager.effectiveStacksChanged(
            oldStacks: song.resolvedStacks, oldIdentities: song.stackIdentities,
            new: liveResolution.stacks, usedStandards: liveUsed
        ) {
            soundFontProfile = profile
            return .unchanged
        }
        await soundFontSwapGate?()
        guard myEdit == soundFontEditGeneration else {
            throw EngineError.cancelled
        }
        guard current?.generation == capturedSongGeneration,
            generation == capturedEngineGeneration
        else {
            if current == nil { throw EngineError.cancelled }
            return .cancelledBySongChange
        }
        let candidate = try SoundFontManager.buildFontSwapCandidate(
            song: song, profile: profile, resolved: liveResolution.stacks,
            lockedStandard: effectiveStandardOverride,
            backendFactory: backendFactory,
            fluidOptions: song.fluidOptions,
            budgetLimit: soundFontSwapBudgetLimit
        )
        guard myEdit == soundFontEditGeneration else {
            throw EngineError.cancelled
        }
        guard let stillLive = current, stillLive.generation == capturedSongGeneration,
            generation == capturedEngineGeneration
        else {
            return .cancelledBySongChange
        }
        var live = stillLive
        live.backends = [candidate.backend]
        live.catalogs = candidate.catalogs
        live.stackPaths = candidate.resolved.union
        live.soundFontProfileUsed = profile
        live.resolvedStacks = candidate.resolved.byStandard
        live.missingStacks = candidate.resolved.missingByStandard
        live.stackIdentities = candidate.resolved.identities
        live.soundFontReport = candidate.report
        live.baseEngines = candidate.baseEngines
        live.keyframes = candidate.keyframes
        live.loopApplies = candidate.loopApplies
        live.loopNeedsPacing = candidate.loopNeedsPacing
        let handoff = try await handoffBackend(
            from: stillLive, to: &live, pacingIsMT32: false,
            newRouting: nil, newTracker: nil
        )
        switch handoff {
        case .committed: break
        case .supersededBySongChange: return .cancelledBySongChange
        case .supersededByUnload: throw EngineError.cancelled
        }
        current = live
        soundFontProfile = profile
        await publisher.adoptSong(
            generation: live.generation, enrichment: live.telemetryEnrichment()
        )
        return .applied(candidate.report)
    }

    /// What the live song's destination ports actually use (nil when idle or
    /// when the live backend is not FluidSynth).
    public func activeSoundFontReport() -> ActiveSoundFontReport? {
        guard let song = current, song.backendIDs == [.fluidsynth] else {
            return nil
        }
        return song.soundFontReport
    }

    /// Header-only SoundFont preflight (RIFF INFO + preset directory).
    public nonisolated static func inspectSoundFont(at url: URL) async throws
        -> SoundFontInfo
    {
        try await Task.detached(priority: .userInitiated) {
            try SoundFontInspector.inspect(url: url)
        }.value
    }

    /// lightweight song preflight for the library index. Parses,
    /// prescans and builds timelines exactly like a load (same verdicts,
    /// same duration math), but creates no synth, touches no audio, and
    /// never changes engine state. Mirrors a default load
    /// (sequenceMode `.single(0)`), so the numbers match what playback
    /// would show for the same file.
    public nonisolated static func inspectSong(
        url: URL, forcedEncoding: String.Encoding? = nil
    ) async throws -> SongMetadata {
        try await Task.detached(priority: .userInitiated) {
            try SongPreparer.inspectSongSync(url: url, forcedEncoding: forcedEncoding)
        }.value
    }

    public func setMasterGainDB(_ db: Float) throws {
        // dB → linear. SharedMixer owns the gain ramp and the single output limiter.
        let linear = AudioMath.linearGain(fromDB: db)
        if startAudio, !audio.isRunning {
            // No render callback yet (launch: the volume slider restores its
            // saved value before any song loads). Posting now would wait the
            // full timeout for a completion nobody renders and surface as a
            // false audioDeviceUnavailable; apply it on the next start.
            pendingMasterGain = linear
            return
        }
        pendingMasterGain = nil
        try runCommand(.setMasterGain(linear))
    }

    /// Backend actually sounding, after a load or a switch.
    public func liveBackendID() -> BackendID? { current?.backendIDs.first }

    /// Read the adopted device, never the preferred model (which may have failed to load).
    public func liveSourceName() -> String? {
        guard let song = current, let id = song.backendIDs.first else { return nil }
        switch id {
        case .mt32:
            return song.mt32ROMSet?.controlDescription.replacingOccurrences(of: " Control", with: "") ?? "MT-32"
        case .opna: return "YM2203"
        case .mu2000: return "MU-2000"
        case .coremidi: return "MIDI OUT"
        default: return song.backends.first?.displayName
        }
    }

    /// Resolution of the live song's per-song `playbackSource` override
    /// (nil when no song is loaded). The App reads this after `load` to
    /// tell "exact model applied" apart from "fell back to the original
    /// routing" — the same moment it polls `activeMT32ROMReport()`.
    public func currentPlaybackSourceReport() -> PlaybackSourceReport? {
        guard let song = current else { return nil }
        let liveID = song.backendIDs.first
        let modelID: String?
        switch liveID {
        case .mt32:
            modelID = song.mt32ROMSet?.machineID
        case .emu88:
            modelID = (song.backends.first as? Emu88Backend)?.modelID
                ?? song.playbackModelID
        default:
            modelID = nil
        }
        return PlaybackSourceReport(
            requested: song.playbackSourceRaw, backendID: liveID,
            modelID: modelID, fellBack: song.playbackFellBack)
    }

    /// User-selected WOPL bank path for ymf262 (nil = bundled DMXOPL
    /// builtin, ymfmidi model; a selected file keeps the AIL model).
    /// Stored only; the caller rebuilds the backend to apply it.
    public func setOplBankPath(_ path: String?) {
        savedOplBankPath = path
    }

    /// A bank can be picked in the FM tab even while another source is playing.
    public func applyOplBankPath(_ path: String?) async throws {
        let previous = savedOplBankPath
        savedOplBankPath = path
        guard current?.backendIDs == [.ymf262] else { return }
        do {
            try await setBackend(.fixed(.ymf262), force: true, persistSelection: false)
        } catch {
            if savedOplBankPath == path { savedOplBankPath = previous }
            throw error
        }
    }

    /// OPL3 synthesis mode for ymf262 (`.original` = single-chip ymfmidi
    /// upstream model; `.professional` = multi-chip enhanced model).
    /// Stored only; the caller rebuilds the backend to apply it.
    public func setOplMode(_ mode: OPL3Mode) {
        savedOplMode = mode
    }

    /// Applies an OPL3 mode change to the live song when FM is sounding:
    /// stores the mode, then force-rebuilds the same ymf262 source in place
    /// (selection/session untouched). Non-FM and idle/loading calls are
    /// stored-only — the next FM load (or the in-flight load's re-prepare)
    /// picks the mode up. A failed rebuild keeps the old instance sounding
    /// and rolls the stored mode back, unless a newer request already
    /// superseded this one (latest-wins; never roll back a newer choice).
    public func applyOplMode(_ mode: OPL3Mode) async throws {
        let previous = savedOplMode
        savedOplMode = mode
        guard let song = current, song.backendIDs == [.ymf262] else { return }
        if song.oplMode == mode { return }
        do {
            try await setBackend(.fixed(.ymf262), force: true, persistSelection: false)
        } catch {
            if savedOplMode == mode { savedOplMode = previous }
            throw error
        }
    }

    public func currentFluidSynthOptions() -> FluidSynthOptions {
        savedFluidOptions
    }

    /// FluidSynth options; stored only, applied on the next load / rebuild.
    public func setFluidSynthOptions(_ options: FluidSynthOptions) {
        savedFluidOptions = options
    }

    /// Applies a FluidSynth options change to the live song when FluidSynth
    /// is sounding: stores the options, then force-rebuilds FluidSynth in
    /// place (selection/session untouched). A failed rebuild keeps the old
    /// instance sounding and rolls back unless superseded by a newer choice.
    public func applyFluidSynthOptions(_ options: FluidSynthOptions) async throws {
        let previous = savedFluidOptions
        savedFluidOptions = options
        guard let song = current, song.backendIDs == [.fluidsynth] else { return }
        if song.fluidOptions == options { return }
        do {
            try await setBackend(.fixed(.fluidsynth), force: true, persistSelection: false)
        } catch {
            if savedFluidOptions == options { savedFluidOptions = previous }
            throw error
        }
    }

    // MARK: - Per-song loudness balance

    /// Target integrated loudness for balanced songs. −18 LUFS is the level
    /// typical streaming loudness sits at: loud MT-32 arrangements (measured
    /// −11.9 LUFS) come down ~6 dB, which is exactly what stops the limiter
    /// from working through the loud passages, while quieter songs are raised
    /// (SharedMixer caps the boost at 12 dB).
    public static let loudnessTargetLUFS: Float = -18

    /// Applies a song's measured integrated loudness to SharedMixer's track
    /// gain. Call between songs (after load, before play); `nil` clears it.
    public func setTrackLoudness(_ measuredLUFS: Float?) {
        audio.core.setTrackLoudnessStopped(
            measuredLUFS: measuredLUFS, targetLUFS: Self.loudnessTargetLUFS)
    }

    /// Enables copying the mixer input for the background loudness meter.
    public func setLoudnessCaptureEnabled(_ enabled: Bool) {
        audio.core.setLoudnessCaptureEnabled(enabled)
    }

    /// Ring the background meter drains; only valid while capture is enabled.
    public var loudnessCapture: LoudnessCapture { audio.core.loudnessCapture }

    /// Snapshot the v1 controls on the actor; the render command contains no collections.
    public func setMixerSettings(_ settings: MixerSettings) throws {
        let clean = settings.sanitized()
        let snapshot = MixerSnapshot(clean)
        if audio.isRunning {
            try runCommand(.setMixer(snapshot))
            pendingMixer = nil
        } else {
            pendingMixer = snapshot
        }
        mixerSettings = clean
    }

    /// MT-32 ROM directory for future loads (BYOR; saved only — the current
    /// song never switches implicitly, only an explicit setBackend/apply).
    public func setMT32ROMDirectory(_ directory: URL?) {
        savedMT32ROMDirectory = directory
    }

    /// MT-32 machine override for future loads (nil = priority best).
    public func setMT32MachineID(_ machineID: String?) {
        savedMT32MachineID = machineID
    }

    /// Atomically saves the managed directory + machine. MT-32 ROM: pure settings —
    /// never rebuilds or switches the live backend (v1.8 A3/A4).
    public func setMT32ROM(directory: URL?, machineID: String?) {
        savedMT32ROMDirectory = directory
        savedMT32MachineID = machineID
    }

    /// The live backend's actual ROM state (separate from identified files).
    public func activeMT32ROMReport() -> MT32ROMActiveReport {
        guard let song = current else { return .notInUse }
        if song.backendIDs == [.mt32] {
            if let set = song.mt32ROMSet {
                return .active(MT32ROMCoordinator.mt32SetInfo(set))
            }
            return .notInUse
        }
        let hasMT32Port = song.perSegmentSource.contains { $0.contains(.mt32) }
        guard hasMT32Port else { return .notInUse }
        return .fallbackMapping(
            requestedMachineID: song.mt32ROMOverrideMachineID ?? savedMT32MachineID
        )
    }

    /// the only explicit hot-swap entry for a live MT-32 backend.
    public func applyMT32ROMSelection() async throws -> MT32ROMApplyResult {
        mt32EditGeneration &+= 1
        let myEdit = mt32EditGeneration
        guard let initial = current else { return .notUsingMT32 }
        guard initial.backendIDs == [.mt32], !initial.mt32ExplicitROMOverride else {
            return .notUsingMT32
        }
        let capturedEngineGeneration = generation
        let capturedSongGeneration = initial.generation
        let wantedSet: MT32ROMSet
        if let resolved = try? MT32ROMCoordinator.resolveMT32ROMSet(
            directory: savedMT32ROMDirectory, machineID: savedMT32MachineID)
        {
            wantedSet = resolved
        } else if backendFactory.hasInjectedMT32Emulator {
            wantedSet = MT32ROMCoordinator.syntheticMT32Set(
                directory: savedMT32ROMDirectory, machineID: savedMT32MachineID)
        } else {
            throw EngineError.romUnavailable
        }
        if let currentSet = initial.mt32ROMSet,
            currentSet.machineID == wantedSet.machineID,
            currentSet.controlSHA1 == wantedSet.controlSHA1,
            currentSet.pcmSHA1 == wantedSet.pcmSHA1
        {
            return .unchanged(MT32ROMCoordinator.mt32SetInfo(wantedSet))
        }

        await hotSwapLock.acquire()
        defer { hotSwapLock.release() }
        guard myEdit == mt32EditGeneration else {
            throw EngineError.cancelled
        }
        guard let song = current else { throw EngineError.cancelled }
        guard song.generation == capturedSongGeneration,
            generation == capturedEngineGeneration
        else {
            return .cancelledBySongChange
        }
        guard song.backendIDs == [.mt32], !song.mt32ExplicitROMOverride else {
            return .notUsingMT32
        }
        if let currentSet = song.mt32ROMSet,
            currentSet.machineID == wantedSet.machineID,
            currentSet.controlSHA1 == wantedSet.controlSHA1,
            currentSet.pcmSHA1 == wantedSet.pcmSHA1
        {
            return .unchanged(MT32ROMCoordinator.mt32SetInfo(wantedSet))
        }
        await mt32SwapGate?()
        guard myEdit == mt32EditGeneration else {
            throw EngineError.cancelled
        }
        guard current?.generation == capturedSongGeneration,
            generation == capturedEngineGeneration
        else {
            if current == nil { throw EngineError.cancelled }
            return .cancelledBySongChange
        }
        guard let stillLive = current else { throw EngineError.cancelled }
        let built = try backendFactory.build(
            .mt32,
            context: BackendBuildContext(
                auUnit: stillLive.auUnit,
                mt32ROMDirectory: wantedSet.directory,
                mt32MachineID: wantedSet.machineID,
                mt32ROMSetOverride: wantedSet)
        )
        var bases: [[CompatEngine]] = []
        for initials in stillLive.perSegmentStandards {
            var segRouting = stillLive.routing
            segRouting.initialStandards = initials
            bases.append(
                SongPreparer.buildEngines(
                    backends: [built.backend], catalogsByStandard: [:],
                    routing: segRouting, lockedStandard: effectiveStandardOverride
                ))
        }
        var keyframes: [[KeyframeIndex]] = []
        var keyBudget = MemoryBudget()
        for (position, segment) in stillLive.prepared.segments.enumerated() {
            var perEngine: [KeyframeIndex] = []
            for backendIndex in bases[position].indices {
                perEngine.append(
                    try KeyframeIndex.build(
                        events: segment.events, tempoMap: segment.tempoMap,
                        routing: stillLive.routing, arena: stillLive.arena,
                        baseEngine: bases[position][backendIndex],
                        loop: segment.loop, budget: &keyBudget
                    ))
            }
            keyframes.append(perEngine)
        }
        let loopData = SongPreparer.buildLoopData(
            prepared: stillLive.prepared, keyframes: keyframes, baseEngines: bases,
            backends: [built.backend], isMT32: true, arena: stillLive.arena
        )
        var live = stillLive
        live.backends = [built.backend]
        live.backendIDs = [.mt32]
        live.catalogs = [:]
        live.baseEngines = bases
        live.keyframes = keyframes
        live.loopApplies = loopData.applies
        live.loopNeedsPacing = loopData.needsPacing
        live.mt32ROMSet = built.mt32ROMSet
        let handoff = try await handoffBackend(
            from: stillLive, to: &live, pacingIsMT32: true,
            newRouting: nil, newTracker: nil
        )
        switch handoff {
        case .committed: break
        case .supersededBySongChange: return .cancelledBySongChange
        case .supersededByUnload: throw EngineError.cancelled
        }
        current = live
        await publisher.adoptSong(
            generation: live.generation, enrichment: live.telemetryEnrichment()
        )
        return .applied(MT32ROMCoordinator.mt32SetInfo(wantedSet))
    }

    /// Background inspection: files and/or single-level folders. Never
    /// mutates engine state and never writes the managed library.
    public nonisolated static func inspectMT32ROMs(at urls: [URL]) async
        -> MT32ROMInspection
    {
        await Task.detached(priority: .userInitiated) {
            MT32ROMCoordinator.inspectROMs(at: urls)
        }.value
    }

    // MARK: - Queries (sync reads; actor hop is the only latency)

    public func currentState() -> MIDIPlayerState { state }

    public func currentSongMetadata() -> SongMetadata? { current?.metadata }

    public func currentScoreSnapshot() -> ScoreTimelineSnapshot? { current?.score }

    public func currentLyricsTimeline() -> LyricsTimeline? { current?.lyricsTimeline }

    public func currentLoopRanges() -> [LoopRange] {
        current?.prepared.segments.map(\.loop) ?? []
    }

    public func diagnosticsSummary() async -> DiagnosticsSummary {
        let counts = await publisher.overflowCounts()
        return DiagnosticsSummary(
            diagnostics: current?.diagnostics ?? [],
            droppedNotifications: counts.lyrics + counts.diagnostics
        )
    }

    public func realtimePCMTap() -> RealtimePCMTap {
        audio.core.realtimePCMTap
    }

    public func overflowCounts() async -> (states: Int, lyrics: Int, diagnostics: Int) {
        await publisher.overflowCounts()
    }

    /// UI visibility hook for the 30 Hz telemetry poll (hidden → ≤5 Hz).
    public func setTelemetryDisplayActive(_ active: Bool) async {
        await publisher.setDisplayActive(active)
    }

    // MARK: - Streams (publisher passthrough)

    public func playbackPositionStream() async -> AsyncStream<SequencedUpdate<SongPosition>> {
        publisher.playbackPosition
    }

    public func channelTelemetryStream() async -> AsyncStream<
        SequencedUpdate<[ChannelTelemetrySnapshot]>
    > {
        publisher.channelTelemetry
    }

    public func hardwareDisplayStream() async -> AsyncStream<
        SequencedUpdate<HardwareDisplayEvent>
    > {
        publisher.hardwareDisplay
    }

    public func stateChangesStream() async -> AsyncStream<SequencedUpdate<MIDIPlayerState>> {
        publisher.stateChanges
    }

    public func lyricsStream() async -> AsyncStream<SequencedUpdate<LyricLine>> {
        publisher.lyrics
    }

    public func diagnosticsStream() async -> AsyncStream<SequencedUpdate<Diagnostic>> {
        publisher.diagnostics
    }
    // MARK: - Test seam (deterministic pump, no hardware)

    /// Renders without AVAudioEngine (MIDIPlayerEngine tests drive this; production uses
    /// the render callback — same `EngineRenderCore.render` either way).
    /// Nonisolated on purpose (see `unsafeCore`).
    nonisolated func pumpRender(frames: Int = 512) {
        _ = pumpRenderCapturing(frames: frames)
    }

    /// Same as `pumpRender`, but hands the rendered block back (test
    /// measurements: energy before pause vs after resume).
    @discardableResult
    nonisolated func pumpRenderCapturing(frames: Int = 512) -> (left: [Float], right: [Float]) {
        // Serialized: the MT-32 gate also pumps (ready/no-callback seeks,
        // headless folds) and two concurrent renders race the synth.
        pumpLock.withLock {
            var left = [Float](repeating: 0, count: frames)
            var right = [Float](repeating: 0, count: frames)
            left.withUnsafeMutableBufferPointer { lp in
                right.withUnsafeMutableBufferPointer { rp in
                    _ = unsafeCore.render(
                        intoLeft: lp.baseAddress!, intoRight: rp.baseAddress!,
                        frameCount: frames
                    )
                }
            }
            return (left, right)
        }
    }
    func setPrepareGate(_ gate: (@Sendable () async -> Void)?) {
        prepareGate = gate
    }

    /// SoundFont hot-swap/MT-32 ROM test seams: gates hold a hot-swap candidate before handoff.
    func setSoundFontSwapGate(
        _ gate: (@Sendable () async -> Void)?
    ) {
        soundFontSwapGate = gate
    }

    func setMT32SwapGate(_ gate: (@Sendable () async -> Void)?) {
        mt32SwapGate = gate
    }

    /// Caps the SoundFont hot-swap candidate's SoundFont memory accounting (limitExceeded
    /// rollback test; production leaves nil = 1 GiB).
    func setSoundFontSwapBudgetLimit(_ limit: Int?) {
        soundFontSwapBudgetLimit = limit
    }

    /// Forces the MT-32 ROM handoff to fail after the candidate was acquired, so
    /// rollback (old instance re-attached + re-chased) is testable.
    func setMT32HandoffFailure(_ enabled: Bool) {
        mt32HandoffFailure = enabled
    }

    /// Test seam: the next `applyPendingPresetRequests` runs even with
    /// nothing queued and fails right after the synth was released, so the
    /// diagnostic + re-acquire path is testable.
    func setPresetServiceFailure(_ enabled: Bool) {
        presetServiceFailure = enabled
    }

    /// Internal counters for gated latest-wins tests.
    func soundFontEditCount() -> UInt64 { soundFontEditGeneration }
    func mt32EditCount() -> UInt64 { mt32EditGeneration }
    func currentSoundFontProfile() -> SoundFontProfile { soundFontProfile }
    func savedMT32ROMSettings() -> (directory: URL?, machineID: String?) {
        (savedMT32ROMDirectory, savedMT32MachineID)
    }
    /// The live song's first backend (SPI test hooks only; tests cast it to
    /// the concrete backend through their own `@testable` import).
    func liveFirstBackend() -> (any AudioSynthBackend)? { current?.backends.first }

    /// Simulates device loss (failed-state tests; production gets this from
    /// AVAudioEngine notifications).
    func simulateDeviceLoss() {
        noteDeviceEvent(.noDevice)
    }

    func staleCompletionsDiscardedCount() -> Int { staleCompletionsDiscarded }

    /// Simulates a successful device-change rebuild (AudioEngine notification).
    func simulateConfigurationChange() {
        noteDeviceEvent(.configurationChanged)
    }

    /// Posts commands the way AudioEngine's notification threads do (config
    /// change / sleep): sequenced, never read by this actor's own awaits.
    nonisolated func postOrphanCommands(count: Int) {
        for _ in 0..<count {
            _ = unsafeCore.commands.post(.pause, generation: 0, timeout: 2)
        }
    }

    /// Simulates system sleep (AudioEngine would already have paused RT).
    func simulateSleep() {
        noteDeviceEvent(.willSleep)
    }

    /// Simulates wake (stays paused; clears the down flag).
    func simulateWake() {
        noteDeviceEvent(.didWake)
    }

    /// Simulates the cause clearing (failed persists until play/unload/load).
    func simulateDeviceRestored() {
        deviceDown = false
    }
    // MARK: - Private: state + events + load pipeline

    private func transition(to newState: MIDIPlayerState) {
        state = newState
        Task { [publisher] in
            await publisher.publishState(newState)
        }
    }

    private func noteDeviceEvent(_ event: AudioDeviceEvent) {
        switch event {
        case .noDevice:
            // Events hop onto the actor asynchronously: a transient failure
            // may be reported after a later restart already succeeded. A live
            // render shell means the device is up — never mark it down then.
            if startAudio, audio.isRunning { return }
            deviceDown = true
            if current != nil {
                transition(to: .failed(.audioDeviceUnavailable))
            }
        case .willSleep:
            // Render callbacks stop: AudioEngine already paused RT; mirror to paused
            // (never show playing with no sound) and record the interrupt.
            deviceDown = true
            if state == .playing {
                if var song = current {
                    song.diagnostics.append(
                        Diagnostic(
                            severity: .warning, code: .audioSessionInterrupted,
                            message: "System sleep paused playback (wake stays paused)"
                        ))
                    current = song
                }
                transition(to: .paused)
            }
        case .didWake:
            deviceDown = false
            retryReacquireSlot0()
            let latest = audio.core.currentTransportUpdate()
            if latest.awaitingPacing, latest.pacingFreezeID != 0 {
                // A fold frozen across the sleep: re-fire its resume now
                // that renders flow again (the gate re-evaluates the drain).
                handledPacingFreezeID = latest.pacingFreezeID
                fireFoldResume(freezeID: latest.pacingFreezeID)
            }
        case .configurationChanged:
            // AudioEngine paused/rebuilt/resumed gaplessly; MIDIPlayerEngine holds state. A rebuild
            // that succeeds after an earlier failure is the device coming
            // back: reconnect by itself (stays paused — never auto-sounds).
            deviceDown = false
            retryReacquireSlot0()
            if state == .failed(.audioDeviceUnavailable), current != nil {
                _ = try? runCommand(.pause, timeout: 2)
                transition(to: .paused)
            }
        }
    }

    private func noteTransportUpdate(_ update: TransportUpdate) {
        // Re-read: the delivered sample may predate a just-completed
        // seek/replay/load (sticky ended + fresh read = race-free; those
        // commands clear the snapshot synchronously before completing).
        let latest = audio.core.currentTransportUpdate()
        if state == .playing, audio.core.mixerFailed {
            transition(to: .failed(.backendInitFailed("SharedMixer output failed")))
            return
        }
        if state == .playing, latest.reachedEnd {
            transition(to: .ended)
        }
        // Loop-fold freeze (§6.4): the RT side already began the fold diff;
        // wait the drain out, then release that exact freeze ID. Keyed by
        // monotonic `pacingFreezeID` so consecutive folds that re-freeze
        // within one 30 Hz/5 Hz telemetry poll never miss a trigger, and
        // stale fold resumes can never unblock a newer fold or a seek.
        if latest.awaitingPacing, latest.pacingFreezeID != 0,
            latest.pacingFreezeID != handledPacingFreezeID
        {
            handledPacingFreezeID = latest.pacingFreezeID
            fireFoldResume(freezeID: latest.pacingFreezeID)
        }
    }

    /// Kicks one control-side pin/apply pass when RT reported unpinned
    /// preset selections. Safe point: transport just paused (no events in
    /// flight) and no candidate build is running (it reads pinned sets).
    private func servicePendingFluidPresetsIfNeeded() {
        guard !servicingPendingPresets, candidateTask == nil, let song = current,
            song.backendIDs == [.fluidsynth],
            let fluid = song.backends.first as? FluidSynthBackend,
            fluid.pendingApproxCount > 0
        else { return }
        servicingPendingPresets = true
        let songGeneration = song.generation
        Task { [weak self] in
            await self?.servicePendingFluidPresets(
                fluid: fluid, songGeneration: songGeneration)
        }
    }

    /// Explicit control-side hook (UI/tests): pin + apply queued presets.
    /// The caller must guarantee transport is not playing.
    public func applyPendingPresetRequests() async throws {
        guard !servicingPendingPresets, candidateTask == nil,
            let song = current, song.backendIDs == [.fluidsynth],
            let fluid = song.backends.first as? FluidSynthBackend
        else { return }
        guard fluid.pendingApproxCount > 0 || presetServiceFailure else { return }
        servicingPendingPresets = true
        defer { servicingPendingPresets = false }
        try await performPendingPresetService(
            fluid: fluid, songGeneration: song.generation)
    }

    private func servicePendingFluidPresets(
        fluid: FluidSynthBackend, songGeneration: UInt64
    ) async {
        defer { servicingPendingPresets = false }
        guard current?.generation == songGeneration,
            let live = current?.backends.first, live === fluid
        else { return }
        // Nobody rethrows here: `performPendingPresetService` itself records
        // the failure as a diagnostic and puts the synth back.
        try? await performPendingPresetService(
            fluid: fluid, songGeneration: songGeneration)
    }

    private func performPendingPresetService(
        fluid: FluidSynthBackend, songGeneration: UInt64
    ) async throws {
        guard current?.generation == songGeneration,
            let live = current?.backends.first, live === fluid
        else { return }
        do {
            try runCommand(.releaseBackend(0))
            if presetServiceFailure {
                throw EngineError.backendInitFailed("injected preset service failure")
            }
            fluid.servicePendingPresetRequests()
            try runCommand(.acquireBackend(0, backend: fluid))
        } catch {
            noteFailedPresetService(error, fluid: fluid, songGeneration: songGeneration)
            throw error
        }
    }

    /// A failed service may have released slot 0 without re-acquiring it
    /// (device outage or a timed-out wait between the two commands): the
    /// song would then play on in silence. Record why, and put the synth
    /// back — now while the device is up, otherwise on the next
    /// device-back event.
    private func noteFailedPresetService(
        _ error: Error, fluid: FluidSynthBackend, songGeneration: UInt64
    ) {
        var outcome = "synth re-acquired"
        if current?.generation == songGeneration,
            let live = current?.backends.first, live === fluid
        {
            if !reacquireSlot0(fluid, songGeneration: songGeneration) {
                outcome = "synth returns once the audio device is back"
            }
        }
        guard var song = current else { return }
        song.diagnostics.append(
            Diagnostic(
                severity: .warning, code: .presetServiceFailed,
                message: "SoundFont preset update failed (\(error)); \(outcome)"))
        current = song
    }

    /// True once slot 0 holds `fluid` again; false when the device is down
    /// and the re-acquire was deferred to the next device-back event.
    private func reacquireSlot0(
        _ fluid: FluidSynthBackend, songGeneration: UInt64
    ) -> Bool {
        if !deviceDown {
            do {
                try runCommand(.acquireBackend(0, backend: fluid))
                return true
            } catch {}
        }
        pendingReacquire = (fluid, songGeneration)
        return false
    }

    /// Device is back: finish a re-acquire the failed service had to defer.
    private func retryReacquireSlot0() {
        guard let deferred = pendingReacquire else { return }
        pendingReacquire = nil
        guard current?.generation == deferred.songGeneration,
            let live = current?.backends.first, live === deferred.backend
        else { return }
        _ = reacquireSlot0(deferred.backend, songGeneration: deferred.songGeneration)
    }

    /// Releases one pacing freeze once its drain completes (fold resumes).
    private func fireFoldResume(freezeID: UInt64) {
        Task { [weak self] in
            guard let self else { return }
            try? await self.pacingGate.waitForDrain()
            await self.postFoldResume(freezeID: freezeID)
        }
    }

    private func postFoldResume(freezeID: UInt64) {
        // No callbacks, no resume (re-fired on wake if still frozen).
        guard !deviceDown else { return }
        guard
            let sequence = audio.core.commands.post(
                .resumeFoldPacing(freezeID: freezeID), generation: generation, timeout: 5)
        else { return }
        // command channel 1:1 protocol: consume the resume's own completion (applies next
        // render; stale resumes complete too) so its return slot releases.
        _ = awaitCompletion(sequence: sequence, timeout: 5)
    }

}

// MARK: - Load pipeline (pure control-side build; MIDIPlayerEngine's Task runs it)

extension MIDIPlayerEngine {
    /// Resolves a selection to one backend (Phase 1: single-backend songs).
    /// Like load, automatic honors the container, then XG and MT-32, before
    /// considering GM/GS emulation. FluidSynth handles unsupported sources.
    fileprivate func resolveBackend(
        _ selection: BackendSelection, song: ActiveSong, manualStandard: MIDIStandard? = nil,
        mt32ROMDirectory: URL? = nil, mt32MachineID: String? = nil
    ) -> BackendID {
        // An applied per-song playbackSource wins every rebuild of this
        // song (setBackend / standard-change handoffs), exactly like the
        // per-song MT-32 ROM override wins over the saved machine. A
        // GM2 requirement a non-GM2 exact emu88 model cannot serve falls
        // through to the normal resolution instead.
        if !song.playbackFellBack, let playbackBackend = song.playbackBackend {
            let needsGM2 =
                manualStandard.map { $0 == .gm2 }
                ?? song.detectedStandards.contains(.gm2)
            let gm2Blocked = playbackBackend == .emu88 && needsGM2
                && (song.playbackModelID.map { !RolandROMs.supportsGM2($0) }
                    ?? !backendFactory.emu88SupportsGM2)
            if !gm2Blocked { return playbackBackend }
        }
        let hasFakeMT32 = backendFactory.hasInjectedMT32Emulator
        switch selection {
        case .automatic:
            if song.metadata.container.isOPNA { return .opna }
            let standards = song.perSegmentSource.flatMap { $0 }
            if (manualStandard == .xg
                || (manualStandard == nil && !standards.isEmpty
                    && standards.allSatisfy { $0 == .xg }))
                && MU2000Backend.available
            {
                return .mu2000
            }
            // A manual standard overrides the detected one; only MT-32 asks
            // for the emulator.
            let wantsMT32: Bool
            if let manualStandard {
                wantsMT32 = manualStandard == .mt32
            } else {
                wantsMT32 = !standards.isEmpty && standards.allSatisfy { $0 == .mt32 }
            }
            let available =
                hasFakeMT32
                || MT32ROMCoordinator.mt32ROMsAvailable(
                    directory: mt32ROMDirectory, machineID: mt32MachineID)
            if wantsMT32 { return available ? .mt32 : .fluidsynth }
            return backendFactory.automaticGMGSBackend(
                detected: song.detectedStandards, locked: manualStandard, profile: soundFontProfile,
                explicit: song.explicitSoundFontPaths, embeddedDLS: song.embeddedDLS != nil)
        case .fixed(let id):
            return id
        }
    }

    /// Internal (not fileprivate) for the @testable entry-budget test.
    static func prepare(
        url: URL, options: LoadOptions, selection: BackendSelection,
        lockedStandard: MIDIStandard?, generation: UInt64, profile: SoundFontProfile,
        liveBackends: [any AudioSynthBackend]?, liveIDs: [BackendID]?,
        liveStacks: [String]?, liveCatalogs: [PresetSourceID: PresetCatalog]?,
        liveDLS: Data?, gate: (@Sendable () async -> Void)? = nil,
        mt32ROMDirectory: URL? = nil, mt32MachineID: String? = nil,
        mt32ExplicitROMOverride: Bool = false,
        backendFactory: any BackendFactory = LiveBackendFactory(),
        oplBankPath: String? = nil, oplMode: OPL3Mode = .professional,
        fluidOptions: FluidSynthOptions = .default,
        budgetLimit: Int? = nil
    ) async throws -> ActiveSong {
        await gate?()
        return try SongPreparer.prepareSong(
            url: url, options: options, selection: selection,
            lockedStandard: lockedStandard, generation: generation, profile: profile,
            liveBackends: liveBackends, liveIDs: liveIDs, liveStacks: liveStacks,
            liveCatalogs: liveCatalogs, liveDLS: liveDLS,
            mt32ROMDirectory: mt32ROMDirectory, mt32MachineID: mt32MachineID,
            mt32ExplicitROMOverride: mt32ExplicitROMOverride,
            backendFactory: backendFactory,
            oplBankPath: oplBankPath, oplMode: oplMode,
            fluidOptions: fluidOptions,
            budgetLimit: budgetLimit)
    }

    /// Trim (spec: equivalent to seeking to first-note-minus-100 ms).
    fileprivate func trimLeadingSilence() async throws {
        guard let song = current, let first = song.prepared.segments.first else {
            return
        }
        let target = PreparedSong.trimmedStartSeconds(events: first.events, tempoMap: first.tempoMap)
        // Already at the start (first note within 100 ms of 0): a seek to 0
        // is a no-op for the cursor but still re-gates the device through a
        // full MT-32 diff, so skip it (the load already left us at 0).
        guard target > 0 else { return }
        try await seek(to: target)
    }
}
