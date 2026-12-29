// SPDX-License-Identifier: GPL-3.0-or-later
// real-time render core — commands, SequencerEngine driver, backend mix,
// master gain, PCM tap, telemetry (§7.3, §7.4, design p.8).
//
// Architecture: AudioEngine OWNS the RT side (this core runs on the render callback:
// SequencerEngine + backends + mix + gain + tap + telemetry snapshots). MIDIPlayerEngine is
// the control-side facade: it prepares everything (songs, engines, trackers,
// backends) and drives this core exclusively through `AudioCommand`s; results
// return via completions (§7.4: control waits, RT never waits, never locks).
//
// MIDIPlayerEngine contracts (documented once, honored forever):
// - Payload retention: MIDIPlayerEngine retains committed payloads (songs/engines/backends)
//   until their completion arrives — nothing deallocates on RT.
// - Backend indices: MIDIPlayerEngine aligns every backend list it sends (SequencerEngine engines,
//   AudioEngine slots, routing); AudioEngine preconditions on mismatch (fail fast, no crash).
// - One release at a time per core (second overlapping release fails code 2).
// - Segments ≤ 64 (SequencerEngine fixed cursors); backends ≤ 4 (fixed slots).
// - Initial state: MIDIPlayerEngine's first load calls `loadSongStopped` (control side),
//   then commands; every later song arrives via `.commitSong` at a boundary.
import Foundation
import MidiCompat
import MidiEngineCore
import MidiSequencer
import Synchronization

// MARK: - Commands & completions (MIDIPlayerEngine speaks this vocabulary)

/// One channel mute/solo address (MIDIPlayerEngine resolves dest; SequencerEngine executes).
public struct ChannelMute: Sendable, Equatable {
    public var sourcePort: UInt8
    public var sourceChannel: UInt8
    public var destBackend: Int
    public var destPort: UInt8
    public var destChannel: UInt8
    /// Mute state (or solo state when used with `.solo`).
    public var enabled: Bool

    public init(
        sourcePort: UInt8, sourceChannel: UInt8, destBackend: Int, destPort: UInt8,
        destChannel: UInt8, enabled: Bool
    ) {
        self.sourcePort = sourcePort
        self.sourceChannel = sourceChannel
        self.destBackend = destBackend
        self.destPort = destPort
        self.destChannel = destChannel
        self.enabled = enabled
    }
}

/// Block-boundary song commit payload (MIDIPlayerEngine prepares control-side; AudioEngine adopts
/// allocation-free via SequencerEngine's adoptSongRT).
public struct CommitSongPayload: Sendable {
    public var song: SequencerSong
    public var midiBackends: [any MIDISinkBackend]
    public var engines: [CompatEngine]
    public var tracker: ActiveNoteTracker
    public var router: PortRouting

    public init(
        song: SequencerSong, midiBackends: [any MIDISinkBackend], engines: [CompatEngine],
        tracker: ActiveNoteTracker, router: PortRouting
    ) {
        self.song = song
        self.midiBackends = midiBackends
        self.engines = engines
        self.tracker = tracker
        self.router = router
    }
}

/// RT commands (every one carries sequence + generation via the envelope).
public enum AudioCommand: Sendable {
    case play
    case pause
    /// Seek (engines adopted wholesale). `expectPacing` (MIDIPlayerEngine knows statically
    /// from the chase target): when true AudioEngine mutes + freezes the cursor until
    /// `resumeFromPacing`, and defers the completion (§6.3 + §7.4 await).
    case seek(package: SeekPackage, expectPacing: Bool)
    /// Pacing gate release (MIDIPlayerEngine sends when command channel drained): unfreezes seeks and
    /// performs deferred foldbacks. Stale-safe (SequencerEngine guards).
    case resumeFromPacing
    /// Fold-only pacing release tagged with the freeze's monotonic ID: never
    /// unfreezes a newer fold or a concurrent pacing seek.
    case resumeFoldPacing(freezeID: UInt64)
    /// Unload: releases notes, stops advancing, clears the tap to the
    /// p.8 baseline flatline (pause freezes; unload goes flat — distinct).
    case unload
    case transpose(Int8)
    case mute(ChannelMute)
    case solo(ChannelMute)
    case tempoScale(Double)
    case loopMode(LoopMode)
    /// Linear gain (MIDIPlayerEngine converts dB); 5 ms smoothed.
    case setMasterGain(Float)
    /// Generic live backend parameter. Fixed-size, no allocation; the
    /// meaning of `key` belongs to the conforming backend (see
    /// `BackendParameterConfigurable`).
    case setBackendParameter(key: UInt8, value: Float)
    case setRouting(PortRouting, perSegmentStandards: [[DestPortStandard]]? = nil)
    /// Route/table change (MIDIPlayerEngine re-routed): SequencerEngine drains, then adopts the
    /// rescanned tracker (command channel 1:1 completion when applied).
    case adoptTracker(ActiveNoteTracker)
    /// Loop-data change (facade rebuilt loop-start applies): adopted for
    /// subsequent folds (1:1 completion when applied). Also carries the
    /// setup-preloaded flag (post-handoff the device holds setup).
    case adoptLoopData(
        applies: [[LoopApply]], needsPacing: [Bool], setupSysExPreloaded: Bool
    )
    /// §7.4 handoff step 1: AudioEngine fades 5 ms, stops calling the backend, then
    /// completes (MIDIPlayerEngine holds exclusivity only after the completion).
    case releaseBackend(Int)
    /// §7.4 handoff step 3: MIDIPlayerEngine returns the backend; AudioEngine resumes immediately.
    case acquireBackend(Int, backend: any MIDISinkBackend)
    case commitSong(CommitSongPayload)
    /// Validated, fixed-size SharedMixer snapshot.
    case setMixer(MixerSnapshot)
    /// Retirement barrier: completes when reached (FIFO ⟹ every prior command
    /// executed — MIDIPlayerEngine recycles the generation's payloads on receipt).
    case retireGeneration(UInt64)
}

/// RT completions (sequence + generation echo the command).
public enum AudioCompletion: Sendable, Equatable {
    case done
    case backendReleased(Int)
    case backendAcquired(Int)
    case songCommitted
    case generationRetired(UInt64)
    /// RT-side refusal (never crashes): 1 = unknown backend index,
    /// 2 = release already pending, 3 = paced seek superseded.
    case failed(UInt8)
}

// MARK: - Telemetry payloads (MIDIPlayerEngine's publisher reads these)

/// Per-channel peak (AudioEngine fills post-render; backends without peak reporting
/// leave zeros — MT32Backend may add a PeakReporting protocol).
public struct PeakEntry: Sendable, Equatable {
    public var peakL: Float
    public var peakR: Float

