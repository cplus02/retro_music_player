// SPDX-License-Identifier: GPL-3.0-or-later
// E19: MIDIPlayerEngine facade actor — state machine, latest-wins loads,
// candidate isolation, transport/mixer, queries, streams (§2.3, §7.4).
//
// E19 is control-side only: it prepares everything (parse → prescan → route →
// engines → keyframes → backends) and drives E17's RT core exclusively through
// AudioCommands (results return via completions). Actor methods suspend (never
// block), so background loads interleave with live transport (§2.3 latest-wins
// requires exactly this: controls act on the current generation mid-load).
//
// Key contracts (see E13–E18 worklogs for rationale):
// - Payload retention: E19 holds current + previous payloads; the previous
//   drops only after its retirement completion (nothing deallocs on RT).
// - Synthetic resets: every song's streams get per-port reset inputs prepended
//   (unless the file sets up within 480 ticks) — establishes E16 drums and
//   default selections, and cleans narrow-gate-reused backends. Without this,
//   setup-less files would play drums as piano.
// - Transport survives commits (E13 preserves); mutes/solos clear (E19
//   explicitly unmutes the previous set post-commit).
// - Pacing: seeks/folds needing MT-32 digest go through the E14 gate (E22
//   implements; Phase 1 backends never pace — the default gate resumes
//   immediately, which is correct, not a stub).

import Foundation
import MidiAudio
import MidiBackends
import MidiCompat
import MidiEngineCore
import MidiSequencer
import Synchronization

// MARK: - Private song + mute records (actor-confined)

/// Internal (not fileprivate/private) for the @testable entry-budget test.
struct ActiveSong: Sendable {
    var generation: UInt64
    var url: URL
    var prepared: PreparedSong
    var streams: [[ScheduledEvent]]
    /// Per-segment base engines (E11b): chase computation replays from the
    /// target segment's own standards. Position-aligned with prepared.
    var baseEngines: [[CompatEngine]]
    /// Per-segment destination initial standards (E11b): E13 re-profiles
    /// at each Type 2 boundary.
    var perSegmentStandards: [[DestPortStandard]]
    /// Per-segment source standards (E11b backend/route rebuilds).
    var perSegmentSource: [[MIDIStandard]]
    var tracker: ActiveNoteTracker
    var routing: PortRouting
    var keyframes: [[KeyframeIndex]]
    var backends: [any AudioSynthBackend]
    var backendIDs: [BackendID]
    var stackPaths: [String]
    /// RMI embedded DLS (kept iff the load used it; backend rebuilds reuse it).
    var embeddedDLS: Data?
    /// AU selection (reused when setBackend rebuilds an audiounit backend).
    var auUnit: AudioUnitSelection
    /// MT-32 ROM sources this song loaded with (rebuild fidelity for
    /// setBackend; nil when the target is not mt32).
    var mt32ROMDirectory: URL?
    var mt32MachineID: String?
    var arena: PayloadArena
    var metadata: SongMetadata
    var lyrics: [[(tick: UInt32, text: String)]]
    var lyricsTimeline: LyricsTimeline
    var score: ScoreTimelineSnapshot
    var diagnostics: [Diagnostic]
    var loopApplies: [[LoopApply]]
    var loopNeedsPacing: [Bool]
    var catalogs: [PresetSourceID: PresetCatalog]
    // E26 (v1.7): per-standard stacks actually in force, their file
    // identities, and the honest per-destination-port report.
    var soundFontProfileUsed: SoundFontProfile
    var explicitSoundFontPaths: [String]?
    var resolvedStacks: [MIDIStandard: [String]]
    var missingStacks: [MIDIStandard: [String]]
    var stackIdentities: [String: SoundFontFileIdentity]
    var soundFontReport: ActiveSoundFontReport?
    // E27 (v1.8): only the per-song explicit LoadOptions override is stored;
    // nil means setBackend/apply read the latest saved settings.
    var mt32ROMOverrideDirectory: URL?
    var mt32ROMOverrideMachineID: String?
    var mt32ExplicitROMOverride: Bool
    var mt32ROMSet: MT32ROMSet?
    /// The live MT-32 device already holds the segment-0 setup DT1s (the load
    /// silent-drive drained): the RT stream withholds their live re-send
    /// (K2TEST10_10). Set once in prepare(); re-synced post-handoff via
    /// adoptLoopData after the seek chase restores the fresh device.
    var setupSysExPreloaded: Bool
}

/// File identity for SoundFont change detection (path + size + mtime).
struct SoundFontFileIdentity: Sendable, Equatable {
    var size: Int64
    var modified: TimeInterval
}

/// Resolved effective stack per standard (valid paths top-down).
struct ResolvedSoundFontStacks: Sendable {
    var byStandard: [MIDIStandard: [String]]
    var missingByStandard: [MIDIStandard: [String]]
    var union: [String]
    var identities: [String: SoundFontFileIdentity]
}

/// Fully prepared E26 swap candidate (never touches the live synth).
struct FontSwapCandidate: Sendable {
    var backend: any AudioSynthBackend
    var catalogs: [PresetSourceID: PresetCatalog]
    var catalogsByStandard: [MIDIStandard: PresetCatalog]
    var baseEngines: [[CompatEngine]]
    var keyframes: [[KeyframeIndex]]
    var loopApplies: [[LoopApply]]
    var loopNeedsPacing: [Bool]
    var resolved: ResolvedSoundFontStacks
    var report: ActiveSoundFontReport
}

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

private struct MuteKey: Hashable, Sendable {
    var sourcePort: UInt8
    var sourceChannel: UInt8
    var destBackend: Int
    var destPort: UInt8
    var destChannel: UInt8
}