    public init(peakL: Float = 0, peakR: Float = 0) {
        self.peakL = peakL
        self.peakR = peakR
    }
}

public struct LyricEvent: Sendable, Equatable {
    public var songSeconds: Double
    public var text: String

    public init(songSeconds: Double, text: String) {
        self.songSeconds = songSeconds
        self.text = text
    }
}

public struct DiagnosticEvent: Sendable, Equatable {
    public var code: DiagnosticCode
    public var tick: Int64?

    public init(code: DiagnosticCode, tick: Int64? = nil) {
        self.code = code
        self.tick = tick
    }
}

/// Silent backend placeholder (AudioEngine's release/acquire null-swaps). One shared
/// immortal instance (AudioEngine holds it forever — adopting it can never dealloc).
public final class NullBackend: MIDISinkBackend, @unchecked Sendable {
    public static let shared = NullBackend()

    public let id = "null"
    public let displayName = "Null"
    public let supportedPortCount = 4
    public let capabilities: BackendCapabilities = []

    private init() {}

    public func reset(port: UInt8, standard: MIDIStandard) {}
    public func send(_ events: UnsafeBufferPointer<TimedBackendEvent>) {}
    public func setMasterVolume(port: UInt8, _ linearGain: Float) {}
    public func setMasterTuning(port: UInt8, coarseSemitones: Int8, fineCents: Float) {}
    public func setEffectParameters(port: UInt8, _ params: EffectParameters) {}
    public func setOctaveTuning(port: UInt8, channel: UInt8, _ tuning: OctaveTuning) {}
    public func allNotesOff(port: UInt8?) {}
    public func allSoundOff(port: UInt8?) {}
}

/// Refusal of the bounded 'withExclusiveRender(timeout:_:)' variant. The
/// legacy non-throwing 'withExclusiveRender(_:)' cannot surface this, so
/// it blocks instead (see its documentation); new callers that can handle
/// refusal should prefer the bounded variant.
public enum ExclusiveRenderError: Error, Equatable, Sendable {
    /// Non-blocking attempt ('timeout' <= 0) found the gate taken.
    case busy
    /// Bounded wait expired with the gate still taken. The body was NOT run.
    case timedOut
}

// MARK: - Render core (RT-owned; MIDIPlayerEngine drives via commands only)

public final class EngineRenderCore: @unchecked Sendable {
    public static let maxBackends = 4
    public static let maxBlockFrames = 4096
    private static let bucketChannels = 4 * 16 * 16

    // SequencerEngine sinks need one shared flag (self-free closures); Atomic itself is
    // move-only, so it rides in a box (references copy, the Atomic doesn't).
    private final class TelemetryDirtyBox: @unchecked Sendable {
        let flag = Atomic(false)
    }

    private let sequencer: SequencerEngine
    private let clock: AudioRenderClock
    private let listening: ListeningMixer?
    private var pendingEnd: TransportUpdate?
    /// Valid prefix of the last render. Only read by the owner of an offline core.
    public private(set) var renderedFrames = 0
    public var mixerFailed: Bool { listening?.failed ?? false }
    private var fxBoundarySeen: UInt64 = 0
    private let tap: RealtimePCMTap

    private let telemetry: AtomicSnapshot<ChannelTelemetry>
    private let peaks: AtomicSnapshot<PeakEntry>
    private let transport: AtomicSnapshot<TransportUpdate>
    private let lyrics: NotificationRing<LyricEvent>
    private let diagnostics: NotificationRing<DiagnosticEvent>
    private let displays: NotificationRing<HardwareDisplayEvent>
    /// Render-exclusive gate (batch-6 R1): 0 idle, 1 rendering (callback
    /// owns the core), 2 exclusive (control-side mutation in progress).
    /// Callback acquires 0→1 with a single compare-exchange (never waits);
    /// control-side `withExclusiveRender` acquires 0→2.
    private let renderGate = Atomic<UInt8>(0)
    /// Control-side writers announced as waiting for the gate (a count, not
    /// a flag: concurrent writers must not clear each other's announcement).
    /// The render callback checks this BEFORE its compare-exchange and
    /// stays silent while any writer waits, so a waiting writer cannot be
    /// starved by back-to-back blocks repeatedly winning the 0→1 race; it
    /// waits at most for the one block already in flight. This is a
    /// starvation hint only — exclusivity itself is the `renderGate` CAS.
    private let exclusiveWaiterCount = Atomic<Int>(0)
    /// Bounded-wait timeout awaiting its `.renderGateTimeout` diagnostic.
    /// Control side only SETS this atomic; the diagnostic ring is an RT
    /// single-producer SPSC (`NotificationRing`), so only the render
    /// thread may post into it — the next acquired block posts and clears.
    private let pendingGateTimeoutDiagnostic = Atomic<Bool>(false)
    private var slots: [any AudioSynthBackend?] = [nil, nil, nil, nil]
    private var adoptedCount = 0
    private var released: [Bool] = [false, false, false, false]
    private var releaseFades: [LinearSmoothedGain] = []
    private var listeningGains = [Float](repeating: 1, count: maxBackends)
    private var pendingRelease: (index: Int, sequence: UInt64, generation: UInt64)?
    /// Deferred seek completion (pacing gate) + output mute/freeze (RT).
    private var pendingSeek: (sequence: UInt64, generation: UInt64)?
    private var seekMuted = false
    /// Sequence of the latest pacing seek the render thread has applied
    /// (diff begun, output frozen). MIDIPlayerEngine's pacing gate waits on it: without
    /// it a gate poll can run before the callback consumed the command and
    /// read the stale pre-seek "drained" state.
    private let appliedSeekBox = AppliedSeekBox()
    private final class AppliedSeekBox: @unchecked Sendable {
        let value = Atomic<UInt64>(0)
    }
    public var appliedSeekSequence: UInt64 {
        appliedSeekBox.value.load(ordering: .acquiring)
    }
    private var router: PortRouting
    private var playing = false
    private var songLoaded = false
    /// First-song prime pending (control sets, RT commit consumes).
    private var stoppedPrimed = false
    private var lastFadeGain: Float = 1
    /// Telemetry-dirty flag (see `TelemetryDirtyBox`).
    private let telemetryDirtyBox: TelemetryDirtyBox
    private var backendTemps: [UnsafeMutablePointer<Float>] = []
    private var zeroBuf: UnsafeMutablePointer<Float>

    /// MIDIPlayerEngine's command channel (MIDIPlayerEngine posts, RT drains; completions flow back).
    public let commands: CommandQueue<AudioCommand, AudioCompletion>

    public enum Output: Sendable { case processed, raw }

    public init(sampleRate: Double = 48_000, output: Output = .processed) {
        let tap = RealtimePCMTap()
        let telemetry = AtomicSnapshot<ChannelTelemetry>(
            count: Self.bucketChannels,
            repeating: ChannelTelemetry(
                backend: 0, port: 0, channel: 0, program: 0, bankMSB: 0, bankLSB: 0,
                isDrum: false, activeMaskLo: 0, activeMaskHi: 0
            )
        )
        let lyrics = NotificationRing<LyricEvent>(capacity: 64)
        let diagnostics = NotificationRing<DiagnosticEvent>(capacity: 64)
        let displays = NotificationRing<HardwareDisplayEvent>(capacity: 16)
        self.tap = tap
        self.telemetry = telemetry
        self.peaks = AtomicSnapshot<PeakEntry>(count: Self.bucketChannels, repeating: PeakEntry())
        self.transport = AtomicSnapshot<TransportUpdate>(
            count: 1,
            repeating: TransportUpdate(
                position: SongPosition(segment: 0, tick: 0, songSeconds: 0),
                reachedEnd: false, didLoop: false, awaitingPacing: false
            )
        )
        self.lyrics = lyrics
        self.diagnostics = diagnostics
        self.displays = displays
        self.clock = AudioRenderClock(sampleRate: sampleRate)
        self.listening = output == .processed
            ? ListeningMixer(sampleRate: sampleRate, capacity: Self.maxBlockFrames) : nil
        self.commands = CommandQueue<AudioCommand, AudioCompletion>(
            commandCapacity: 64, completionCapacity: 64
        )
        self.releaseFades = (0..<Self.maxBackends).map { _ in
            LinearSmoothedGain(value: 1.0, sampleRate: sampleRate)
        }
        self.backendTemps = (0..<(Self.maxBackends * 2)).map { _ in
            let p = UnsafeMutablePointer<Float>.allocate(capacity: Self.maxBlockFrames)
            p.initialize(repeating: 0, count: Self.maxBlockFrames)
            return p
        }
        let zero = UnsafeMutablePointer<Float>.allocate(capacity: Self.maxBlockFrames)
        zero.initialize(repeating: 0, count: Self.maxBlockFrames)
        self.zeroBuf = zero
        self.router = PortRouting.build(
            sourcePortCount: 1, sourceStandards: [.gm1], backends: [4], policy: .fold
        )
        // SequencerEngine sinks (all RT-safe: rings + snapshot back-buffer writes; every
        // closure captures only locals — never self, so no init cycle).
        let dirtyBox = TelemetryDirtyBox()
        self.telemetryDirtyBox = dirtyBox
        self.sequencer = SequencerEngine(
            onLyric: { [lyrics] seconds, text in
                _ = lyrics.post(LyricEvent(songSeconds: seconds, text: text))
            },
            onDisplay: { [displays] event in
                _ = displays.post(event)
            },
            onDiagnostic: { [diagnostics] code, location in
                _ = diagnostics.post(DiagnosticEvent(code: code, tick: location?.tick))
            },
            onTelemetry: { [telemetry, dirtyBox] event in
                guard
                    let index = Self.bucketIndex(
                        backend: Int(event.backend), port: event.port, channel: event.channel
                    )
                else { return }
                telemetry.backBuffer()[index] = event
                dirtyBox.flag.store(true, ordering: .relaxed)
            }
        )
    }

    deinit {
        for p in backendTemps {
            p.deinitialize(count: Self.maxBlockFrames)
            p.deallocate()
        }
        zeroBuf.deinitialize(count: Self.maxBlockFrames)
        zeroBuf.deallocate()
    }

    // MARK: - Control side (MIDIPlayerEngine; never RT except where noted)

    public var sampleRate: Double { clock.sampleRate }
    public var realtimePCMTap: RealtimePCMTap { tap }
    public var limiterLatencyFrames: Int { listening?.delay ?? 0 }

    /// Configure a stopped export instance before its first frame.
    public func setMixerStopped(_ settings: MixerSettings) {
        listening?.set(MixerSnapshot(settings))
        listening?.reset()
    }

    // MARK: - Per-song loudness (measured during playback, applied next time)

    /// Frames the render callback copies for the background loudness meter.
    public let loudnessCapture = LoudnessCapture()
    private let loudnessCaptureOn = Atomic(false)

    /// Enables/disables copying the mixer input into the capture ring.
    /// RT-safe (one atomic flag); the ring is reset when enabling.
    public func setLoudnessCaptureEnabled(_ enabled: Bool) {
        if enabled { loudnessCapture.reset() }
        loudnessCaptureOn.store(enabled, ordering: .relaxed)
    }

    /// Applies a song's measured loudness to SharedMixer's track gain. Only
    /// meaningful between songs (SharedMixer rejects it mid-drain and during
    /// playback the level would jump), so no render gate is needed.
    public func setTrackLoudnessStopped(measuredLUFS: Float?, targetLUFS: Float) {
        listening?.setTrackLoudness(measuredLUFS: measuredLUFS, targetLUFS: targetLUFS)
    }

    /// Output latency (device + limiter; AudioEngine's AudioEngine sets from hardware).
    public func setOutputLatency(seconds: Double) {
        clock.setOutputLatency(seconds: seconds)
    }

    /// Only control-side callers wait. Announce contention before retrying so
    /// consecutive callbacks cannot starve a writer. Never post commands inside.
    private func acquireExclusiveRenderGate(timeout: TimeInterval?) -> Bool {
        func acquire() -> Bool {
            renderGate.compareExchange(
                expected: 0, desired: 2,
                successOrdering: .acquiring, failureOrdering: .relaxed
            ).exchanged
        }
        if acquire() { return true }
        let start = ProcessInfo.processInfo.systemUptime
        exclusiveWaiterCount.add(1, ordering: .relaxed)
        defer { exclusiveWaiterCount.add(-1, ordering: .releasing) }
        while true {
            if let timeout, !(ProcessInfo.processInfo.systemUptime - start < timeout) { return false }
            if acquire() { return true }
            Thread.sleep(forTimeInterval: 0.0001)
        }
    }

    /// Compatibility entry for stopped callers. Never enter from render or nest gates.
    public func withExclusiveRender<T>(_ body: () throws -> T) rethrows -> T {
        _ = acquireExclusiveRenderGate(timeout: nil)
        defer { renderGate.store(0, ordering: .releasing) }
        return try body()
    }