public actor MIDIPlayerEngine {
    private let audio: AudioEngine
    private let publisher: TelemetryPublisher
    private var soundFontProfile: SoundFontProfile
    private var pacingGate: any PacingGate
    private let startAudio: Bool
    /// Serializes manual pumps (tests + the MT32PacingGate share it).
    private nonisolated let pumpLock = NSLock()
    /// Render core alias for the nonisolated test pump (E17's core is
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
    /// In-house OPL3 knobs. Applied when that engine is built. Defaults
    /// match the ear-verified offline renders (smart off, both trims on, 4 chips).
    private var savedOplSmart: Float = 0
    private var savedOplHonky = true
    private var savedOplModTrem = true
    /// Fixed at 4 virtual chips (72 voices); no user setting.
    private let savedOplChips = 4
    /// One line after OPL3 load failure. Cleared by a successful OPL3 build.
    private var fmFallbackNoticeStored: String?
    /// Last fold-pacing freeze ID for which a resume waiter was spawned (§6.4).
    /// Keyed by monotonic ID (not a boolean rising edge) so consecutive fast
    /// folds that complete and re-freeze between telemetry polls never deadlock.
    private var handledPacingFreezeID: UInt64 = 0
    /// Render callbacks unavailable (sleep/device loss; E17): commands fail
    /// fast with audioDeviceUnavailable instead of stalling on timeouts.
    /// Cleared by wake, unload, or a successful audio start.
    private var deviceDown = false
    /// Master gain set while the render shell was not running (applied by
    /// `ensureAudio` once it starts; see `setMasterGainDB`).
    private var pendingMasterGain: Float?
    /// P2-06b: latest committed sound-stage settings (song loads and exports
    /// use these) and the RT snapshot waiting for the render shell to start.
    private var latestSoundStage = SoundStageSettings()
    private var pendingSoundStage: SoundStageRT?
    private var soundStageGeneration: UInt32 = 0
    /// Orphan completions skipped by `awaitCompletion` (test visibility).
    private var staleCompletionsDiscarded = 0
    private var mutedKeys: Set<MuteKey> = []
    private var soloKeys: Set<MuteKey> = []
    /// E26/E27 hot-swap coordination (latest-wins + serialized handoff).
    private var soundFontEditGeneration: UInt64 = 0
    private var mt32EditGeneration: UInt64 = 0
    /// §5 dynamic SoundFont fallback: one control-side pin/apply at a time.
    private var servicingPendingPresets = false
    /// Slot-0 synth a failed preset service left released while the device
    /// was down; re-acquired on the next device-back event.
    private var pendingReacquire: (backend: FluidSynthBackend, songGeneration: UInt64)?
    /// Test seam: fails the preset service right after the synth was
    /// released, so the diagnostic + re-acquire path is testable.
    private var presetServiceFailure = false
    private let soundFontSwapLock = SoundFontSwapLock()
    private let mt32SwapLock = SoundFontSwapLock()
    private var soundFontSwapGate: (@Sendable () async -> Void)?
    private var mt32SwapGate: (@Sendable () async -> Void)?
    private var soundFontSwapBudgetLimit: Int?
    private var mt32HandoffFailure = false
    /// Backend construction (live by default; tests inject a factory
    /// carrying a fake MT-32 emulator — ROM-free E23 integration tests).
    private let backendFactory: any BackendFactory

    /// - Parameter startAudio: false keeps AVAudioEngine untouched (headless
    ///   tests pump `core` manually; production always passes true).
    public init(
        soundFontProfile: SoundFontProfile = SoundFontProfile(defaultStack: []),
        pacingGate: (any PacingGate)? = nil,
        startAudio: Bool = true
    ) {
        self.audio = AudioEngine()
        self.unsafeCore = audio.core
        self.publisher = TelemetryPublisher(core: audio.core)
        self.soundFontProfile = soundFontProfile
        self.pacingGate = pacingGate ?? ImmediatePacingGate()
        self.backendFactory = LiveBackendFactory()
        self.startAudio = startAudio
        Task { await publisher.start() }
        audio.onDeviceEvent = { [weak self] event in
            Task { await self?.noteDeviceEvent(event) }
        }
    }

    init(
        soundFontProfile: SoundFontProfile = SoundFontProfile(defaultStack: []),
        pacingGate: (any PacingGate)? = nil,
        backendFactory: any BackendFactory,
        startAudio: Bool = true
    ) {
        self.audio = AudioEngine()
        self.unsafeCore = audio.core
        self.publisher = TelemetryPublisher(core: audio.core)
        self.soundFontProfile = soundFontProfile
        self.pacingGate = pacingGate ?? ImmediatePacingGate()
        self.backendFactory = backendFactory
        self.startAudio = startAudio
        Task { await publisher.start() }
        audio.onDeviceEvent = { [weak self] event in
            Task { await self?.noteDeviceEvent(event) }
        }
    }

    // MARK: - Load (latest-wins, candidate isolation, §7.4 commit)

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
        let oplChips = savedOplChips
        let oplSmart = savedOplSmart
        let oplHonky = savedOplHonky
        let oplTrem = savedOplModTrem
        let task = Task<ActiveSong, Error> {
            var song = try await Self.prepare(
                url: url, options: options, selection: selection, lockedStandard: locked,
                generation: myGeneration, profile: profile, liveBackends: liveBackends,
                liveIDs: liveIDs, liveStacks: liveStacks, liveCatalogs: liveCatalogs,
                liveDLS: liveDLS, gate: prepareGate,
                mt32ROMDirectory: mt32ROMDirectory, mt32MachineID: mt32MachineID,
                mt32ExplicitROMOverride: mt32ExplicitROMOverride,
                backendFactory: backendFactory,
                oplChips: oplChips, oplSmart: oplSmart,
                oplHonkyTrim: oplHonky, oplModTremoloTrim: oplTrem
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
            candidateTask = nil
            if myGeneration == generation, current == nil {
                transition(to: .idle)
            }
            if error is CancellationError {
                throw EngineError.cancelled
            }
            throw error
        }
        candidateTask = nil
        // v1.7 A3: a Profile edit that saved while this candidate was still
        // preparing does not revoke the load; re-prepare once with the latest
        // saved profile, then commit.
        if options.soundFonts == nil, song.backendIDs.first == .fluidsynth {
            var reattempts = 0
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
                    oplChips: oplChips, oplSmart: oplSmart,
                    oplHonkyTrim: oplHonky, oplModTremoloTrim: oplTrem
                )
                song.generation = myGeneration
                reattempts += 1
            }
        }
        guard myGeneration == generation else {
            throw EngineError.cancelled  // revoked while preparing (never resurrect)
        }
        if case .fixed(.opl3) = selection, song.backendIDs.first != .opl3 {
            fmFallbackNoticeStored =
                song.diagnostics.last(where: { $0.code == .oplEngineFailed })?.message
                ?? OPL3Backend.fallbackNotice
            savedSelection = .fixed(.adlmidi)
        } else if song.backendIDs.first == .opl3 {
            fmFallbackNoticeStored = nil
        }
        // Commit awaits completions, which flow from render — the engine must
        // be running first (boots paused: silence until play(); headless tests
        // no-op here and pump manually). Without this, first load stalls ~25 s
        // on command timeouts (caught by midi-cli play).
        do {
            try ensureAudio()
            try await commit(song)
        } catch {
            if myGeneration == generation, current == nil {
                transition(to: .idle)
            }
            throw error
        }
        // Live standard for this song only (nil = global lock / detection).
        liveSongStandard = options.songStandard
        if options.trimLeadingSilence {
            try await trimLeadingSilence()
        }
    }

    /// Cancels everything and returns to idle (E17 clears + flatlines p.8).
    public func unload() async {
        generation += 1
        candidateTask?.cancel()
        candidateTask = nil
        mutedKeys = []
        soloKeys = []
        if !deviceDown {
            if let sequence = audio.core.commands.post(
                .unload, generation: generation, timeout: 5)
            {
                _ = awaitCompletion(sequence: sequence, timeout: 5)
            }
        }
        deviceDown = false  // fresh start; the next load re-probes
        if let song = current {
            for backend in song.backends {
                (backend as? ArenaConsumingBackend)?.setActiveArena(nil)
            }
        }
        current = nil
        liveSongStandard = nil
        transition(to: .idle)
    }

    /// Offline WAV render (E20): builds a fresh candidate with an independent
    /// backend stack (never the live synth — export must not disturb playback)
    /// and renders it through E18's exporter. The blocking render loop runs
    /// in a detached background task (E28); the actor only prepares.
    /// Generation 0: export never commits.
    public func renderOffline(
        url: URL, loadOptions: LoadOptions, to outputURL: URL,
        exportOptions optionsIn: ExportOptions
    ) async throws {
        var stagedOptions = optionsIn
        if stagedOptions.applySoundStage, stagedOptions.soundStage == nil {
            stagedOptions.soundStage = latestSoundStage  // snapshot at export start
        }
        let exportOptions = stagedOptions
        let selection = loadOptions.backend ?? savedSelection
        let locked =
            loadOptions.songStandard ?? loadOptions.standardOverride
            ?? savedStandardOverride
        let song = try await Self.prepare(
            url: url, options: loadOptions, selection: selection, lockedStandard: locked,
            generation: 0, profile: soundFontProfile, liveBackends: nil,
            liveIDs: nil, liveStacks: nil, liveCatalogs: nil, liveDLS: nil,
            mt32ROMDirectory: loadOptions.mt32ROMDirectory ?? savedMT32ROMDirectory,
            mt32MachineID: loadOptions.mt32MachineID ?? savedMT32MachineID,
            mt32ExplicitROMOverride:
                loadOptions.mt32ROMDirectory != nil || loadOptions.mt32MachineID != nil,
            backendFactory: backendFactory,
            oplChips: savedOplChips, oplSmart: savedOplSmart,
            oplHonkyTrim: savedOplHonky, oplModTremoloTrim: savedOplModTrem
        )
        if case .fixed(.opl3) = selection, song.backendIDs.first != .opl3 {
            let notice =
                song.diagnostics.last(where: { $0.code == .oplEngineFailed })?.message
                ?? OPL3Backend.fallbackNotice
            throw EngineError.backendInitFailed(notice)
        }
        let payload = CommitSongPayload(
            song: SequencerSong(
                prepared: song.prepared, streams: song.streams,
                loopApplies: song.loopApplies, loopNeedsPacing: song.loopNeedsPacing,
                lyrics: song.lyrics,
                perSegmentStandards: song.perSegmentStandards,
                setupSysExPreloaded: song.setupSysExPreloaded
            ),
            midiBackends: song.backends.map { $0 as any MIDISinkBackend },
            engines: song.baseEngines.first ?? [], tracker: song.tracker,
            router: song.routing
        )
        // Export backends need the song arena too (raw SysEx + MTS handles
        // resolve against it; without this, exports silently drop SysEx).
        for backend in song.backends {
            (backend as? ArenaConsumingBackend)?.setActiveArena(song.arena)
        }
        // E28: run the blocking loop off-actor so the facade stays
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

    private func commit(_ song: ActiveSong) async throws {
        // Land stopped (§2.3: every load ends in ready, never auto-playing —
        // pause BEFORE the swap so not one block of the new song sounds).
        // (E17's RT commit itself swaps-and-continues by contract; the stop
        // is E19's Facade-level decision, not the render core's.)
        try runCommand(.pause, timeout: 5)
        let payload = CommitSongPayload(
            song: SequencerSong(
                prepared: song.prepared, streams: song.streams,
                loopApplies: song.loopApplies, loopNeedsPacing: song.loopNeedsPacing,
                lyrics: song.lyrics,
                perSegmentStandards: song.perSegmentStandards,
                setupSysExPreloaded: song.setupSysExPreloaded
            ),
            midiBackends: song.backends.map { $0 as any MIDISinkBackend },
            engines: song.baseEngines.first ?? [], tracker: song.tracker,
            router: song.routing
        )
        if current == nil {
            // First song: stopped-side prime (E13's buffers presize off-RT;
            // the RT commit then skips its adopt — E17 contract).
            audio.core.primeStoppedSong(payload)
        }
        if let stage = pendingSoundStage {
            pendingSoundStage = nil
            try runCommand(.setSoundStage(stage))
        }
        try runCommand(.commitSong(payload), timeout: 10)
        await publisher.adoptSong(
            generation: song.generation, enrichment: enrichment(for: song)
        )
        // Retained transport re-applied (idempotent: E13 preserves across
        // adopts, so this only matters for the first song — uniform anyway).
        try runCommand(.transpose(savedTranspose))
        try runCommand(.tempoScale(savedTempoScale))
        try runCommand(.loopMode(savedLoopMode))
        // Mutes/solos clear on song change (destinations may differ): unmute
        // whatever the previous song muted, then drop the sets.
        for key in mutedKeys {
            try runCommand(
                .mute(
                    ChannelMute(
                        sourcePort: key.sourcePort, sourceChannel: key.sourceChannel,
                        destBackend: key.destBackend, destPort: key.destPort,
                        destChannel: key.destChannel, enabled: false
                    ))
            )
        }
        for key in soloKeys {
            try runCommand(
                .solo(
                    ChannelMute(
                        sourcePort: key.sourcePort, sourceChannel: key.sourceChannel,
                        destBackend: key.destBackend, destPort: key.destPort,
                        destChannel: key.destChannel, enabled: false
                    ))
            )
        }
        mutedKeys = []
        soloKeys = []
        // Retire the previous generation (its payload drops control-side only
        // after RT confirms — no array storage deallocs on RT, by protocol).
        if current != nil {
            try runCommand(.retireGeneration(song.generation))
        }
        current = song
        adoptPacingGate(for: song.backends)
        for backend in song.backends {
            (backend as? ArenaConsumingBackend)?.setActiveArena(song.arena)
        }
        transition(to: .ready)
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

    /// §7.4 handoff shared by E26/E27/setBackend: release → acquire → optional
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
        pacingIsMT32: Bool, newRouting: PortRouting?, newTracker: ActiveNoteTracker?
    ) async throws -> HandoffOutcome {
        let position = audio.core.currentTransportUpdate().position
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
            let setup = Self.mt32SetupWrites(
                keyframes: candidate.keyframes[segmentPosition],
                segments: candidate.prepared.segments,
                segmentIndex: segmentPosition, backendCount: candidate.backends.count
            )
            _ = MT32SilentDrive.drive(backends: candidate.backends, writes: setup)
        }
        var releasedOld = false
        var acquiredCandidate = false
        do {
            for index in old.backends.indices {
                try runCommand(.releaseBackend(index))
            }
            releasedOld = true
            try runCommand(.acquireBackend(0, backend: candidate.backends[0]))
            acquiredCandidate = true
            if pacingIsMT32, mt32HandoffFailure {
                throw EngineError.backendInitFailed(
                    "injected MT-32 handoff failure")
            }
            if let newRouting { try runCommand(.setRouting(newRouting)) }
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
            for backend in candidate.backends {
                (backend as? ArenaConsumingBackend)?.setActiveArena(candidate.arena)
            }
            if pacingIsMT32 { adoptPacingGate(for: candidate.backends) }
            try await seekToSegment(
                position.segment, tick: UInt32(max(0, position.tick)), song: candidate
            )
            // Post-seek flag sync (K2TEST10_10): the seek chase restored full
            // state on the fresh device (MT-32 seeks always gate + drain), so
            // the live stream can now withhold tick-0 setup re-sends.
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
                _ = try? runCommand(.setRouting(old.routing), timeout: 5)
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
            _ = try? await seekToSegment(
                position.segment, tick: UInt32(max(0, position.tick)), song: old
            )
            throw error
        }
        if let superseded = supersededHandoff(old: old) {
            abandonCandidateIfUnloaded()
            return superseded
        }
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
        if let stage = pendingSoundStage {
            pendingSoundStage = nil
            _ = try? runCommand(.setSoundStage(stage), timeout: 2)
        }
    }

    /// Posts one command and awaits its sequenced completion (E14 1:1).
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
            if done.sequence == sequence { return true }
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
    /// Pause-before-seek keeps the E14 1:1 completion order trivially safe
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
        let first = song.prepared.segments[0]
        try await seekToSegment(first.index, tick: 0, song: song)
    }

    private func seekToSegment(_ segment: Int, tick: UInt32, song: ActiveSong) async throws {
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
        let setupUnion = Self.mt32SetupWrites(
            keyframes: song.keyframes[position], segments: song.prepared.segments,
            segmentIndex: position, backendCount: song.backends.count
        )
        // Chase replays from the TARGET segment's own base engines (E11b).
        let segBases = song.baseEngines[position]
        for (backendIndex, base) in segBases.enumerated() {
            let target = StateChaser.computeTargetState(
                atTick: tick, events: song.prepared.segments[position].events,
                keyframes: song.keyframes[position][backendIndex], routing: song.routing,
                arena: song.arena, baseEngine: base
            )
            engines.append(StateChaser.prepareEngine(base: base, target: target))
            let backend = song.backends[backendIndex]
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
                // MT-32 DT1 target rides in the package (E14 diffs on render —
                // ordered, raceless, devices preserved).
                writes =
                    setupUnion[backendIndex]
                    + target.pacingWrites.map {
                        MT32TargetWrite(device: $0.device, address: $0.address, data: $0.data)
                    }
                // Chase shorts ride paced (after the diff — never under a
                // reset, which would wipe them); drums stay immediate (no-op).
                let split = Self.splitMT32Chase(
                    apply.events,
                    explicitLevels: Self.explicitMT32LevelControllers(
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
        if needsPacing {
            // The gate reads backend drain state, which only exists once the
            // render thread has actually applied the .seek (begun the diff).
            // With a live callback, wait for that first — otherwise the gate
            // sees the pre-seek "idle" state, reports drained at once, and
            // resume lands in the same block: sound starts before the MT-32
            // timbres/programs were restored.
            try await awaitSeekApplied(sequence: seekSequence)
            // §6.3 + §7.4: E17 holds the cursor muted until the gate drains.
            // Pump-mode budget overrun (ready/no-callback, pathological):
            // unfreeze ungated rather than hang — the diff restarts empty
            // on resume and converges live.
            do {
                try await pacingGate.waitForDrain()
            } catch is CancellationError {
                throw EngineError.cancelled
            } catch is MT32DriveError {
                // Budget spent: fall through to resume (see above).
            }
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
            // E14 1:1 protocol: the seek's completion lands first (full await
            // semantics), the resume's own right after — consume both so the
            // return reservation is released.
            guard awaitCompletion(sequence: seekSequence, timeout: 10) else {
                throw EngineError.audioDeviceUnavailable
            }
            guard awaitCompletion(sequence: resumeSequence, timeout: 10) else {
                throw EngineError.audioDeviceUnavailable
            }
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
        let clamped = min(4, max(0.25, scale))
        savedTempoScale = clamped
        guard current != nil else { return }  // idle/loading: saved for next load
        try runCommand(.tempoScale(clamped))
    }

    public func setTranspose(_ semitones: Int8) throws {
        let clamped = min(12, max(-12, semitones))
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
        guard let dest = song.routing[sourcePort, sourceChannel] else {
            return  // dropped channel: no-op success (nothing to mute)
        }
        let key = MuteKey(
            sourcePort: sourcePort, sourceChannel: sourceChannel,
            destBackend: Int(dest.backend), destPort: dest.port, destChannel: dest.channel
        )
        if muted {
            mutedKeys.insert(key)
        } else {
            mutedKeys.remove(key)
        }
        try runCommand(
            .mute(
                ChannelMute(
                    sourcePort: sourcePort, sourceChannel: sourceChannel,
                    destBackend: Int(dest.backend), destPort: dest.port,
                    destChannel: dest.channel, enabled: muted
                ))
        )
    }

    public func setSolo(sourcePort: UInt8, sourceChannel: UInt8, soloed: Bool) throws {
        guard let song = current else {
            throw EngineError.invalidStateTransition(from: "\(state)", action: "setSolo")
        }
        guard let dest = song.routing[sourcePort, sourceChannel] else {
            return
        }
        let key = MuteKey(
            sourcePort: sourcePort, sourceChannel: sourceChannel,
            destBackend: Int(dest.backend), destPort: dest.port, destChannel: dest.channel
        )
        if soloed {
            soloKeys.insert(key)
        } else {
            soloKeys.remove(key)
        }
        try runCommand(
            .solo(
                ChannelMute(
                    sourcePort: sourcePort, sourceChannel: sourceChannel,
                    destBackend: Int(dest.backend), destPort: dest.port,
                    destChannel: dest.channel, enabled: soloed
                ))
        )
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
            savedSelection, standards: song.perSegmentSource.flatMap { $0 },
            manualStandard: effectiveStandardOverride,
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
        if song.backendIDs.count == 1, song.backendIDs.first == target, !lockNeedsStack {
            try await relockCurrentSong(standard: effectiveStandardOverride)
        } else {
            try await setBackend(savedSelection, force: true, persistSelection: false)
        }
    }

    /// Relocks the live engines and rebuilds keyframes/loop data. Locks apply
    /// to every port (song-wide override); no backend is swapped.
    private func relockCurrentSong(standard: MIDIStandard?) async throws {
        guard let song = current else { return }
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
        var live = song
        live.baseEngines = rebuilt.baseEngines
        live.keyframes = rebuilt.keyframes
        let loopData = SongPreparer.buildLoopData(
            prepared: song.prepared, keyframes: live.keyframes, baseEngines: live.baseEngines,
            backends: song.backends, isMT32: song.backendIDs.first == .mt32
        )
        live.loopApplies = loopData.applies
        live.loopNeedsPacing = loopData.needsPacing
        // Submit the rebuilt loop-start chase (E12c): folds must chase with
        // the override, not the stale pre-override snapshot. Backends are
        // untouched, so the device keeps whatever setup it holds.
        try runCommand(
            .adoptLoopData(
                applies: live.loopApplies, needsPacing: live.loopNeedsPacing,
                setupSysExPreloaded: live.setupSysExPreloaded
            )
        )
        current = live
        await publisher.adoptSong(
            generation: song.generation, enrichment: enrichment(for: live)
        )
        let update = audio.core.currentTransportUpdate()
        try await seekToSegment(
            update.position.segment, tick: UInt32(max(0, update.position.tick)), song: live
        )
    }

    public func setBackend(
        _ selection: BackendSelection, force: Bool = false,
        persistSelection: Bool = true
    ) async throws {
        if persistSelection { savedSelection = selection }
        guard let song = current else { return }  // idle/loading: saved for next load
        // Bug 2 (v1.8): explicit per-song LoadOptions override wins; otherwise
        // always read the latest saved ROM directory + machine.
        let romDirectory = song.mt32ROMOverrideDirectory ?? savedMT32ROMDirectory
        let romMachine = song.mt32ROMOverrideMachineID ?? savedMT32MachineID
        let target = resolveBackend(
            selection, standards: song.perSegmentSource.flatMap { $0 },
            manualStandard: effectiveStandardOverride,
            mt32ROMDirectory: romDirectory, mt32MachineID: romMachine
        )
        if !force, song.backendIDs.count == 1, song.backendIDs.first == target {
            if target != .mt32 { return }  // same backend: no churn
            // setBackend may switch machines on a live MT-32 (A6.6); skip
            // only when the effective set is identical.
            if let currentSet = song.mt32ROMSet {
                if let wanted = try? Self.resolveMT32ROMSet(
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
        let resolved: ResolvedSoundFontStacks
        let wantedStack: [String]
        var resolutionDiagnostics: [Diagnostic] = []
        if target == .fluidsynth {
            let resolution = try Self.resolveSoundFontStacks(
                profile: soundFontProfile,
                usedStandards: Self.usedStandards(for: song, locked: effectiveStandardOverride),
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
        let built = try backendFactory.build(
            target,
            context: BackendBuildContext(
                stackPaths: wantedStack, dls: song.embeddedDLS, auUnit: song.auUnit,
                mt32ROMDirectory: romDirectory, mt32MachineID: romMachine,
                oplChips: savedOplChips, oplSmart: savedOplSmart,
                oplHonkyTrim: savedOplHonky, oplModTremoloTrim: savedOplModTrem)
        )
        let resolvedID = built.resolvedID
        if resolvedID != target {
            if persistSelection { savedSelection = .fixed(resolvedID) }
            fmFallbackNoticeStored = built.fmNotice ?? OPL3Backend.fallbackNotice
        } else if resolvedID == .opl3 {
            fmFallbackNoticeStored = nil
        }
        // Re-route for the new port capacity (E10a): fresh routing + tracker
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
        let catalogsByStandard = Self.catalogsByStandard(
            resolved: resolved, catalogs: built.catalogs,
            dls: built.catalogs[FluidSynthBackend.memoryDLSSource],
            dlsOnTop: song.embeddedDLS != nil
        )
        let locked = effectiveStandardOverride
        let rebuilt = try await Task<RebuiltEngines, Error>.detached {
            let bases: [[CompatEngine]] = song.perSegmentSource.map { segTable in
                var segRouting = newRouting
                segRouting.initialStandards = newRouting.initialStandards(for: segTable)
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
                Diagnostic(severity: .warning, code: .oplEngineFailed, message: notice))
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
            ? Self.soundFontReport(
                routing: newRouting, resolved: resolved,
                embeddedDLS: song.embeddedDLS != nil)
            : nil
        live.mt32ROMSet = built.mt32ROMSet
        live.routing = newRouting
        live.diagnostics += newRouting.diagnostics
        live.diagnostics += resolutionDiagnostics
        live.tracker = newTracker
        live.baseEngines = rebuilt.baseEngines
        live.keyframes = rebuilt.keyframes
        let loopData = SongPreparer.buildLoopData(
            prepared: song.prepared, keyframes: live.keyframes, baseEngines: live.baseEngines,
            backends: live.backends, isMT32: target == .mt32
        )
        live.loopApplies = loopData.applies
        live.loopNeedsPacing = loopData.needsPacing
        // §7.4 handoff + E10a/E12c submits + Chase, with rollback.
        let handoff = try await handoffBackend(
            from: song, to: &live, pacingIsMT32: target == .mt32,
            newRouting: newRouting, newTracker: newTracker
        )
        guard case .committed = handoff else { return }
        current = live
        await publisher.adoptSong(
            generation: song.generation, enrichment: enrichment(for: live)
        )
    }

    // MARK: - E26 SoundFont runtime API (v1.7)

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
        let used = Self.usedStandards(for: initial, locked: effectiveStandardOverride)
        let resolution = try Self.resolveSoundFontStacks(
            profile: profile, usedStandards: used,
            explicit: initial.explicitSoundFontPaths,
            embeddedDLS: initial.embeddedDLS != nil
        )
        if !Self.effectiveStacksChanged(
            oldStacks: initial.resolvedStacks,
            oldIdentities: initial.stackIdentities,
            new: resolution.stacks, usedStandards: used
        ) {
            soundFontProfile = profile
            return .unchanged
        }

        await soundFontSwapLock.acquire()
        defer { soundFontSwapLock.release() }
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
        let liveUsed = Self.usedStandards(for: song, locked: effectiveStandardOverride)
        let liveResolution = try Self.resolveSoundFontStacks(
            profile: profile, usedStandards: liveUsed,
            explicit: nil, embeddedDLS: song.embeddedDLS != nil
        )
        if !Self.effectiveStacksChanged(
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
        let candidate = try await Self.buildFontSwapCandidate(
            song: song, profile: profile, resolved: liveResolution.stacks,
            lockedStandard: effectiveStandardOverride,
            backendFactory: backendFactory,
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
            generation: live.generation, enrichment: enrichment(for: live)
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

    /// E29: lightweight song preflight for the library index. Parses,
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

    /// Internal (testable) candidate builder: fresh FluidSynth instance + per
    /// standard catalogs + rebuilt engines/keyframes/loop data.
    static func buildFontSwapCandidate(
        song: ActiveSong, profile: SoundFontProfile,
        resolved: ResolvedSoundFontStacks, lockedStandard: MIDIStandard?,
        backendFactory: any BackendFactory = LiveBackendFactory(),
        budgetLimit: Int?
    ) async throws -> FontSwapCandidate {
        var budget = MemoryBudget(limit: budgetLimit ?? (1 << 30))
        for path in resolved.union {
            if let identity = resolved.identities[path] {
                try budget.reserve(Int(identity.size), context: "SoundFont stack")
            }
        }
        if let dls = song.embeddedDLS {
            try budget.reserve(dls.count, context: "embedded DLS")
        }
        let built = try backendFactory.build(
            .fluidsynth,
            context: BackendBuildContext(
                stackPaths: resolved.union, dls: song.embeddedDLS, auUnit: song.auUnit)
        )
        let catalogsByStandard = Self.catalogsByStandard(
            resolved: resolved, catalogs: built.catalogs,
            dls: built.catalogs[FluidSynthBackend.memoryDLSSource],
            dlsOnTop: song.embeddedDLS != nil
        )
        var bases: [[CompatEngine]] = []
        for initials in song.perSegmentStandards {
            var segRouting = song.routing
            segRouting.initialStandards = initials
            bases.append(
                SongPreparer.buildEngines(
                    backends: [built.backend],
                    catalogsByStandard: catalogsByStandard,
                    routing: segRouting, lockedStandard: lockedStandard
                ))
        }
        var keyframes: [[KeyframeIndex]] = []
        var keyBudget = MemoryBudget()
        for (position, segment) in song.prepared.segments.enumerated() {
            var perEngine: [KeyframeIndex] = []
            for backendIndex in bases[position].indices {
                perEngine.append(
                    try KeyframeIndex.build(
                        events: segment.events, tempoMap: segment.tempoMap,
                        routing: song.routing, arena: song.arena,
                        baseEngine: bases[position][backendIndex],
                        loop: segment.loop, budget: &keyBudget
                    ))
            }
            keyframes.append(perEngine)
        }
        // §5: a font-swap candidate is still offline; pin its song presets.
        if let fluid = built.backend as? FluidSynthBackend,
            fluid.isDynamicSampleLoading
        {
            let required = SongPreparer.collectFluidPresetKeys(
                prepared: song.prepared, routing: song.routing,
                backends: [built.backend], baseEngines: bases,
                keyframes: keyframes, arena: song.arena)
            fluid.pinPresets(required)
        }
        let loopData = SongPreparer.buildLoopData(
            prepared: song.prepared, keyframes: keyframes, baseEngines: bases,
            backends: [built.backend], isMT32: false
        )
        let report = Self.soundFontReport(
            routing: song.routing, resolved: resolved,
            embeddedDLS: song.embeddedDLS != nil
        )
        return FontSwapCandidate(
            backend: built.backend, catalogs: built.catalogs,
            catalogsByStandard: catalogsByStandard, baseEngines: bases,
            keyframes: keyframes, loopApplies: loopData.applies,
            loopNeedsPacing: loopData.needsPacing, resolved: resolved,
            report: report
        )
    }

    public func setMasterGainDB(_ db: Float) throws {
        // dB → linear; E17 applies it as a 5 ms smoothed gain (no zipper).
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

    /// One-line reason the in-house OPL3 engine was replaced by libADLMIDI.
    public func fmFallbackNotice() -> String? { fmFallbackNoticeStored }

    /// Backend actually sounding, after a load or a switch.
    public func liveBackendID() -> BackendID? { current?.backendIDs.first }

    /// Stores the OPL3 knobs for the next build. Does not touch the render thread.
    public func setOplControls(
        smart: Float, honky: Bool, modTremolo: Bool
    ) {
        savedOplSmart = min(1, max(0, smart.isFinite ? smart : 0))
        savedOplHonky = honky
        savedOplModTrem = modTremolo
    }

    /// Live during playback. The engine slews a sounding note over about 30 ms.
    public func setOplSmartClarity(_ amount: Float) throws {
        let clamped = min(1, max(0, amount.isFinite ? amount : 0))
        savedOplSmart = clamped
        guard current?.backendIDs.contains(.opl3) == true, audio.isRunning else { return }
        try runCommand(
            .setBackendParameter(key: OPL3Backend.smartClarityParameterKey, value: clamped))
    }

    public func setOplHonkyTrim(_ enabled: Bool) throws {
        savedOplHonky = enabled
        guard current?.backendIDs.contains(.opl3) == true, audio.isRunning else { return }
        try runCommand(
            .setBackendParameter(key: OPL3Backend.honkyTrimParameterKey, value: enabled ? 1 : 0))
    }

    public func setOplModTremoloTrim(_ enabled: Bool) throws {
        savedOplModTrem = enabled
        guard current?.backendIDs.contains(.opl3) == true, audio.isRunning else { return }
        try runCommand(
            .setBackendParameter(
                key: OPL3Backend.modTremoloTrimParameterKey, value: enabled ? 1 : 0))
    }

    /// Latest committed sound-stage settings (as given; not re-validated).
    public var soundStageSettings: SoundStageSettings { latestSoundStage }

    /// P2-06b: EQ / space / width. Valid in idle / playing / paused and
    /// independent of `load()` (parameters only). Everything is validated
    /// here (finite, in range) before the fixed-size snapshot reaches RT.
    public func setSoundStage(_ settings: SoundStageSettings) async throws {
        soundStageGeneration &+= 1
        let rt = settings.resolved(
            sampleRate: audio.core.sampleRate, generation: soundStageGeneration)
        latestSoundStage = settings
        if !audio.isRunning {
            // No render callback yet (launch restore) or a headless engine:
            // posting would wait the full timeout for a completion nobody
            // renders. `ensureAudio` applies it on start; offline export reads
            // `latestSoundStage` directly.
            pendingSoundStage = rt
            return
        }
        pendingSoundStage = nil
        try runCommand(.setSoundStage(rt))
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

    /// Atomically saves the managed directory + machine. E27: pure settings —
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
                return .active(Self.mt32SetInfo(set))
            }
            return .notInUse
        }
        let hasMT32Port = song.perSegmentSource.contains { $0.contains(.mt32) }
        guard hasMT32Port else { return .notInUse }
        return .fallbackMapping(
            requestedMachineID: song.mt32ROMOverrideMachineID ?? savedMT32MachineID
        )
    }

    /// E27: the only explicit hot-swap entry for a live MT-32 backend.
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
        if let resolved = try? Self.resolveMT32ROMSet(
            directory: savedMT32ROMDirectory, machineID: savedMT32MachineID)
        {
            wantedSet = resolved
        } else if backendFactory.hasInjectedMT32Emulator {
            wantedSet = Self.syntheticMT32Set(
                directory: savedMT32ROMDirectory, machineID: savedMT32MachineID)
        } else {
            throw EngineError.romUnavailable
        }
        if let currentSet = initial.mt32ROMSet,
            currentSet.machineID == wantedSet.machineID,
            currentSet.controlSHA1 == wantedSet.controlSHA1,
            currentSet.pcmSHA1 == wantedSet.pcmSHA1
        {
            return .unchanged(Self.mt32SetInfo(wantedSet))
        }

        await mt32SwapLock.acquire()
        defer { mt32SwapLock.release() }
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
            return .unchanged(Self.mt32SetInfo(wantedSet))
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
            backends: [built.backend], isMT32: true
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
            generation: live.generation, enrichment: enrichment(for: live)
        )
        return .applied(Self.mt32SetInfo(wantedSet))
    }

    /// Background inspection: files and/or single-level folders. Never
    /// mutates engine state and never writes the managed library.
    public nonisolated static func inspectMT32ROMs(at urls: [URL]) async
        -> MT32ROMInspection
    {
        await Task.detached(priority: .userInitiated) {
            MT32ROMInspector.inspect(urls: urls)
        }.value
    }

    static func syntheticMT32Set(directory: URL?, machineID: String?) -> MT32ROMSet {
        MT32ROMSet(
            machineID: machineID ?? "test",
            family: MidiBackends.MT32ROMFamily.unknown,
            directory: directory ?? URL(fileURLWithPath: "/"),
            controlDescription: "Test Control",
            pcmDescription: "Test PCM",
            controlSHA1: String(repeating: "0", count: 40),
            pcmSHA1: String(repeating: "0", count: 40)
        )
    }

    static func mt32SetInfo(_ set: MT32ROMSet) -> MT32ROMSetInfo {
        MT32ROMSetInfo(
            machineID: set.machineID,
            family: mt32Family(set.family),
            controlDescription: set.controlDescription,
            pcmDescription: set.pcmDescription,
            controlSHA1: set.controlSHA1,
            pcmSHA1: set.pcmSHA1
        )
    }

    static func mt32Family(_ family: MidiBackends.MT32ROMFamily) -> MT32ROMFamily {
        switch family {
        case .cm32l: return .cm32l
        case .mt32New: return .mt32New
        case .mt32Old: return .mt32Old
        case .unknown: return .unknown
        }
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

    /// Renders without AVAudioEngine (E19 tests drive this; production uses
    /// the render callback — same `EngineRenderCore.render` either way).
    /// Nonisolated on purpose (see `unsafeCore`).
    nonisolated func pumpRender(frames: Int = 512) {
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
        }
    }
    func setPrepareGate(_ gate: (@Sendable () async -> Void)?) {
        prepareGate = gate
    }

    /// E26/E27 test seams: gates hold a hot-swap candidate before handoff.
    func setSoundFontSwapGate(
        _ gate: (@Sendable () async -> Void)?
    ) {
        soundFontSwapGate = gate
    }

    func setMT32SwapGate(_ gate: (@Sendable () async -> Void)?) {
        mt32SwapGate = gate
    }

    /// Caps the E26 candidate's SoundFont memory accounting (limitExceeded
    /// rollback test; production leaves nil = 1 GiB).
    func setSoundFontSwapBudgetLimit(_ limit: Int?) {
        soundFontSwapBudgetLimit = limit
    }

    /// Forces the E27 handoff to fail after the candidate was acquired, so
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

    /// Simulates device loss (failed-state tests; production gets this from
    /// AVAudioEngine notifications).
    func simulateDeviceLoss() {
        noteDeviceEvent(.noDevice)
    }

    func staleCompletionsDiscardedCount() -> Int { staleCompletionsDiscarded }

    /// Simulates a successful device-change rebuild (E17 notification).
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

    /// Simulates system sleep (E17 would already have paused RT).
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
            // Render callbacks stop: E17 already paused RT; mirror to paused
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
            // E17 paused/rebuilt/resumed gaplessly; E19 holds state. A rebuild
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
        // E14 1:1 protocol: consume the resume's own completion (applies next
        // render; stale resumes complete too) so its return slot releases.
        _ = awaitCompletion(sequence: sequence, timeout: 5)
    }

    private func enrichment(for song: ActiveSong) -> [TelemetryEnrichment] {
        // Fan-in: destination (port, channel) -> contributing source channels.
        // Sized by each backend's supported ports (telemetry buckets exist for
        // all of them; unused ones simply yield empty lists).
        let sourcePortCount = song.metadata.standards.count
        return song.backendIDs.enumerated().map { backendIndex, backendID in
            let backend = song.backends[backendIndex]
            let ports = (0..<backend.supportedPortCount).map { UInt8($0) }
            var sources = [[[UInt8]]](
                repeating: [[UInt8]](repeating: [], count: 16),
                count: backend.supportedPortCount
            )
            for sourcePort in 0..<sourcePortCount {
                for channel in 0..<16 {
                    guard
                        let dest = song.routing[UInt8(sourcePort), UInt8(channel)],
                        dest.backend == UInt8(backendIndex),
                        Int(dest.port) < sources.count
                    else { continue }
                    sources[Int(dest.port)][Int(dest.channel & 0x0F)].append(
                        contentsOf: [UInt8(sourcePort), UInt8(channel)]
                    )
                }
            }
            return TelemetryEnrichment(
                backendID: backendID, ports: ports,
                catalog: Self.mergedCatalog(
                    song.catalogs, dlsOnTop: song.embeddedDLS != nil),
                sources: sources
            )
        }
    }

    /// Merges per-source catalogs top-down (first writer wins per slot —
    /// matches the SF2 stack order E16 loads). Embedded DLS source 1000 is
    /// appended first when requested so it stays above the file stack.
    private static func mergedCatalog(
        _ catalogs: [PresetSourceID: PresetCatalog], dlsOnTop: Bool = false
    ) -> PresetCatalog {
        var merged = PresetCatalog(entries: [])
        let memorySource = FluidSynthBackend.memoryDLSSource
        if dlsOnTop, let dls = catalogs[memorySource] {
            for entry in dls.entries { merged.append(entry) }
        }
        for source in catalogs.keys.sorted(by: { $0.rawValue < $1.rawValue })
        where !(dlsOnTop && source == memorySource) {
            for entry in catalogs[source]?.entries ?? [] {
                merged.append(entry)
            }
        }
        return merged
    }
}

// MARK: - Load pipeline (pure control-side build; E19's Task runs it)

extension MIDIPlayerEngine {
    /// Resolves a selection to one backend (Phase 1: single-backend songs).
    /// Automatic picks MT-32 only when every selected port reads MT-32 AND a
    /// ROM set resolves for the effective directory + machine (E23/E27);
    /// otherwise FluidSynth + §5.6 fallback.
    fileprivate func resolveBackend(
        _ selection: BackendSelection, standards: [MIDIStandard],
        manualStandard: MIDIStandard? = nil,
        mt32ROMDirectory: URL? = nil, mt32MachineID: String? = nil
    ) -> BackendID {
        let hasFakeMT32 = backendFactory.hasInjectedMT32Emulator
        switch selection {
        case .automatic:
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
                || Self.mt32ROMsAvailable(
                    directory: mt32ROMDirectory, machineID: mt32MachineID)
            return wantsMT32 && available ? .mt32 : .fluidsynth
        case .fixed(let id):
            return id
        }
    }

    /// Whether a loadable set resolves for this directory + manual machine.
    /// Bug 3 (v1.8): a missing manually selected machine is unavailable even
    /// when the directory contains some other complete set.
    static func mt32ROMsAvailable(directory: URL?, machineID: String?) -> Bool {
        (try? resolveMT32ROMSet(directory: directory, machineID: machineID)) != nil
    }

    /// Resolves one loadable ROM set: explicit/manual choice, else priority
    /// best (CM-32L > MT-32 New > MT-32 Old). Directory: explicit > saved >
    /// MIDI_PLAYER_MT32_ROM (the saved leg is folded in by callers).
    static func resolveMT32ROMSet(
        directory: URL?, machineID: String?
    ) throws -> MT32ROMSet {
        guard let directory = directory ?? mt32ROMDirectoryFromEnvironment() else {
            throw EngineError.romUnavailable
        }
        return try resolveMT32ROMSet(
            scan: MT32ROMManager.scan(directory: directory), machineID: machineID
        )
    }

    /// Pure scan resolution (unit-testable without any Roland ROM files).
    static func resolveMT32ROMSet(
        scan: MT32ROMScan, machineID: String?
    ) throws -> MT32ROMSet {
        if let machineID {
            if let set = scan.complete.first(where: { $0.machineID == machineID }) {
                return set
            }
            throw EngineError.romUnavailable
        }
        if let best = scan.complete.first {
            return best
        }
        throw EngineError.romUnavailable
    }

    fileprivate static func mt32ROMDirectoryFromEnvironment() -> URL? {
        guard let path = ProcessInfo.processInfo.environment["MIDI_PLAYER_MT32_ROM"],
            !path.isEmpty
        else { return nil }
        return URL(fileURLWithPath: path)
    }

    // MARK: - E26 SoundFont stack resolution (shared by load/swap/setBackend)

    static func resolveSoundFontStacks(
        profile: SoundFontProfile, usedStandards: Set<MIDIStandard>,
        explicit: [String]?, embeddedDLS: Bool
    ) throws -> (stacks: ResolvedSoundFontStacks, diagnostics: [Diagnostic]) {
        var byStandard: [MIDIStandard: [String]] = [:]
        var missingByStandard: [MIDIStandard: [String]] = [:]
        var union: [String] = []
        var seen = Set<String>()
        var reportedMissing = Set<String>()
        var diagnostics: [Diagnostic] = []
        let standards = MIDIStandard.allCases.filter { usedStandards.contains($0) }
        let effectiveStandards = standards.isEmpty ? [MIDIStandard.gm1] : standards
        for standard in effectiveStandards {
            let requested = explicit ?? profile.stack(for: standard)
            var valid: [String] = []
            var missing: [String] = []
            for path in requested {
                if FileManager.default.fileExists(atPath: path) {
                    if !valid.contains(path) { valid.append(path) }
                } else {
                    missing.append(path)
                    if reportedMissing.insert(path).inserted {
                        diagnostics.append(
                            Diagnostic(
                                severity: .warning, code: .soundFontMissing,
                                message: "SoundFont missing, skipped: \(path)"
                            ))
                    }
                }
            }
            if valid.isEmpty, explicit == nil, profile.perStandard[standard] != nil {
                // Broken per-standard override: fall back to the valid
                // default stack (the missing diagnostics above say what).
                for path in profile.defaultStack {
                    if FileManager.default.fileExists(atPath: path) {
                        if !valid.contains(path) { valid.append(path) }
                    } else {
                        missing.append(path)
                        if reportedMissing.insert(path).inserted {
                            diagnostics.append(
                                Diagnostic(
                                    severity: .warning, code: .soundFontMissing,
                                    message: "SoundFont missing, skipped: \(path)"
                                ))
                        }
                    }
                }
            }
            byStandard[standard] = valid
            missingByStandard[standard] = missing
            for path in valid where seen.insert(path).inserted {
                union.append(path)
            }
        }
        if union.isEmpty, !embeddedDLS {
            throw EngineError.noSoundFont
        }
        var identities: [String: SoundFontFileIdentity] = [:]
        for path in union {
            if let identity = fileIdentity(path) { identities[path] = identity }
        }
        return (
            ResolvedSoundFontStacks(
                byStandard: byStandard, missingByStandard: missingByStandard,
                union: union, identities: identities
            ), diagnostics
        )
    }

    static func fileIdentity(_ path: String) -> SoundFontFileIdentity? {
        guard
            let attributes = try? FileManager.default.attributesOfItem(atPath: path)
        else { return nil }
        let size = (attributes[.size] as? NSNumber)?.int64Value ?? 0
        let modified =
            (attributes[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        return SoundFontFileIdentity(size: size, modified: modified)
    }

    /// One ordered catalog per standard: embedded DLS first (top), then the
    /// standard's own stack order. The union was loaded once; source IDs are
    /// the union positions (1...N), DLS stays 1000.
    static func catalogsByStandard(
        resolved: ResolvedSoundFontStacks,
        catalogs: [PresetSourceID: PresetCatalog],
        dls: PresetCatalog?, dlsOnTop: Bool
    ) -> [MIDIStandard: PresetCatalog] {
        guard !resolved.byStandard.isEmpty else { return [:] }
        var sourceByPath: [String: PresetSourceID] = [:]
        for (index, path) in resolved.union.enumerated() {
            sourceByPath[path] = PresetSourceID(rawValue: index + 1)
        }
        var out: [MIDIStandard: PresetCatalog] = [:]
        for standard in MIDIStandard.allCases {
            guard let stack = resolved.byStandard[standard] else { continue }
            var catalog = PresetCatalog()
            if dlsOnTop, let dls {
                for entry in dls.entries { catalog.append(entry) }
            }
            for path in stack {
                guard let source = sourceByPath[path],
                    let layer = catalogs[source]
                else { continue }
                for entry in layer.entries { catalog.append(entry) }
            }
            out[standard] = catalog
        }
        return out
    }

    static func soundFontReport(
        routing: PortRouting, resolved: ResolvedSoundFontStacks,
        embeddedDLS: Bool
    ) -> ActiveSoundFontReport {
        let perPort = routing.initialStandards.map { entry in
            PortSoundFontInfo(
                destinationPort: entry.port, effectiveStandard: entry.standard,
                loadedPaths: resolved.byStandard[entry.standard] ?? [],
                missingPaths: resolved.missingByStandard[entry.standard] ?? []
            )
        }
        return ActiveSoundFontReport(
            perPort: perPort, embeddedDLSOnTop: embeddedDLS
        )
    }

    /// True when the effective stacks or any file identity actually changed
    /// (same path with an overwritten file counts as changed).
    static func effectiveStacksChanged(
        oldStacks: [MIDIStandard: [String]],
        oldIdentities: [String: SoundFontFileIdentity],
        new: ResolvedSoundFontStacks, usedStandards: Set<MIDIStandard>
    ) -> Bool {
        let standards = usedStandards.isEmpty ? Set(MIDIStandard.allCases) : usedStandards
        for standard in standards {
            if (oldStacks[standard] ?? []) != (new.byStandard[standard] ?? []) {
                return true
            }
        }
        for path in new.union {
            guard let current = fileIdentity(path) else { return true }
            guard let old = oldIdentities[path] else { return true }
            if old != current { return true }
        }
        return false
    }

    /// Standards this ActiveSong can sound, for swap comparisons.
    /// `locked`: the effective standard override. A locked standard needs its
    /// own SoundFont stack/catalog even when the song never announces it
    /// (otherwise its channels resolve to nothing and stay silent).
    static func usedStandards(
        for song: ActiveSong, locked: MIDIStandard? = nil
    ) -> Set<MIDIStandard> {
        var used = Set(song.perSegmentSource.flatMap { $0 })
        if let locked { used.insert(locked) }
        for segment in song.prepared.segments {
            for event in segment.events where event.event.kind == .sysEx {
                guard let slice = event.event.payloadSlice,
                    let marker = ResetMarker.classify(song.arena[slice])
                else { continue }
                used.insert(marker.standard)
            }
        }
        if used.isEmpty { used.insert(.gm1) }
        return used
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
        oplChips: Int = 4, oplSmart: Float = 0,
        oplHonkyTrim: Bool = true, oplModTremoloTrim: Bool = true,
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
            oplChips: oplChips, oplSmart: oplSmart,
            oplHonkyTrim: oplHonkyTrim, oplModTremoloTrim: oplModTremoloTrim,
            budgetLimit: budgetLimit)
    }

    /// Tick-0 setup DT1 predicate (K2TEST10_10): an MT-32 DT1
    /// (`F0 41 <dev> 16 12 ... F7`) whose top address byte is not `0x20`.
    /// `0x20xxxx` LCD display writes are tiny and flow live; everything else
    /// at/below the first note rides the silent drive. Load-side only.
    static func isPreloadedSetupDT1(_ bytes: ArraySlice<UInt8>) -> Bool {
        guard ResetMarker.isMT32Data(bytes), bytes.count >= 8 else { return false }
        return bytes[bytes.startIndex + 5] != 0x20
    }

    /// Song-start MT-32 setup target: every DT1 at or before the start
    /// segment's first note-on (tick-ascending, devices preserved), per
    /// backend. Setup co-timed with the first note (the usual tick-0 case)
    /// belongs to the upload; strictly-later DT1s flow live mid-song.
    /// Uploading setup before play() keeps timbres ahead of notes in both
    /// realtime and offline paths (identical pacing frames by construction).
    static func mt32SetupWrites(
        keyframes: [KeyframeIndex], segments: [PreparedSegment],
        segmentIndex: Int = 0, backendCount: Int
    ) -> [[MT32TargetWrite]] {
        let empty = [[MT32TargetWrite]](
            repeating: [], count: max(1, backendCount)
        )
        guard backendCount > 0, segmentIndex < segments.count else {
            return empty
        }
        var firstNote = UInt32.max
        for event in segments[segmentIndex].events {
            if event.event.kind == .noteOn {
                firstNote = event.event.tick
                break
            }
        }
        return (0..<backendCount).map { backendIndex in
            guard backendIndex < keyframes.count else { return [] }
            return keyframes[backendIndex].pacingLog.filter { $0.tick <= firstNote }.map {
                MT32TargetWrite(device: $0.device, address: $0.address, data: $0.data)
            }
        }
    }
    /// Splits an MT-32 chase application: shorts pack for the pacer (the
    /// backend releases them strictly after its diff); everything else
    /// (drum flags + defensive others) stays immediate. Ports collapse:
    /// MT32Backend is single-port and E19 only ever emits port 0 for it.
    /// Channels (as `channel << 8 | controller`) for which the song itself
    /// sent CC7 or CC10 before `tick`. On MT-32 those two controllers write
    /// the part's patch-temp output level / panpot, so the chase must not
    /// invent them: the seek chaser describes untouched channels with the
    /// GM defaults (100 / 64), and replaying those would overwrite the
    /// levels and pans the song's own setup SysEx established — a cold
    /// start never sends them.
    static func explicitMT32LevelControllers(
        events: [MergedEvent], beforeTick tick: UInt32
    ) -> Set<UInt16> {
        var found = Set<UInt16>()
        for merged in events {
            let event = merged.event
            if event.tick >= tick { break }
            guard event.kind == .controlChange,
                event.data1 == 7 || event.data1 == 10
            else { continue }
            found.insert(UInt16(event.channel) << 8 | UInt16(event.data1))
        }
        return found
    }

    /// Controllers the MT-32 ignores (the old chase pruned them too): their
    /// loop-end value may differ without affecting the device.
    private static let mt32IgnoredControllers: Set<Int> = {
        var set: Set<Int> = [66, 67, 69, 91, 93, 94]
        for cc in 71...78 { set.insert(cc) }
        return set
    }()

    /// Mirrors `isPreloadedSetupDT1` for a logged DT1 (device + padded address).
    private static func isPreloadedSetupLogEntry(device: UInt8, address: UInt32) -> Bool {
        let high = UInt8(truncatingIfNeeded: address >> 16)
        switch high {
        case 0x20: return false  // display: handled (cosmetic) by the caller
        case 0x03, 0x04, 0x05, 0x08, 0x10, 0x7F: return true
        case 0x00, 0x01, 0x02: return device < 0x10
        default: return false
        }
    }

    /// Load-time proof that an MT-32 loop folds without any memory work.
    /// Returns nil (= keep the full reset + diff + chase + freeze path,
    /// untouched) unless EVERYTHING holds:
    /// - one port, and loop-start/loop-end states both known;
    /// - no SysEx in the loop body except LCD text and the tick-0 setup that
    ///   rides the preload (those bytes persist on the device across folds);
    /// - every program/selection, bank, RPN/bend-range, port-level state and
    ///   all non-listed controllers identical at loop ENTRY (state after the
    ///   start tick's own events, which replay every pass) and loop end —
    ///   a different program would reload timbre-temp, so it stays on the
    ///   full path;
    /// - sustain/sostenuto up at both ends (pedals are parked by the fold);
    /// - CC7/CC10 that differ were set explicitly by the loop entry (the
    ///   untouched GM default is deliberately never invented on MT-32).
    /// What may differ — CC1/7/10/11 and pitch bend — is returned as the
    /// loop-entry values to send as ordinary shorts.
    static func mt32CleanFoldPlan(
        entry start: ChaseTargetState?, end: ChaseTargetState?, segment: PreparedSegment,
        segmentPosition: Int, pacingLog: [KeyframeIndex.PacingLogEntry]
    ) -> (needsPreload: Bool, events: [CompatEvent])? {
        guard let start, let end, start.ports.count == 1, end.ports.count == 1 else {
            return nil
        }
        let loop = segment.loop
        guard loop.enabled else { return nil }
        // 1. SysEx in the loop body.
        var firstNoteTick = UInt32.max
        for merged in segment.events where merged.event.kind == .noteOn {
            firstNoteTick = merged.event.tick
            break
        }
        var bodySysEx = 0
        for merged in segment.events {
            let tick = merged.event.tick
            if tick >= loop.endTick { break }
            if tick >= loop.startTick, merged.event.kind == .sysEx { bodySysEx += 1 }
        }
        var accounted = 0
        var needsPreload = false
        for entry in pacingLog where entry.tick >= loop.startTick && entry.tick < loop.endTick {
            accounted += 1
            if MT32ShadowMemory.isDisplayAddress(entry.address) { continue }
            guard segmentPosition == 0, entry.tick <= firstNoteTick,
                isPreloadedSetupLogEntry(device: entry.device, address: entry.address)
            else { return nil }
            needsPreload = true
        }
        guard accounted == bodySysEx else { return nil }  // unlogged SysEx in body
        // 2. Port-level state (assignment, master volume, effects, ...).
        var startPort = start.ports[0]
        var endPort = end.ports[0]
        startPort.channels = []
        endPort.channels = []
        endPort.diagnosedCaps = startPort.diagnosedCaps
        guard startPort == endPort else { return nil }
        // 3. Per channel.
        let explicitLevels = explicitMT32LevelControllers(
            events: segment.events, beforeTick: loop.startTick + 1
        )
        var events: [CompatEvent] = []
        for channel in 0..<16 {
            let a = start.ports[0].channels[channel]
            var b = end.ports[0].channels[channel]
            for pedal in [64, 66, 69] {
                guard a.controllers[pedal] < 64, b.controllers[pedal] < 64 else { return nil }
                b.controllers[pedal] = a.controllers[pedal]
            }
            for cc in mt32IgnoredControllers { b.controllers[cc] = a.controllers[cc] }
            var changed: [(controller: UInt8, value: UInt8)] = []
            for cc in [1, 7, 10, 11] where a.controllers[cc] != b.controllers[cc] {
                if cc == 7 || cc == 10 {
                    let key = UInt16(channel) << 8 | UInt16(cc)
                    guard explicitLevels.contains(key) else { return nil }
                }
                changed.append((UInt8(cc), a.controllers[cc]))
                b.controllers[cc] = a.controllers[cc]
            }
            let bendChanged = a.pitchBend != b.pitchBend
            b.pitchBend = a.pitchBend
            b.lastFallback = a.lastFallback
            guard a == b else { return nil }
            for item in changed {
                events.append(
                    CompatEvent(
                        port: 0, channel: UInt8(channel),
                        event: .controlChange(controller: item.controller, value: item.value)
                    ))
            }
            if bendChanged {
                events.append(
                    CompatEvent(
                        port: 0, channel: UInt8(channel), event: .pitchBend(value: a.pitchBend)
                    ))
            }
        }
        return (needsPreload, events)
    }

    static func splitMT32Chase(
        _ events: [CompatEvent], explicitLevels: Set<UInt16>
    ) -> (immediate: [CompatEvent], chase: [MT32ChaseShort]) {
        var immediate: [CompatEvent] = []
        var chase: [MT32ChaseShort] = []
        for event in events {
            switch event.event {
            case .controlChange(let controller, let value):
                if controller == 7 || controller == 10 {
                    let key = UInt16(event.channel) << 8 | UInt16(controller)
                    let isDefault = controller == 7 ? value == 100 : value == 64
                    // Untouched default: leave the setup-written level/pan.
                    if isDefault, !explicitLevels.contains(key) { continue }
                }
                chase.append(
                    MT32ChaseShort(status: 0xB0 | event.channel, data1: controller, data2: value)
                )
            case .programChange(let program):
                chase.append(
                    MT32ChaseShort(status: 0xC0 | event.channel, data1: program, data2: 0)
                )
            case .pitchBend(let value):
                chase.append(
                    MT32ChaseShort(
                        status: 0xE0 | event.channel, data1: UInt8(value & 0x7F),
                        data2: UInt8((value >> 7) & 0x7F)
                    ))
            case .channelPressure(let pressure):
                chase.append(
                    MT32ChaseShort(status: 0xD0 | event.channel, data1: pressure, data2: 0)
                )
            case .polyPressure(let note, let pressure):
                chase.append(
                    MT32ChaseShort(status: 0xA0 | event.channel, data1: note, data2: pressure)
                )
            default:
                immediate.append(event)
            }
        }
        return (immediate, chase)
    }

    /// Trim (spec: equivalent to seeking to first-note-minus-100 ms).
    fileprivate func trimLeadingSilence() async throws {
        guard let song = current, let first = song.prepared.segments.first else {
            return
        }
        var firstTick: UInt32?
        for merged in first.events {
            let event = merged.event
            guard event.kind == .noteOn, event.data2 > 0 else { continue }
            firstTick = firstTick.map { min($0, event.tick) } ?? event.tick
        }
        guard let tick = firstTick else { return }
        let seconds = first.startSeconds + first.tempoMap.tickToSongSeconds(tick)
        let target = max(0, seconds - 0.1)
        // Already at the start (first note within 100 ms of 0): a seek to 0
        // is a no-op for the cursor but still re-gates the device through a
        // full MT-32 diff, so skip it (the load already left us at 0).
        guard target > 0 else { return }
        try await seek(to: target)
    }
}