    /// Live control path: refuse mutation on timeout. Only RT writes the diagnostic ring.
    public func withExclusiveRender<T>(timeout: TimeInterval, _ body: () throws -> T) throws -> T {
        guard acquireExclusiveRenderGate(timeout: timeout) else {
            guard timeout > 0 else { throw ExclusiveRenderError.busy }
            pendingGateTimeoutDiagnostic.store(true, ordering: .releasing)
            throw ExclusiveRenderError.timedOut
        }
        defer { renderGate.store(0, ordering: .releasing) }
        return try body()
    }

    /// Stopped-side first-song load (plain SequencerEngine.loadSong; later songs
    /// arrive via `.commitSong` at block boundaries). The audio callback may
    /// already be running (MIDIPlayerEngine starts it before the first load),
    /// so the whole body runs under the exclusive-render gate.
    public func loadSongStopped(
        _ payload: SequencerSong,
        backends: [any AudioSynthBackend],
        engines: [CompatEngine],
        tracker: ActiveNoteTracker,
        router: PortRouting
    ) {
        withExclusiveRender {
            precondition(backends.count <= Self.maxBackends, "E17 supports ≤ 4 backends")
            sequencer.loadSong(
                payload,
                backends: backends.map { $0 as any MIDISinkBackend },
                engines: engines,
                tracker: tracker
            )
            adoptSlots(backends)
            self.router = router
            songLoaded = true
            playing = false
            resetTransport(position: SongPosition(segment: 0, tick: 0, songSeconds: 0))
        }
    }

    public var isPlaying: Bool { playing }
    public var hasSong: Bool { songLoaded }

    // Telemetry readers (MIDIPlayerEngine's publisher, control side).
    public func readTelemetry(into dst: UnsafeMutableBufferPointer<ChannelTelemetry>) {
        telemetry.read(into: dst)
    }

    public func readPeaks(into dst: UnsafeMutableBufferPointer<PeakEntry>) {
        peaks.read(into: dst)
    }

    /// Latest transport update (position + pacing/loop/end flags; MIDIPlayerEngine polls
    /// for pacing gates and end detection — the update snapshot subsumes a
    /// position-only snapshot).
    public func currentTransportUpdate() -> TransportUpdate {
        var out = [
            TransportUpdate(
                position: SongPosition(segment: 0, tick: 0, songSeconds: 0),
                reachedEnd: false, didLoop: false, awaitingPacing: false
            )
        ]
        return out.withUnsafeMutableBufferPointer {
            transport.read(into: $0)
            return $0[0]
        }
    }

    public func currentPosition() -> SongPosition {
        currentTransportUpdate().position
    }

    public func drainLyrics(max: Int = Int.max) -> [LyricEvent] {
        lyrics.drain(max: max)
    }

    public func drainDiagnostics(max: Int = Int.max) -> [DiagnosticEvent] {
        diagnostics.drain(max: max)
    }

    public func drainDisplays(max: Int = Int.max) -> [HardwareDisplayEvent] {
        displays.drain(max: max)
    }

    public var lyricOverflowCount: Int { lyrics.droppedCount }
    public var diagnosticOverflowCount: Int { diagnostics.droppedCount }

    // MARK: - RT render (render callback or test driver; zero-alloc)

    /// Renders one block into caller buffers (callback or test owned).
    /// Commands drain first (block-start applies), then SequencerEngine advances (or tails
    /// ring when paused/idle), then mix → master gain → tap.
    /// Returns the transport update when advanced (nil when paused/idle).
    @discardableResult
    public func render(
        intoLeft outL: UnsafeMutablePointer<Float>,
        intoRight outR: UnsafeMutablePointer<Float>,
        frameCount: Int
    ) -> TransportUpdate? {
        render(intoLeft: outL, intoRight: outR, frameCount: frameCount) { _, _, _ in }
    }

    /// Offline test probe. Borrowed active sub-blocks only, after transport fades,
    /// before listening DSP. Not an export API (e.g. pacing can later mute frames).
    package func render(
        intoLeft outL: UnsafeMutablePointer<Float>,
        intoRight outR: UnsafeMutablePointer<Float>,
        frameCount: Int,
        observeMix: (UnsafePointer<Float>, UnsafePointer<Float>, Int) -> Void
    ) -> TransportUpdate? {
        precondition(frameCount <= Self.maxBlockFrames, "block exceeds 4096 (E17 contract)")
        guard frameCount > 0 else { return nil }
        // Exclusive gate (batch-6 R1): never wait on the callback — if a
        // control-side mutation holds the gate, or a writer is announced
        // as waiting (it must win the next acquisition, so this block
        // must not re-enter and starve it), this block is digital silence.
        guard exclusiveWaiterCount.load(ordering: .acquiring) == 0,
            renderGate.compareExchange(
                expected: 0, desired: 1,
                successOrdering: .acquiring, failureOrdering: .relaxed
            ).exchanged
        else {
            outL.initialize(repeating: 0, count: frameCount)
            outR.initialize(repeating: 0, count: frameCount)
            return nil
        }
        defer { renderGate.store(0, ordering: .releasing) }
        // Deferred `.renderGateTimeout` (bounded-wait expiry armed it
        // control-side): posted here, on the render thread — the
        // diagnostic ring's sole producer — never from the waiting thread.
        if pendingGateTimeoutDiagnostic.compareExchange(
            expected: true, desired: false,
            successOrdering: .acquiring, failureOrdering: .relaxed
        ).exchanged {
            _ = diagnostics.post(DiagnosticEvent(code: .renderGateTimeout, tick: nil))
        }
        drainCommands()
        settleRelease()
        outL.initialize(repeating: 0, count: frameCount)
        outR.initialize(repeating: 0, count: frameCount)
        renderedFrames = frameCount
        var update: TransportUpdate?
        if playing, songLoaded, !seekMuted, !mixerFailed {
            if let end = pendingEnd {
                update = drainListening(end, outL, outR, offset: 0, capacity: frameCount)
            } else {
                var offset = 0
                var sourceFrames = 0
                var next = sequencer.advance(frameCount: frameCount, clock: clock, router: router) {
                    [self] frames, fadeStart, fadeEnd in
                    let l = outL + offset
                    let r = outR + offset
                    renderBackends(
                        frames: frames, at: offset, outL: outL, outR: outR,
                        fadeStart: fadeStart, fadeEnd: fadeEnd)
                    observeMix(l, r, frames)
                    lastFadeGain = fadeEnd
                    offset += frames
                    // The sequencer still asks backends for padding at the end of a window.
                    // It is not source material and cannot enter the listening chain.
                    if sequencer.isEndPadding { return -Float.infinity }
                    let rms = measureRMS(l, r, frames: frames)
                    sourceFrames = offset
                    if fxBoundarySeen != sequencer.hardBoundaryCount {
                        fxBoundarySeen = sequencer.hardBoundaryCount
                        listening?.reset()
                    }
                    if !sequencer.isAwaitingPacing, let listening {
                        applyListeningTrim(l, r, frames: frames)
                        if loudnessCaptureOn.load(ordering: .relaxed) {
                            loudnessCapture.write(left: l, right: r, count: frames)
                        }
                        listening.process(l, r, frames)
                    }
                    return rms
                }
                if let muteAt = next.muteFromFrame {
                    (outL + muteAt).initialize(repeating: 0, count: frameCount - muteAt)
                    (outR + muteAt).initialize(repeating: 0, count: frameCount - muteAt)
                }
                if next.reachedEnd {
                    for b in 0..<adoptedCount { slots[b]?.allSoundOff(port: nil) }
                    renderedFrames = sourceFrames
                    if let listening {
                        listening.beginDrain(sourceTail: sequencer.tailElapsedFrames)
                        next = drainListening(
                            next, outL, outR, offset: sourceFrames, capacity: frameCount)
                    }
                }
                update = next
                publishTelemetryIfDirty()
            }
            if let update, !mixerFailed {
                writeUpdate(update)
                if update.reachedEnd {
                    playing = false
                    clearTap()
                }
            }
        } else if seekMuted || !playing || !songLoaded {
            // Backends may need to advance a command digest even during silence. Never
            // advance the listening mixer while paused, waiting for pacing, or idle.
            renderBackendsDirect(
                frames: frameCount, outL: outL, outR: outR, frozenGain: lastFadeGain)
            outL.initialize(repeating: 0, count: frameCount)
            outR.initialize(repeating: 0, count: frameCount)
        }
        if mixerFailed {
            outL.initialize(repeating: 0, count: frameCount)
            outR.initialize(repeating: 0, count: frameCount)
            renderedFrames = 0
            update = nil
        }
        if playing, songLoaded {
            tap.writeMono(left: outL, right: outR, count: frameCount)
        }
        copyPeaks()
        pollBackendFailures()
        return update
    }

    /// Adopted-slot capability existentials, cached in `refreshSlotCasts`
    /// (adoption time only) so per-block paths (`copyPeaks`,
    /// `pollBackendFailures`) never pay a protocol cast / dyld lookup.
    private var parameterSlots: [(any BackendParameterConfigurable)?] = [nil, nil, nil, nil]
    private var failureSlots: [(any RuntimeFailureReportingBackend)?] = [nil, nil, nil, nil]
    private var peakSlots: [(any PeakReportingBackend)?] = [nil, nil, nil, nil]
    private var hasPeakReporters = false
    private var droppedVoiceSlots: [(any DroppedVoiceCountingBackend)?] = [nil, nil, nil, nil]
    private var hasDroppedVoiceReporters = false
    private var hasFailureReporters = false
    /// Bit i set when slots[i] conforms to SongClockBackend (bit test only
    /// on RT paths — no cast needed there).
    private var clockSlotMask: UInt8 = 0

    private func refreshSlotCasts() {
        hasDroppedVoiceReporters = false
        clockSlotMask = 0
        hasPeakReporters = false
        hasFailureReporters = false
        for i in 0..<adoptedCount {
            guard let slot = slots[i] else {
                parameterSlots[i] = nil
                failureSlots[i] = nil
                peakSlots[i] = nil
                droppedVoiceSlots[i] = nil
                continue
            }
            listeningGains[i] = powf(10, slot.listeningTrimDB / 20)
            parameterSlots[i] = slot as? any BackendParameterConfigurable
            failureSlots[i] = slot as? any RuntimeFailureReportingBackend
            peakSlots[i] = slot as? any PeakReportingBackend
            if failureSlots[i] != nil { hasFailureReporters = true }
            if peakSlots[i] != nil { hasPeakReporters = true }
            droppedVoiceSlots[i] = slot as? any DroppedVoiceCountingBackend
            if droppedVoiceSlots[i] != nil { hasDroppedVoiceReporters = true }
            if slot is any SongClockBackend { clockSlotMask |= UInt8(1) << i }
        }
        for i in adoptedCount..<Self.maxBackends {
            parameterSlots[i] = nil
            failureSlots[i] = nil
            peakSlots[i] = nil
            droppedVoiceSlots[i] = nil
        }
    }

    /// Live backend parameters (cached existentials; command-time only).
    private func applyBackendParameter(key: UInt8, value: Float) {
        for i in 0..<adoptedCount {
            parameterSlots[i]?.setBackendParameter(key: key, value: value)
        }
    }

    /// One diagnostic the first time a backend reports a runtime failure.
    /// Later renders are already silence. The view model switches engines.
    private func pollBackendFailures() {
        if hasFailureReporters {
            for i in 0..<adoptedCount {
                if let reporter = failureSlots[i], reporter.consumeRuntimeFailure() {
                    _ = diagnostics.post(
                        DiagnosticEvent(code: reporter.runtimeFailureDiagnostic, tick: nil))
                }
            }
        }
        if hasDroppedVoiceReporters {
            for i in 0..<adoptedCount {
                if let reporter = droppedVoiceSlots[i] {
                    let dropped = reporter.consumeDroppedVoiceCount()
                    if dropped > 0 {
                        _ = diagnostics.post(
                            DiagnosticEvent(
                                code: reporter.droppedVoiceDiagnostic, tick: Int64(dropped)))
                    }
                }
            }
        }
    }

    // MARK: - Command execution (RT, block starts)

    /// Every accepted command reserves one completion, even if its seek is
    /// superseded before the hardware drain finishes.
    private func supersedePacedSeek() {
        guard let pending = pendingSeek else { return }
        pendingSeek = nil
        seekMuted = false
        complete(.failed(3), seq: pending.sequence, gen: pending.generation)
    }

    private func drainCommands() {
        while let cmd = commands.tryReceive() {
            switch cmd.payload {
            case .play:
                // Pause cut the sounding notes; bring back the ones still
                // held at the pause point (no-op unless a pause snapshot exists).
                sequencer.resumePlayback()
                playing = true
                complete(.done, seq: cmd.sequence, gen: cmd.generation)
            case .pause:
                sequencer.pausePlayback()
                playing = false
                complete(.done, seq: cmd.sequence, gen: cmd.generation)
            case .unload:
                supersedePacedSeek()
                sequencer.pausePlayback()
                playing = false
                songLoaded = false
                clearTap()
                resetTransport(
                    position: SongPosition(segment: 0, tick: 0, songSeconds: 0))
                complete(.done, seq: cmd.sequence, gen: cmd.generation)
            case .seek(let package, let expectPacing):
                supersedePacedSeek()
                // The destination may play in this same block. Drop the old
                // tail before it, including on seeks without a pacing gate.
                sequencer.applySeek(package)
                // Clear BEFORE the completion posts (the completion is MIDIPlayerEngine's
                // barrier: once it lands, no stale ended can surface).
                resetTransport(
                    position: SongPosition(
                        segment: package.segment, tick: Int64(package.tick),
                        songSeconds: package.songSeconds
                    ))
                if expectPacing {
                    // §6.3: mute + freeze until MIDIPlayerEngine releases the pacing gate;
                    // the completion lands on resume (full await semantics).
                    seekMuted = true
                    pendingSeek = (cmd.sequence, cmd.generation)
                    appliedSeekBox.value.store(cmd.sequence, ordering: .releasing)
                } else {
                    complete(.done, seq: cmd.sequence, gen: cmd.generation)
                }
            case .resumeFromPacing:
                sequencer.resumeFromPacing()
                seekMuted = false
                if let pending = pendingSeek {
                    pendingSeek = nil
                    complete(.done, seq: pending.0, gen: pending.1)
                }
                // command channel 1:1 protocol: the resume itself always completes too
                // (MIDIPlayerEngine consumes both; the seek's lands first, FIFO).
                complete(.done, seq: cmd.sequence, gen: cmd.generation)
            case .resumeFoldPacing(let freezeID):
                sequencer.resumeFromPacing(expectedFreezeID: freezeID)
                complete(.done, seq: cmd.sequence, gen: cmd.generation)
            case .transpose(let semitones):
                sequencer.applyTranspose(semitones)
                complete(.done, seq: cmd.sequence, gen: cmd.generation)
            case .mute(let mute):
                sequencer.applyMute(
                    sourcePort: mute.sourcePort, sourceChannel: mute.sourceChannel,
                    destBackend: mute.destBackend, destPort: mute.destPort,
                    destChannel: mute.destChannel, muted: mute.enabled
                )
                complete(.done, seq: cmd.sequence, gen: cmd.generation)
            case .solo(let solo):
                sequencer.applySolo(
                    sourcePort: solo.sourcePort, sourceChannel: solo.sourceChannel,
                    destBackend: solo.destBackend, destPort: solo.destPort,
                    destChannel: solo.destChannel, soloed: solo.enabled,
                    router: router
                )
                complete(.done, seq: cmd.sequence, gen: cmd.generation)
            case .tempoScale(let scale):
                sequencer.applyTempoScale(scale)
                complete(.done, seq: cmd.sequence, gen: cmd.generation)
            case .loopMode(let mode):
                sequencer.applyLoopMode(mode)
                complete(.done, seq: cmd.sequence, gen: cmd.generation)
            case .setMixer(let snapshot):
                listening?.set(snapshot)
                complete(.done, seq: cmd.sequence, gen: cmd.generation)
            case .setMasterGain(let gain):
                listening?.setGain(gain)
                complete(.done, seq: cmd.sequence, gen: cmd.generation)
            case .setBackendParameter(let key, let value):
                applyBackendParameter(key: key, value: value)
                complete(.done, seq: cmd.sequence, gen: cmd.generation)
            case .setRouting(let routing, let perSegmentStandards):
                router = routing
                if let perSegmentStandards {
                    sequencer.adoptSegmentStandards(perSegmentStandards)
                }
                complete(.done, seq: cmd.sequence, gen: cmd.generation)
            case .adoptTracker(let tracker):
                sequencer.adoptTracker(tracker)
                complete(.done, seq: cmd.sequence, gen: cmd.generation)
            case .adoptLoopData(let applies, let needsPacing, let preloaded):
                sequencer.adoptLoopData(
                    applies: applies, needsPacing: needsPacing,
                    setupSysExPreloaded: preloaded
                )
                complete(.done, seq: cmd.sequence, gen: cmd.generation)
            case .releaseBackend(let index):
                startRelease(index: index, seq: cmd.sequence, gen: cmd.generation)
            case .acquireBackend(let index, let backend):
                finishAcquire(
                    index: index, backend: backend, seq: cmd.sequence, gen: cmd.generation)
            case .commitSong(let payload):
                supersedePacedSeek()
                // Commit can continue rendering inside the current block.
                commitSong(payload)
                complete(.songCommitted, seq: cmd.sequence, gen: cmd.generation)
            case .retireGeneration(let generation):
                complete(.generationRetired(generation), seq: cmd.sequence, gen: cmd.generation)
            }
        }
    }

    private func drainListening(
        _ end: TransportUpdate, _ left: UnsafeMutablePointer<Float>,
        _ right: UnsafeMutablePointer<Float>, offset: Int, capacity: Int
    ) -> TransportUpdate {
        guard let listening else { return end }
        let result = listening.drain(left + offset, right + offset, capacity - offset)
        renderedFrames = offset + result.written
        if renderedFrames < capacity {
            (left + renderedFrames).initialize(repeating: 0, count: capacity - renderedFrames)
            (right + renderedFrames).initialize(repeating: 0, count: capacity - renderedFrames)
        }
        var next = end
        next.reachedEnd = result.done
        pendingEnd = result.done ? nil : end
        return next
    }

    private func complete(_ completion: AudioCompletion, seq: UInt64, gen: UInt64) {
        commands.postCompletion(completion, sequence: seq, generation: gen)
    }

    /// §7.4 handoff step 1: SequencerEngine swaps the backend for null (drains first —
    /// Offs land before the fade), AudioEngine fades 5 ms; the completion lands when
    /// the fade settles (MIDIPlayerEngine holds exclusivity only then).
    private func startRelease(index: Int, seq: UInt64, gen: UInt64) {
        guard index < adoptedCount else {
            complete(.failed(1), seq: seq, gen: gen)
            return
        }
        guard pendingRelease == nil else {
            complete(.failed(2), seq: seq, gen: gen)
            return
        }
        midiMirror[index] = NullBackend.shared
        sequencer.adoptBackends(midiMirror)
        releaseFades[index].setTarget(0)
        pendingRelease = (index, seq, gen)
    }

    /// Settles a release once its fade completes (checked per block).
    private func settleRelease() {
        guard let pending = pendingRelease, releaseFades[pending.index].isSettled else {
            return
        }
        released[pending.index] = true
        pendingRelease = nil
        complete(
            .backendReleased(pending.index), seq: pending.sequence, gen: pending.generation
        )
    }

    private func finishAcquire(
        index: Int, backend: any MIDISinkBackend, seq: UInt64, gen: UInt64
    ) {
        guard index < adoptedCount else {
            complete(.failed(1), seq: seq, gen: gen)
            return
        }
        midiMirror[index] = backend
        sequencer.adoptBackends(midiMirror)
        if let audio = backend as? any AudioSynthBackend {
            slots[index] = audio
        } else {
            preconditionFailure("E17 renders AudioSynthBackends (E19 guarantees)")
        }
        released[index] = false
        releaseFades[index].snapTo(1.0)  // fresh start (no fade-in — new attacks)
        refreshSlotCasts()
        complete(.backendAcquired(index), seq: seq, gen: gen)
    }

    /// Stopped-side first-song prime (MIDIPlayerEngine calls control-side before posting
    /// the first `.commitSong` — `loadSong` allocates, so it must never run in
    /// render; the RT commit then skips its adopt, buffers already primed).
    /// The body runs under the exclusive-render gate: the audio callback may
    /// already be pulling blocks (it starts before the first load), and it
    /// goes silent instead of racing the prime. `stoppedPrimed` is then
    /// consumed by the RT commit (queue release/acquire ordering).
    public func primeStoppedSong(_ payload: CommitSongPayload) {
        withExclusiveRender { primeUnderGate(payload) }
    }

    /// After a pause acknowledgement, install song and SysEx storage together.
    /// Refusal leaves the previous slots and arena untouched. The caller owns
    /// both song values until after the gate has been released.
    package func commitPausedSong(_ payload: CommitSongPayload, arena: PayloadArena) throws {
        try withExclusiveRender(timeout: 0.2) {
            guard !playing, pendingSeek == nil, pendingRelease == nil else {
                throw ExclusiveRenderError.busy
            }
            if !songLoaded { primeUnderGate(payload) }
            commitSong(payload)
            for case let backend as ArenaConsumingBackend in payload.midiBackends {
                backend.setActiveArena(arena)
            }
            // OPNA chooses PLAY5 vs DK4 from the new arena, after commitSong.
            refreshSlotCasts()
        }
    }

    private func primeUnderGate(_ payload: CommitSongPayload) {
        sequencer.loadSong(
            payload.song, backends: payload.midiBackends, engines: payload.engines,
            tracker: payload.tracker
        )
        adoptSlotsForPrime(payload.midiBackends)
        rebuildMirror(from: payload.midiBackends)
        router = payload.router
        songLoaded = true
        clearTap()
        stoppedPrimed = true
        resetTransport(position: SongPosition(segment: 0, tick: 0, songSeconds: 0))
    }

    /// After an unload acknowledgement (or device loss), relinquish ownership
    /// off the callback. Never discard a command that still needs a completion.
    package func detachStoppedSong() throws {
        let retired = try withExclusiveRender(timeout: 0.2) { () -> [any AudioSynthBackend] in
            guard pendingSeek == nil, pendingRelease == nil else { throw ExclusiveRenderError.busy }
            let retained = slots.compactMap { $0 }
            if songLoaded {
                sequencer.pausePlayback()
                clearTap()
                resetTransport(position: SongPosition(segment: 0, tick: 0, songSeconds: 0))
            }
            playing = false
            songLoaded = false
            stoppedPrimed = false
            seekMuted = false
            sequencer.detachStoppedSong()
            for case let backend as ArenaConsumingBackend in retained {
                backend.setActiveArena(nil)
            }
            adoptSlots([])
            return retained
        }
        // A backend destructor may wait for its worker. Keep it outside the gate.
        withExtendedLifetime(retired) {}
    }

    private func adoptSlotsForPrime(_ backends: [any MIDISinkBackend]) {
        precondition(backends.count <= Self.maxBackends, "E17 supports ≤ 4 backends")
        adoptedCount = backends.count
        for i in 0..<adoptedCount {
            guard let audio = backends[i] as? any AudioSynthBackend else {
                preconditionFailure("E17 renders AudioSynthBackends (E19 guarantees)")
            }
            slots[i] = audio
            released[i] = false
            releaseFades[i].snapTo(1.0)
        }
        for i in adoptedCount..<Self.maxBackends {
            slots[i] = nil
        }
        refreshSlotCasts()
    }
    private func commitSong(_ payload: CommitSongPayload) {
        if stoppedPrimed {
            stoppedPrimed = false  // prime already loaded; buffers are primed
        } else {
            sequencer.adoptSongRT(
                payload.song, backends: payload.midiBackends, engines: payload.engines,
                tracker: payload.tracker
            )
        }
        precondition(
            payload.midiBackends.count <= Self.maxBackends, "E17 supports ≤ 4 backends"
        )
        adoptedCount = payload.midiBackends.count
        for i in 0..<adoptedCount {
            guard let audio = payload.midiBackends[i] as? any AudioSynthBackend else {
                preconditionFailure("E17 renders AudioSynthBackends (E19 guarantees)")
            }
            slots[i] = audio
            released[i] = false
            releaseFades[i].snapTo(1.0)
        }
        for i in adoptedCount..<Self.maxBackends {
            slots[i] = nil
        }
        rebuildMirror(from: payload.midiBackends)
        refreshSlotCasts()
        router = payload.router
        songLoaded = true
        clearTap()  // p.8: song swaps return to the baseline (no residue)
        resetTransport(
            position: SongPosition(
                segment: payload.song.prepared.segments.first?.index ?? 0,
                tick: 0, songSeconds: 0
            ))
    }

    /// MIDI mirror for SequencerEngine adopts (reserved once at init; RT only assigns
    /// within capacity — audited allocation-free. SequencerEngine reads it (never stores),
    /// so in-place index swaps never trigger COW).
    private var midiMirror: [any MIDISinkBackend] = {
        var mirror: [any MIDISinkBackend] = []
        mirror.reserveCapacity(4)
        return mirror
    }()

    private func rebuildMirror(from list: [any MIDISinkBackend]) {
        midiMirror.removeAll(keepingCapacity: true)
        for backend in list.prefix(Self.maxBackends) {
            midiMirror.append(backend)
        }
    }

    private func adoptSlots(_ backends: [any AudioSynthBackend]) {
        adoptedCount = backends.count
        for i in 0..<adoptedCount {
            slots[i] = backends[i]
            released[i] = false
            releaseFades[i].snapTo(1.0)
        }
        for i in adoptedCount..<Self.maxBackends {
            slots[i] = nil
        }
        midiMirror.removeAll(keepingCapacity: true)
        for i in 0..<adoptedCount {
            midiMirror.append(slots[i]! as any MIDISinkBackend)
        }
        refreshSlotCasts()
    }

    // MARK: - Backend rendering (RT)

    /// Renders one SequencerEngine sub-block (faded mix appended at `at`).
    private func renderBackends(
        frames: Int, at offset: Int, outL: UnsafeMutablePointer<Float>,
        outR: UnsafeMutablePointer<Float>, fadeStart: Float, fadeEnd: Float
    ) {
        for b in 0..<adoptedCount {
            guard !released[b], let backend = slots[b] else { continue }
            let tempL = backendTemps[b * 2]
            let tempR = backendTemps[b * 2 + 1]
            backend.render(left: tempL, right: tempR, frameCount: frames)
            let fading = !releaseFades[b].isSettled
            for i in 0..<frames {
                let t = frames <= 1 ? 1 : Float(i) / Float(frames - 1)
                var gain = fadeStart + (fadeEnd - fadeStart) * t
                if fading {
                    gain *= releaseFades[b].next()
                }
                let left = tempL[i] * gain
                let right = tempR[i] * gain
                outL[offset + i] += left
                outR[offset + i] += right
                if adoptedCount > 1 && listening != nil {
                    // Keep each faded stem; the release ramp must only advance once.
                    tempL[i] = left
                    tempR[i] = right
                }
            }
        }
    }

    /// Compensate only after the unmodified source probe and tail RMS. No clipping,
    /// dynamics or feedback into the synth. SharedMixer owns final peak protection.
    private func applyListeningTrim(
        _ left: UnsafeMutablePointer<Float>, _ right: UnsafeMutablePointer<Float>, frames: Int
    ) {
        if adoptedCount == 1 {
            let gain = listeningGains[0]
            guard gain != 1 else { return }
            for i in 0..<frames {
                left[i] *= gain
                right[i] *= gain
            }
            return
        }
        left.update(repeating: 0, count: frames)
        right.update(repeating: 0, count: frames)
        for b in 0..<adoptedCount where !released[b] && slots[b] != nil {
            let gain = listeningGains[b]
            let l = backendTemps[b * 2]
            let r = backendTemps[b * 2 + 1]
            for i in 0..<frames {
                left[i] += l[i] * gain
                right[i] += r[i] * gain
            }
        }
    }

    /// Paused/idle tails (no SequencerEngine): backends render at the frozen fade gain.
    private func renderBackendsDirect(
        frames: Int, outL: UnsafeMutablePointer<Float>, outR: UnsafeMutablePointer<Float>,
        frozenGain: Float
    ) {
        for b in 0..<adoptedCount {
            guard !released[b], let backend = slots[b] else { continue }
            // A song stream contains future music, not just synth release tails.
            // Leave its read cursor parked even while the device keeps pulling.
            if clockSlotMask & (UInt8(1) << b) != 0 {
                if pendingRelease?.index == b { releaseFades[b].snapTo(0) }
                continue
            }
            let tempL = backendTemps[b * 2]
            let tempR = backendTemps[b * 2 + 1]
            backend.render(left: tempL, right: tempR, frameCount: frames)
            let fading = !releaseFades[b].isSettled
            for i in 0..<frames {
                var gain = frozenGain
                if fading {
                    gain *= releaseFades[b].next()
                }
                outL[i] += tempL[i] * gain
                outR[i] += tempR[i] * gain
            }
        }
    }

    /// Post-fade, pre-master-gain RMS in dBFS (tail detection is song-content
    /// based — mute/master-independent; silence floors at -120, never NaN).
    private func measureRMS(
        _ left: UnsafeMutablePointer<Float>, _ right: UnsafeMutablePointer<Float>, frames: Int
    ) -> Float {
        guard frames > 0 else { return -120 }
        var sum: Float = 0
        for i in 0..<frames {
            sum += left[i] * left[i] + right[i] * right[i]
        }
        let rms = (sum / Float(frames * 2)).squareRoot()
        guard rms > 0 else { return -120 }
        return 20 * log10(rms)
    }

    // MARK: - Telemetry (RT writes, MIDIPlayerEngine's publisher reads)

    private static func bucketIndex(backend: Int, port: UInt8, channel: UInt8) -> Int? {
        let p = Int(port)
        guard backend >= 0, backend < Self.maxBackends, p < 16 else { return nil }
        return ((backend * 16) + p) * 16 + Int(channel & 0x0F)
    }

    private func publishTelemetryIfDirty() {
        if telemetryDirtyBox.flag.load(ordering: .relaxed) {
            telemetry.publish()
            telemetryDirtyBox.flag.store(false, ordering: .relaxed)
        }
    }

    private func writeUpdate(_ update: TransportUpdate) {
        let back = transport.backBuffer()
        back[0] = update
        transport.publish()
    }

    /// Clears a sticky ended snapshot on explicit state changes (P0: replay,
    /// seek, song swap, unload must never inherit the old flag). RT-writer
    /// from command handlers; the stopped entry points below call it with
    /// exclusive ownership (no render in flight — same single-writer rule).
    private func resetTransport(position: SongPosition) {
        pendingEnd = nil
        listening?.reset()
        fxBoundarySeen = sequencer.hardBoundaryCount
        writeUpdate(
            TransportUpdate(
                position: position, reachedEnd: false, didLoop: false,
                awaitingPacing: false
            ))
    }

    private func copyPeaks() {
        // Reporters cached at adoption (peakSlots): FluidSynth-only blocks
        // never cast; the walk below is nil checks only.
        if hasPeakReporters {
            let back = peaks.backBuffer()
            for b in 0..<adoptedCount {
                if let reporter = peakSlots[b] {
                    // Peak-reporting backends fill per-destination-channel
                    // peaks; the rest leave zeros.
                    let parked =
                        clockSlotMask & (UInt8(1) << b) != 0
                        && (!playing || !songLoaded || seekMuted)
                    for p in 0..<reporter.supportedPortCount {
                        for c in 0..<16 {
                            guard
                                let index = Self.bucketIndex(
                                    backend: b, port: UInt8(p), channel: UInt8(c)
                                )
                            else { continue }
                            let peak =
                                parked
                                ? (l: Float.zero, r: Float.zero)
                                : reporter.peak(port: UInt8(p), channel: UInt8(c))
                            back[index] = PeakEntry(peakL: peak.l, peakR: peak.r)
                        }
                    }
                }
            }
        }
        peaks.publish()
    }

    private func clearTap() {
        // p.8 stop/swap/end flatline: overwrite the newest history with zeros.
        tap.writeMono(left: zeroBuf, right: zeroBuf, count: Self.maxBlockFrames)
    }
}
