// SPDX-License-Identifier: GPL-3.0-or-later
// sample-accurate scheduling core (§6.1-§6.5, §7.2 clock contract).
//
// Threading: exclusively owned by its driver (normally the render callback
// via PresetResolver/MIDIPlayerEngine). `loadSong` runs stopped; every other method is real-time
// callable: fixed buffers, no heap allocation after load, codes not messages.
// MIDIPlayerEngine routes control operations through its §7.4 channels and calls the
// `apply*` methods at block starts; tests call directly.
//
// Time model: the clock owns output frames (monotonic). Song position is
// (segment, event cursor, songNow): songNow advances N*scale/rate per window,
// rewinds on loop foldback, and snaps on seek/segment entry (the +1-frame
// Type 2 rule is encoded in the snap, so it survives window edges).
// Event output offsets derive from songNow each pass, keeping them monotonic
// while song content repeats under loops.
//
// Structural guarantees (no special cases in the walk):
// - Every distinct output offset is a sub-block cut: high-level calls execute
//   immediately per output (file order preserved) and take effect before the
//   sub-block's audio renders — the §6.2 cut requirement, satisfied by shape.
// - CompatEngine's CC state is the pedal logical truth: mutes park the backend while
//   CompatEngine keeps tracking, so unmute restores without extra bookkeeping.
// - SequencerEngine's hold model triggers on CompatEngine OUTPUTS (never inputs): what CompatEngine drops
//   (MT-32 degrade) is never held.
// - All sends in one sub-block share sampleOffset 0 (§7.2: offsets restart
//   after every sub-block cut); backends reconstruct via send/render order.

import MidiCompat
import MidiEngineCore

/// Loop mode (§6.4 scheme A).
public enum LoopMode: Sendable, Equatable {
    case off
    case infinite
    /// Play n full rounds (`n >= 1`), then fade `fadeOutSeconds` (actual
    /// output seconds; 0 = no fade, straight through).
    case count(Int, fadeOutSeconds: Double)
}

/// One advance's report (by value; MIDIPlayerEngine publishes onward).
public struct TransportUpdate: Sendable, Equatable {
    public var position: SongPosition
    /// Ended and staying ended (STICKY level, not an edge: true from the
    /// ending block until an explicit seek/load/reset clears it, so a 30 Hz
    /// poller can never miss the end to a next-block overwrite).
    public var reachedEnd: Bool
    /// Folded back during this block (edge; resume-folds are known to MIDIPlayerEngine,
    /// which called `resumeFromPacing` itself).
    public var didLoop: Bool
    /// Frozen awaiting MT-32 pacing (level; MIDIPlayerEngine resumes when synced).
    public var awaitingPacing: Bool
    /// Monotonic freeze ID while `awaitingPacing` is true (`0` when unfrozen).
    /// Lets the 30 Hz/5 Hz telemetry poller distinguish consecutive folds even
    /// when a fold resumes and the next fold freezes between two polls.
    public var pacingFreezeID: UInt64
    /// Freeze start frame within this block, when frozen: frames before it
    /// hold valid pre-freeze audio (kept); at/after it are muted digest
    /// output. Nil when unfrozen. Seeks freeze whole blocks (offset 0 —
    /// they apply at block starts); folds can freeze mid-block.
    public var muteFromFrame: Int?

    public init(
        position: SongPosition, reachedEnd: Bool, didLoop: Bool, awaitingPacing: Bool,
        pacingFreezeID: UInt64 = 0, muteFromFrame: Int? = nil
    ) {
        self.position = position
        self.reachedEnd = reachedEnd
        self.didLoop = didLoop
        self.awaitingPacing = awaitingPacing
        self.pacingFreezeID = pacingFreezeID
        self.muteFromFrame = muteFromFrame
    }
}

/// Per-channel telemetry (original pitches: SequencerEngine un-transposes so ScoreView
/// lights spans directly; MIDIPlayerEngine/PresetResolver enrich with peaks).
public struct ChannelTelemetry: Sendable, Equatable {
    public var backend: UInt8
    public var port: UInt8
    public var channel: UInt8
    public var program: UInt8
    public var appliedSource: PresetSourceID?
    package var appliedBank: UInt8?
    public var customTimbre: Bool
    public var bankMSB: UInt8
    public var bankLSB: UInt8
    public var isDrum: Bool
    /// Committed XG kit bank; the raw bank fields above may already be pending another selection.
    public var xgKitBank: UInt8?
    /// Sounding original pitches 0-63 / 64-127.
    public var activeMaskLo: UInt64
    public var activeMaskHi: UInt64
    /// A4 float-bar fields (CompatEngine truth, read live per sweep).
    public var volume: UInt8
    public var pan: UInt8
    public var reverbSend: UInt8
    public var chorusSend: UInt8
    public var effects: ChannelEffectsSnapshot
    public var pitchBend: UInt16
    public var lastFallback: PresetFallbackInfo?

    public init(
        backend: UInt8, port: UInt8, channel: UInt8, program: UInt8,
        bankMSB: UInt8, bankLSB: UInt8, isDrum: Bool,
        activeMaskLo: UInt64, activeMaskHi: UInt64, volume: UInt8 = 100,
        pan: UInt8 = 64, reverbSend: UInt8 = 40, chorusSend: UInt8 = 0,
        appliedSource: PresetSourceID? = nil, customTimbre: Bool = false,
        pitchBend: UInt16 = 8192, lastFallback: PresetFallbackInfo? = nil,
        xgKitBank: UInt8? = nil, appliedBank: UInt8? = nil, effects: ChannelEffectsSnapshot = .init()
    ) {
        self.backend = backend
        self.port = port
        self.channel = channel
        self.program = program
        self.appliedSource = appliedSource
        self.appliedBank = appliedBank
        self.customTimbre = customTimbre
        self.bankMSB = bankMSB
        self.bankLSB = bankLSB
        self.isDrum = isDrum
        self.xgKitBank = xgKitBank
        self.activeMaskLo = activeMaskLo
        self.activeMaskHi = activeMaskHi
        self.volume = volume
        self.pan = pan
        self.reverbSend = reverbSend
        self.chorusSend = chorusSend
        self.effects = effects
        self.pitchBend = pitchBend
        self.lastFallback = lastFallback
    }
}

/// One scheduled item: tick + compat input in SOURCE ports (SequencerEngine routes live
/// through the per-call router, so policy switches need no re-handoff).
public struct ScheduledEvent: Sendable, Equatable {
    public var tick: UInt32
    public var input: CompatInput
    /// Setup SysEx preloaded by the silent drive (segment 0, at or before
    /// the first note, non-display). When the song's
    /// `setupSysExPreloaded` is true, dispatch still runs the compat process
    /// (channel assignment + LCD state) but withholds the `.sysEx` send to
    /// pacing backends — the bytes are already on the device and a live
    /// re-send would clobber just-applied programs.
    public var isPreloadedSetupSysEx: Bool = false

    /// Original packet only on the first decoded item. Nil for synthetic resets and
    /// firmware setup already applied off-thread. Indexes stay stable across live swaps.
    public var firmwarePacket: SysExHandle?
    /// A decoded GS DT1 still selects GS mode in the original OPL3 driver.
    /// Unlike 88emu it does not preload setup packets.
    public var originalDriverDT1 = false
    public var syntheticReset: Bool

    public init(tick: UInt32, input: CompatInput, isPreloadedSetupSysEx: Bool = false,
                firmwarePacket: SysExHandle? = nil, originalDriverDT1: Bool = false,
                syntheticReset: Bool = false) {
        self.syntheticReset = syntheticReset
        self.originalDriverDT1 = originalDriverDT1
        self.firmwarePacket = firmwarePacket
        self.tick = tick
        self.input = input
        self.isPreloadedSetupSysEx = isPreloadedSetupSysEx
    }
}

/// Prebuilt pacing-restore data for one backend (built control-side,
/// adopted allocation-free on the render thread).
public struct PacingRestorePlan: Sendable, Equatable {
    /// Diff target writes (prefix order); empty when nothing must change.
    public var writes: [MT32TargetWrite]
    /// Chase shorts (packed); the backend paces them after its diff
    /// (never under a reset).
    public var chaseShorts: [MT32ChaseShort]
    /// Load-time proof that this loop folds without touching memory: no
    /// live DT1 in the loop body and every program/selection identical at
    /// loop entry and loop end (only CC 1/7/10/11 and bend may differ).
    /// Such a fold needs neither the reset/diff nor the freeze — just
    /// `cleanEvents` as ordinary shorts. False keeps the full
    /// reset + diff + chase path untouched.
    public var isCleanFold: Bool
    /// The proof holds only while the tick-0 setup writes inside the loop
    /// body stay preloaded on the device (they are withheld from the live
    /// stream then); with `setupSysExPreloaded == false` the full path
    /// runs instead.
    public var cleanNeedsPreload: Bool
    /// Loop-entry values of the controllers whose end-of-loop value differs
    /// (CC 1/7/10/11, pitch bend); sent as plain events on a clean fold.
    public var cleanEvents: [CompatEvent]

    public init(
        writes: [MT32TargetWrite], chaseShorts: [MT32ChaseShort],
        isCleanFold: Bool = false, cleanNeedsPreload: Bool = false,
        cleanEvents: [CompatEvent] = []
    ) {
        self.writes = writes
        self.chaseShorts = chaseShorts
        self.isCleanFold = isCleanFold
        self.cleanNeedsPreload = cleanNeedsPreload
        self.cleanEvents = cleanEvents
    }
}

/// Prebuilt loop-start application for one engine (the facade builds per
/// segment per engine via StateChaser).
public struct LoopApply: Sendable, Equatable {
    public var events: [CompatEvent]
    public var calls: [CompatBackendCall]
    /// Pacing restore for this backend; nil for non-pacing backends.
    public var pacingRestore: PacingRestorePlan?
    public var restorePorts: [PortState]
    public var firmwareRestore: [CompatEvent]
    public var firmwareReset: Bool

    public init(
        events: [CompatEvent], calls: [CompatBackendCall],
        pacingRestore: PacingRestorePlan? = nil, restorePorts: [PortState] = [],
        firmwareRestore: [CompatEvent] = [], firmwareReset: Bool = false
    ) {
        self.firmwareReset = firmwareReset
        self.restorePorts = restorePorts
        self.firmwareRestore = firmwareRestore
        self.events = events
        self.calls = calls
        self.pacingRestore = pacingRestore
    }
}

/// SequencerEngine's load payload (MIDIPlayerEngine assembles; backends/engines/tracker ride alongside).
public struct SequencerSong: Sendable {
    public var prepared: PreparedSong
    /// Per segment position: tick-ordered scheduled stream.
    public var streams: [[ScheduledEvent]]
    /// Per segment position, per backend index: loop-start application.
    public var loopApplies: [[LoopApply]]
    /// Per segment position: the loop body carries pacing writes, so every
    /// fold must freeze for pacing (the facade computes this statically; the
    /// freeze itself is usually absorbed instantly with no audible pause).
    public var loopNeedsPacing: [Bool]
    /// Per segment position: (tick, text) lyric timelines, tick-ascending.
    public var lyrics: [[(tick: UInt32, text: String)]]
    /// Per segment position: destination initial standards (Type 2: each
    /// segment takes effect at its switch; empty = pre-ActiveNoteTracker payloads, the
    /// engines keep their load profile across the switch).
    public var perSegmentStandards: [[DestPortStandard]]
    /// The live pacing device already holds the segment-0 setup writes
    /// (load or handoff silent-drive/chase drained): dispatch withholds
    /// their live re-send (see `ScheduledEvent.isPreloadedSetupSysEx`).
    /// False for non-pacing songs and whenever the device state is unproven.
    public var setupSysExPreloaded: Bool = false

    public init(
        prepared: PreparedSong,
        streams: [[ScheduledEvent]],
        loopApplies: [[LoopApply]],
        loopNeedsPacing: [Bool],
        lyrics: [[(tick: UInt32, text: String)]],
        perSegmentStandards: [[DestPortStandard]] = [],
        setupSysExPreloaded: Bool = false
    ) {
        self.prepared = prepared
        self.streams = streams
        self.loopApplies = loopApplies
        self.loopNeedsPacing = loopNeedsPacing
        self.lyrics = lyrics
        self.perSegmentStandards = perSegmentStandards
        self.setupSysExPreloaded = setupSysExPreloaded
    }
}

/// Seek package (MIDIPlayerEngine computes via StateChaser, control-side). Locks ride in
/// the engines wholesale — there is intentionally no separate lock call, so
/// MIDIPlayerEngine can never set a flag without re-chasing state.
public struct SeekPackage: Sendable {
    /// Replacement engines with target ports adopted (adopted live).
    public var engines: [CompatEngine]
    /// Per-engine application lists, backend-aligned with `engines`.
    public var applies: [(events: [CompatEvent], calls: [CompatBackendCall])]
    /// Per-engine pacing restore plans, backend-aligned with `engines`;
    /// nil for non-pacing backends.
    public var pacingRestores: [PacingRestorePlan?]
    public var segment: Int
    public var eventIndex: Int
    public var songSeconds: Double
    public var tick: UInt32

    public init(
        engines: [CompatEngine],
        applies: [(events: [CompatEvent], calls: [CompatBackendCall])],
        pacingRestores: [PacingRestorePlan?] = [],
        segment: Int,
        eventIndex: Int,
        songSeconds: Double,
        tick: UInt32
    ) {
        self.engines = engines
        self.applies = applies
        self.pacingRestores = pacingRestores
        self.segment = segment
        self.eventIndex = eventIndex
        self.songSeconds = songSeconds
        self.tick = tick
    }
}
/// Fixed backend refs (see `SequencerEngine.backends`).
private struct BackendSlots {
    private var slots: [any MIDISinkBackend?] = [nil, nil, nil, nil]
    // Capability existentials cached at adoption (`setAll`) so RT paths
    // (flush/pacing/fan-out) never pay a protocol cast per block/event.
    private var pacingSlots: [any PacingBackend?] = [nil, nil, nil, nil]
    private var hardwareSlots: [any HardwareMIDIBackend?] = [nil, nil, nil, nil]
    private(set) var primarySongClock: (any SongClockBackend)?
    private(set) var count = 0
    var isEmpty: Bool { count == 0 }
    subscript(_ index: Int) -> any MIDISinkBackend {
        get {
            precondition(index < count, "backend index OOB (E13 bug)")
            return slots[index]!
        }
        set {
            precondition(index < 4, "backend index OOB (E13 bug)")
            slots[index] = newValue
        }
    }

    func pacing(_ index: Int) -> (any PacingBackend)? {
        index < count ? pacingSlots[index] : nil
    }

    func hardware(_ index: Int) -> (any HardwareMIDIBackend)? {
        index < count ? hardwareSlots[index] : nil
    }

    mutating func setAll(_ list: [any MIDISinkBackend]) {
        precondition(list.count <= 4, "E13 supports ≤ 4 backends")
        for i in 0..<list.count {
            slots[i] = list[i]
            pacingSlots[i] = list[i] as? any PacingBackend
            hardwareSlots[i] = list[i] as? any HardwareMIDIBackend
        }
        primarySongClock = list.first as? any SongClockBackend
        // Release stale refs (MIDIPlayerEngine-retained — no RT dealloc by protocol).
        for i in list.count..<4 {
            slots[i] = nil
            pacingSlots[i] = nil
            hardwareSlots[i] = nil
        }
        count = list.count
    }
}

public final class SequencerEngine: @unchecked Sendable {
    /// Telemetry cadence: full sweep every 1024 output frames (~47 Hz @48k).
    private static let telemetryInterval: Int64 = 1024
    /// Phase 1 backend ceiling (FluidSynth/FM/MT-32/AU); buffers presized.
    private static let maxBackends = 4
    /// Telemetry bucket stride (Phase 1 backends carry ≤ 4 ports; ≥ 16 ports
    /// are skipped in telemetry only, never in audio).
    private static let bucketPorts = 16
    /// Sustain/sostenuto hold + snapshot capacity (= FluidSynth default
    /// polyphony; overflow sends through, backends steal anyway).
    private static let heldCapacity = 256
    /// Segment ceiling (fixed lyric cursors; MIDIPlayerEngine rejects beyond).
    private static let maxSegments = 64

    private let onLyric: @Sendable (Double, String) -> Void
    private let onDisplay: @Sendable (HardwareDisplayEvent) -> Void
    private let onDiagnostic: @Sendable (DiagnosticCode, DiagnosticLocation?) -> Void
    private let onTelemetry: @Sendable (ChannelTelemetry) -> Void

    private var song: SequencerSong?
    private var engines: [CompatEngine] = []
    /// Fixed 4-slot backend refs (never reallocates; adopts assign slots, so
    /// block-boundary swaps stay allocation-free — no array COW on RT).
    /// Subscript force-unwraps by the audited invariant (indexed < count only).
    private var backends = BackendSlots()
    /// Union-scanned tracker, adopted with the song or a routing change.
    private var tracker: ActiveNoteTracker?
    /// One-shot diagnostic latches for tracker degradation (reset on adopt).
    private var trackerOverflowDiagnosed = false
    private var trackerUnseenDiagnosed = false

    // MARK: - Transport (MIDIPlayerEngine-owned; preserved across songs, applied at blocks)

    private var transpose: Int8 = 0
    private var muteBits = InlineArray<32, UInt64>(repeating: 0)
    private var soloBits = InlineArray<32, UInt64>(repeating: 0)
    private var soloCount = 0
    private var loopMode: LoopMode = .off
    private var tempoScale: Double = 1.0

    // MARK: - Cursor

    private var segPos = 0
    private var eventIndex = 0
    private var songNow = 0.0
    /// Fixed lyric cursors (segments ≤ 64; Type 2 beyond that is rejected by
    /// MIDIPlayerEngine — absurd files only). Fixed so block-boundary commits stay
    /// allocation-free (AudioEngine's commitSong path).
    private var lyricCursors = InlineArray<64, Int>(repeating: 0)
    private var lyricCount = 0
    // MARK: - Loop / fade / tail

    private var loopRound = 0
    private var fading = false
    private var fadeStartAbs: Int64 = 0
    private var fadeTotalFrames: Int64 = 0
    private var tailActive = false
    private var tailLowFrames: Int64 = 0
    private var tailTotalFrames: Int64 = 0
    private var songEnded = false
    /// During advance's render callback only: the song already ended and these frames
    /// merely fill the device window. The host may drain its own effects here instead.
    package var isEndPadding: Bool { songEnded }
    private var awaitingPacing = false
    private var pendingFold = false
    private var firmwareCursor = -1
    private var firmwareWait = 0
    /// Strictly monotonic fold-freeze counter (never reset across songs/seeks).
    private var pacingFreezeID: UInt64 = 0

    /// bumps at every content boundary the render callback cannot see
    /// from the outside (Type 2 segment switch, fade-to-zero end, fold pacing
    /// mute/resume). The master effect chain compares it before each sub-block
    /// and drops its tails.
    public private(set) var hardBoundaryCount: UInt64 = 0

    /// True while a loop fold is frozen waiting for hardware/MT-32 pacing.
    public var isAwaitingPacing: Bool { awaitingPacing }

    /// Frames already spent in the natural-end tail (`-1` outside a tail).
    public var tailElapsedFrames: Int64 { tailActive ? tailTotalFrames : -1 }

    // MARK: - Cached per-segment derivations

    private var cachedLoopUsable = false
    private var cachedLoopStartIndex = 0
    private var cachedLoopStartTick: UInt32 = 0
    private var cachedLoopLenSec = 0.0
    private var cachedLoopEndSec = 0.0
    private var cachedEotSec = 0.0
    private var cachedHasPostlude = false

    private var outputAbs: Int64 = 0
    private var framesSinceTelemetry: Int64 = 0

    // MARK: - Reused buffers (sized at load; never grown on RT)

    private var compatOutput = CompatOutput()
    private var sendBuffers: [[TimedBackendEvent]] = []
    private var telemetryBuckets: [UInt64] = []

    private struct HeldNote {
        var packed: UInt32
        var pitch: UInt8
        var bySustain: Bool
        var bySost: Bool
        /// True when Note Off was withheld and must be emitted on release.
        /// False for MT-32 native sustain (Note Off already went out so munt
        /// transitions POLY_Playing → POLY_Held; kept here for telemetry only).
        var sendOffOnRelease: Bool
        /// Original note-on velocity (0 = one-shot, never re-struck on resume).
        var velocity: UInt8 = 0
        /// Cut by a pause (Off already sent / synth pedal parked); re-struck
        /// by `resumePlayback`, dropped by anything that cancels held notes.
        var suspended: Bool = false
    }

    private var heldBuf = InlineArray<256, HeldNote>(
        repeating: HeldNote(
            packed: 0, pitch: 0, bySustain: false, bySost: false, sendOffOnRelease: true
        )
    )
    /// True between `pausePlayback` and `resumePlayback` (or any cancel).
    private var pausedSnapshot = false
    private var heldCount = 0
    private var sostBuf = InlineArray<256, UInt32>(repeating: 0)
    private var sostCount = 0

    public init(
        onLyric: @Sendable @escaping (Double, String) -> Void,
        onDisplay: @Sendable @escaping (HardwareDisplayEvent) -> Void,
        onDiagnostic: @Sendable @escaping (DiagnosticCode, DiagnosticLocation?) -> Void,
        onTelemetry: @Sendable @escaping (ChannelTelemetry) -> Void
    ) {
        self.onLyric = onLyric
        self.onDisplay = onDisplay
        self.onDiagnostic = onDiagnostic
        self.onTelemetry = onTelemetry
        telemetryBuckets = [UInt64](
            repeating: 0, count: Self.maxBackends * Self.bucketPorts * 16 * 2
        )
    }

    // MARK: - Load / handoff (loadSong stopped; adopts at block starts)

    /// Adopts a fully prepared song. Stopped-side only. Transport
    /// (transpose/mute/solo/loop/tempo) is MIDIPlayerEngine's and survives across songs.
    public func loadSong(
        _ payload: SequencerSong,
        backends newBackends: [any MIDISinkBackend],
        engines newEngines: [CompatEngine],
        tracker newTracker: ActiveNoteTracker
    ) {
        precondition(newBackends.count <= Self.maxBackends, "E13 supports ≤ 4 backends")
        precondition(newBackends.count == newEngines.count, "backends/engines misaligned (E19 bug)")
        precondition(
            payload.prepared.segments.count <= Self.maxSegments, "E13 supports ≤ 64 segments"
        )
        song = payload
        backends.setAll(newBackends)
        engines = newEngines
        tracker = newTracker
        trackerOverflowDiagnosed = false
        trackerUnseenDiagnosed = false
        lyricCount = payload.prepared.segments.count
        for i in 0..<lyricCount {
            lyricCursors[i] = 0
        }
        sendBuffers = (0..<Self.maxBackends).map { _ in [TimedBackendEvent]() }
        for b in 0..<sendBuffers.count {
            sendBuffers[b].reserveCapacity(512)
        }
        segPos = 0
        eventIndex = 0
        songNow = 0
        loopRound = 0
        fading = false
        tailActive = false
        tailLowFrames = 0
        tailTotalFrames = 0
        songEnded = false
        awaitingPacing = false
        pendingFold = false
        firmwareCursor = -1
        heldCount = 0
        sostCount = 0
        pausedSnapshot = false
        framesSinceTelemetry = 0
        cacheSegment()
    }

    /// Block-boundary song commit (AudioEngine-RT, §7.4 latest-wins): identical to
    /// `loadSong` but allocation-free (fixed buffers reused). Requires a
    /// prior `loadSong` (presized buffers) — AudioEngine always loads stopped first.
    /// MIDIPlayerEngine retains the previous payload until this call's completion, so no
    /// array storage deallocates on RT (documented MIDIPlayerEngine contract).
    public func adoptSongRT(
        _ payload: SequencerSong,
        backends newBackends: [any MIDISinkBackend],
        engines newEngines: [CompatEngine],
        tracker newTracker: ActiveNoteTracker
    ) {
        precondition(newBackends.count <= Self.maxBackends, "E13 supports ≤ 4 backends")
        precondition(newBackends.count == newEngines.count, "backends/engines misaligned (E19 bug)")
        precondition(
            payload.prepared.segments.count <= Self.maxSegments, "E13 supports ≤ 64 segments"
        )
        precondition(
            sendBuffers.count == Self.maxBackends, "adoptSongRT needs loadSong first (E17 bug)"
        )
        // Silence the old song first (per-note Offs — release tails may ring
        // briefly under the new intro; never stuck notes, never All Sound Off).
        releaseAllSounding()
        flushApplySends()
        song = payload
        backends.setAll(newBackends)
        engines = newEngines
        tracker = newTracker
        trackerOverflowDiagnosed = false
        trackerUnseenDiagnosed = false
        lyricCount = payload.prepared.segments.count
        for i in 0..<lyricCount {
            lyricCursors[i] = 0
        }
        for b in 0..<sendBuffers.count {
            sendBuffers[b].removeAll(keepingCapacity: true)
        }
        segPos = 0
        eventIndex = 0
        songNow = 0
        loopRound = 0
        fading = false
        tailActive = false
        tailLowFrames = 0
        tailTotalFrames = 0
        songEnded = false
        awaitingPacing = false
        pendingFold = false
        firmwareCursor = -1
        heldCount = 0
        sostCount = 0
        pausedSnapshot = false
        framesSinceTelemetry = 0
        cacheSegment()
    }
    /// §7.4 synth swap (MIDIPlayerEngine-RT, at a block start): drains to the old backends,
    /// then swaps refs. MIDIPlayerEngine retains the old backends (no RT dealloc) and
    /// silences them directly; the tracker is cleared (fresh synth, new Offs
    /// would orphan — draining first avoids that).
    public func adoptBackends(
        _ newBackends: [any MIDISinkBackend], engines newEngines: [CompatEngine]? = nil
    ) {
        precondition(newBackends.count <= Self.maxBackends, "E13 supports ≤ 4 backends")
        if let newEngines {
            precondition(
                newBackends.count == newEngines.count, "backends/engines misaligned (E19 bug)"
            )
        }
        releaseAllSounding()
        flushApplySends()
        backends.setAll(newBackends)
        // nil engines (AudioEngine's release/acquire null-swaps): refs change, state
        // stays — the synth swap is transparent to compat accounting.
        if let newEngines {
            engines = newEngines
        }
    }

    /// Control-side only, after pause and while the render callback is excluded.
    package func detachStoppedSong() {
        backends.setAll([])
        engines = []
        tracker = nil
        song = nil
        heldCount = 0
        pausedSnapshot = false
        pendingFold = false
        firmwareCursor = -1
        awaitingPacing = false
    }

    /// Route change (MIDIPlayerEngine-RT, at a block start): drains under the old keys,
    /// then adopts the rescanned tracker MIDIPlayerEngine computed control-side.
    public func adoptTracker(_ newTracker: ActiveNoteTracker) {
        releaseAllSounding()
        flushApplySends()
        tracker = newTracker
        trackerOverflowDiagnosed = false
        trackerUnseenDiagnosed = false
    }

    /// Replace the control-side table wholesale: mutating a shared row here
    /// would copy its storage on the render thread.
    public func adoptSegmentStandards(_ standards: [[DestPortStandard]]) {
        song?.perSegmentStandards = standards
    }

    /// Loop-data change (at a block start): adopts rebuilt loop-start
    /// applies + pacing flags (the facade recomputes after backend or
    /// standard changes; the walk reads them at the next fold). Also syncs
    /// the setup-preloaded flag (post-handoff the device holds setup —
    /// see the tick-0 skip contract on `ScheduledEvent.isPreloadedSetupSysEx`).
    public func adoptLoopData(
        applies: [[LoopApply]], needsPacing: [Bool], setupSysExPreloaded: Bool
    ) {
        firmwareCursor = -1
        song?.loopApplies = applies
        song?.loopNeedsPacing = needsPacing
        song?.setupSysExPreloaded = setupSysExPreloaded
    }
    // MARK: - Block-start applies (RT; MIDIPlayerEngine calls before advance)

    /// Seek (engines adopted wholesale; drains + sends the chase application
    /// immediately at offset 0). Clears loop/fade/tail/pacing: the target is
    /// a fresh start, and a stale pacing resume after this is a safe no-op.
    public func applySeek(_ package: SeekPackage) {
        releaseAllSounding()
        flushApplySends()
        // Plain assignment is allocation-free here: MIDIPlayerEngine moved the only copies
        // through its channel and drops them after this call (documented MIDIPlayerEngine
        // contract — it also clears the consumed channel slot for uniqueness).
        engines = package.engines
        for b in 0..<min(backends.count, package.applies.count) {
            for call in package.applies[b].calls {
                executeCall(backend: b, call: call)
            }
            for cev in package.applies[b].events {
                sendBuffers[b].append(
                    TimedBackendEvent(
                        sampleOffset: 0, port: cev.port, channel: cev.channel, event: cev.event
                    )
                )
            }
            // Fresh SC seeks run on the null slot and already have the wire
            // history. Only rollback chases a still-attached firmware device:
            // release parked its pedals, but left all other settings intact.
            if b < engines.count, backends[b].capabilities.contains(.firmwareSysEx) {
                for p in 0..<engines[b].portCount {
                    for c: UInt8 in 0..<16 where !isMuted(sourcePort: UInt8(p), sourceChannel: c) {
                        restorePedals(backend: b, port: UInt8(p), channel: c)
                    }
                }
            }
            // Pacing diffs begin on RT (ordered with the chase application,
            // never raced from control-side): the target rides in the package.
            if b < package.pacingRestores.count,
                let pacing = backends.pacing(b)
            {
                let plan = package.pacingRestores[b]
                pacing.beginSeekRestore(
                    writes: plan?.writes ?? [], chaseShorts: plan?.chaseShorts ?? [])
            }
        }
        flushApplySends()
        segPos = package.segment
        eventIndex = package.eventIndex
        songNow = package.songSeconds
        loopRound = 0
        fading = false
        tailActive = false
        tailLowFrames = 0
        tailTotalFrames = 0
        songEnded = false
        awaitingPacing = false
        pendingFold = false
        firmwareCursor = -1
        if package.segment < lyricCount {
            lyricCursors[package.segment] = firstLyricIndex(
                segPos: package.segment, tick: package.tick
            )
        }
        cacheSegment()
    }

    /// Global transpose (±semitones, melodic only): sounding notes are cut
    /// (their late Offs consume silently); records persist so future Offs
    /// stay paired. Pedals untouched.
    public func applyTranspose(_ semitones: Int8) {
        drainTracker(prefix: 0, mask: 0)
        flushHeldAll()
        sostCount = 0
        flushApplySends()
        transpose = semitones
    }

    /// Per-source-channel mute. MIDIPlayerEngine resolves the destination (it owns the
    /// router); muting parks pedals + cuts sounding, unmuting restores CompatEngine's
    /// logical pedal values. Acts only on effective flips (solo-aware).
    public func applyMute(
        sourcePort: UInt8, sourceChannel: UInt8,
        destBackend: Int, destPort: UInt8, destChannel: UInt8,
        muted: Bool
    ) {
        let before = isMuted(sourcePort: sourcePort, sourceChannel: sourceChannel)
        setBit(&muteBits, sourcePort: sourcePort, sourceChannel: sourceChannel, muted: muted)
        let after = isMuted(sourcePort: sourcePort, sourceChannel: sourceChannel)
        guard before != after else { return }
        guard let tracker, destBackend < backends.count, destBackend < engines.count else { return }
        _ = tracker
        if after {
            parkPedals(backend: destBackend, port: destPort, channel: destChannel)
            let prefix =
                UInt32(destBackend) << 24 | UInt32(destPort) << 16
                | UInt32(destChannel) << 8
            drainTracker(prefix: prefix, mask: 0xFFFF_FF00)
            flushHeldWhere { $0 & 0xFFFF_FF00 == prefix }
            clearSostWhere { $0 & 0xFFFF_FF00 == prefix }
            flushApplySends()
        } else {
            restorePedals(backend: destBackend, port: destPort, channel: destChannel)
            flushApplySends()
        }
    }

    /// Solo (same mechanics as mute; effective mute = solo-aware).
    /// Solo flips affect every channel: 0→1 newly mutes all non-soloed
    /// sources (their sounding notes must cut, or their late Offs consume
    /// silently and stick forever), 1→0 newly unmutes them (pedals restore).
    /// Only the 0↔1 transitions fan out; add/remove while soloed only flips
    /// the toggled channel itself. `router` is MIDIPlayerEngine's current table (AudioEngine owns
    /// it at command time); the toggled channel uses its resolved `dest*`
    /// directly, others resolve via `router`.
    public func applySolo(
        sourcePort: UInt8, sourceChannel: UInt8,
        destBackend: Int, destPort: UInt8, destChannel: UInt8,
        soloed: Bool,
        router: PortRouting
    ) {
        guard sourcePort < 128 else { return }
        let oldCount = soloCount
        let oldSoloBit = testBit(soloBits, sourcePort: sourcePort, sourceChannel: sourceChannel)
        setBit(&soloBits, sourcePort: sourcePort, sourceChannel: sourceChannel, muted: soloed)
        if soloed && !oldSoloBit {
            soloCount += 1
        } else if !soloed && oldSoloBit {
            soloCount -= 1
        }
        let newCount = soloCount
        guard tracker != nil else { return }
        let toggledCh = sourceChannel & 0x0F
        // Fast path: membership change while solo stays active only flips
        // the toggled channel; keep the original single-dest behavior.
        if oldCount > 0 && newCount > 0 {
            let soloNew = testBit(
                soloBits, sourcePort: sourcePort, sourceChannel: sourceChannel)
            let oldMuted = !oldSoloBit
            let newMuted = !soloNew
            guard oldMuted != newMuted else { return }
            guard destBackend < backends.count, destBackend < engines.count else { return }
            if newMuted {
                parkPedals(backend: destBackend, port: destPort, channel: destChannel)
                let prefix =
                    UInt32(destBackend) << 24 | UInt32(destPort) << 16
                    | UInt32(destChannel) << 8
                drainTracker(prefix: prefix, mask: 0xFFFF_FF00)
                flushHeldWhere { $0 & 0xFFFF_FF00 == prefix }
                clearSostWhere { $0 & 0xFFFF_FF00 == prefix }
                flushApplySends()
            } else {
                restorePedals(backend: destBackend, port: destPort, channel: destChannel)
                flushApplySends()
            }
            return
        }
        // 0↔1 transition: every source channel may flip. The toggled
        // channel uses its resolved dest; all others resolve via router.
        for sp in 0..<128 {
            let sport = UInt8(sp)
            for ch in 0..<16 {
                let sch = UInt8(ch)
                let isToggled = sport == sourcePort && ch == Int(toggledCh)
                let soloOld: Bool
                let soloNew: Bool
                if isToggled {
                    soloOld = oldSoloBit
                    soloNew = testBit(
                        soloBits, sourcePort: sport, sourceChannel: sch)
                } else {
                    let b = testBit(soloBits, sourcePort: sport, sourceChannel: sch)
                    soloOld = b
                    soloNew = b
                }
                let mute = testBit(muteBits, sourcePort: sport, sourceChannel: sch)
                let oldMuted = oldCount > 0 ? !soloOld : mute
                let newMuted = newCount > 0 ? !soloNew : mute
                if oldMuted == newMuted { continue }
                if isToggled {
                    guard destBackend < backends.count, destBackend < engines.count else {
                        continue
                    }
                    if newMuted {
                        parkPedals(backend: destBackend, port: destPort, channel: destChannel)
                        let prefix =
                            UInt32(destBackend) << 24 | UInt32(destPort) << 16
                            | UInt32(destChannel) << 8
                        drainTracker(prefix: prefix, mask: 0xFFFF_FF00)
                        flushHeldWhere { $0 & 0xFFFF_FF00 == prefix }
                        clearSostWhere { $0 & 0xFFFF_FF00 == prefix }
                    } else {
                        restorePedals(backend: destBackend, port: destPort, channel: destChannel)
                    }
                } else {
                    guard let dest = router[sport, sch] else { continue }
                    let b = Int(dest.backend)
                    guard b < backends.count, b < engines.count else { continue }
                    if newMuted {
                        parkPedals(backend: b, port: dest.port, channel: dest.channel)
                        let prefix =
                            UInt32(b) << 24 | UInt32(dest.port) << 16
                            | UInt32(dest.channel) << 8
                        drainTracker(prefix: prefix, mask: 0xFFFF_FF00)
                        flushHeldWhere { $0 & 0xFFFF_FF00 == prefix }
                        clearSostWhere { $0 & 0xFFFF_FF00 == prefix }
                    } else {
                        restorePedals(backend: b, port: dest.port, channel: dest.channel)
                    }
                }
            }
        }
        flushApplySends()
    }

    /// Tempo scale (continuous; takes effect next block, no cuts). Non-finite
    /// or non-positive values are ignored (MIDIPlayerEngine validates; this is the floor).
    public func applyTempoScale(_ scale: Double) {
        guard scale.isFinite, scale > 0 else { return }
        tempoScale = scale
    }

    /// Loop mode switch: fresh round count, any fade snaps off (user-initiated;
    /// a mid-fade switch pops for one block — documented, acceptable).
    public func applyLoopMode(_ mode: LoopMode) {
        if case .count(let n, _) = mode, n < 1 {
            loopMode = .off
        } else {
            loopMode = mode
        }
        loopRound = 0
        fading = false
    }

    /// Pause entry (AudioEngine-RT, §7.4): parks pedals and cuts everything sounding
    /// (the backends keep rendering so release tails ring), but REMEMBERS the
    /// cut notes — sounding records (`paused`) and pedal-held entries
    /// (`suspended`) — so `resumePlayback` can re-strike them. Does NOT stop
    /// advancing (AudioEngine stops calling advance; tails ring via direct renders).
    /// Repeated calls (stop = pause + seek, unload) are idempotent.
    public func pausePlayback() {
        for b in 0..<min(backends.count, engines.count) {
            for p in 0..<engines[b].portCount {
                for c in 0..<16 {
                    parkPedals(backend: b, port: UInt8(p), channel: UInt8(c))
                }
            }
        }
        tracker?.pauseSounding { [self] packed, pitch in
            appendOff(packed: packed, pitch: pitch)
        }
        for i in 0..<heldCount where !heldBuf[i].suspended {
            let entry = heldBuf[i]
            if entry.sendOffOnRelease { appendOff(packed: entry.packed, pitch: entry.pitch) }
            heldBuf[i].suspended = true
        }
        // sostBuf survives: its membership is packed-key FIFO state and the
        // snapshot is still valid when the pedal is restored on resume.
        pausedSnapshot = true
        flushApplySends()
    }

    /// Pause exit (AudioEngine-RT, §7.4): re-strikes the notes the pause cut (still
    /// held keys, then pedal-held tails), then restores CompatEngine's logical pedal
    /// values. Chasing means chords, pitch bend and CC state are untouched —
    /// only the cut notes' note-ons are re-sent, at their original velocity.
    /// No-op unless a pause snapshot exists (seek, mute, transpose, song
    /// swap and loop clear it, so nothing stale is ever chased).
    public func resumePlayback() {
        guard pausedSnapshot else { return }
        pausedSnapshot = false
        tracker?.resumePaused { [self] packed, pitch, velocity in
            appendOn(packed: packed, pitch: pitch, velocity: velocity)
        }
        var i = 0
        while i < heldCount {
            guard heldBuf[i].suspended else {
                i += 1
                continue
            }
            if heldBuf[i].velocity == 0 {
                // One-shot (percussion): nothing to bring back.
                heldCount -= 1
                heldBuf[i] = heldBuf[heldCount]
                continue
            }
            heldBuf[i].suspended = false
            appendOn(
                packed: heldBuf[i].packed, pitch: heldBuf[i].pitch,
                velocity: heldBuf[i].velocity)
            i += 1
        }
        for b in 0..<min(backends.count, engines.count) {
            for p in 0..<engines[b].portCount {
                for c in 0..<16 {
                    restorePedals(backend: b, port: UInt8(p), channel: UInt8(c))
                }
            }
        }
        // Native-pedal synths (MT-32): the Off went out before the pause and
        // the synth's own pedal held the tail. Pedal is back, so re-strike
        // and release in that order to rebuild the held voice.
        for i in 0..<heldCount where !heldBuf[i].sendOffOnRelease {
            appendOff(packed: heldBuf[i].packed, pitch: heldBuf[i].pitch)
        }
        flushApplySends()
    }

    private func appendOn(packed: UInt32, pitch: UInt8, velocity: UInt8) {
        let b = Int(packed >> 24)
        guard b < sendBuffers.count, b < backends.count else { return }
        sendBuffers[b].append(
            TimedBackendEvent(
                sampleOffset: 0, port: UInt8((packed >> 16) & 0xFF),
                channel: UInt8((packed >> 8) & 0xFF),
                event: .noteOn(note: pitch, velocity: velocity)
            )
        )
    }

    private func appendOff(packed: UInt32, pitch: UInt8) {
        let b = Int(packed >> 24)
        guard b < sendBuffers.count, b < backends.count else { return }
        sendBuffers[b].append(
            TimedBackendEvent(
                sampleOffset: 0, port: UInt8((packed >> 16) & 0xFF),
                channel: UInt8((packed >> 8) & 0xFF),
                event: .noteOff(note: pitch, velocity: 64)
            )
        )
    }

    /// Performs the fold deferred by a pacing freeze (MIDIPlayerEngine-RT, pre-advance).
    /// Stale resumes (after a seek cleared the freeze, or carrying an older
    /// `expectedFreezeID` after a newer fold began) are safe no-ops.
    public func resumeFromPacing(expectedFreezeID: UInt64? = nil) {
        guard awaitingPacing, pendingFold else { return }
        if let expectedFreezeID, expectedFreezeID != pacingFreezeID { return }
        awaitingPacing = false
        pendingFold = false
        firmwareCursor = -1
        hardBoundaryCount &+= 1
        performFold(clean: false)
        flushApplySends()
    }

    // MARK: - Advance

    /// Renders one window: consumes `[startFrame, endFrame)` from the clock,
    /// schedules due events at sample offsets, and renders audio through
    /// `renderBlock(frames, fadeStart, fadeEnd) -> rmsDbFS`.
    ///
    /// Right-edge rule: an event exactly at the window end belongs to the next
    /// window (offset 0, exactly once) — comparisons are strict.
    public func advance(
        frameCount: Int,
        clock: PlaybackClock,
        router: PortRouting,
        renderBlock: (_ frames: Int, _ fadeStart: Float, _ fadeEnd: Float) -> Float
    ) -> TransportUpdate {
        guard let song, !song.prepared.segments.isEmpty, segPos < song.prepared.segments.count,
            !backends.isEmpty, tracker != nil
        else {
            // Idle (MIDIPlayerEngine never calls here, but be safe): consume + ring through.
            if frameCount > 0 {
                let window = clock.nextWindow(frameCount: frameCount)
                outputAbs = window.upperBound
                _ = renderBlock(frameCount, 1, 1)
            }
            return TransportUpdate(
                position: SongPosition(segment: 0, tick: 0, songSeconds: 0),
                reachedEnd: false, didLoop: false, awaitingPacing: false
            )
        }
        guard frameCount > 0 else {
            // No-op call reports current truth (sticky end included).
            return makeUpdate(song: song, reachedEnd: songEnded, didLoop: false)
        }
        if songEnded {
            // Sticky ended (P0): keep reporting reachedEnd until an explicit
            // seek/load/reset clears songEnded — a 30 Hz poller must never
            // miss the end to a next-block overwrite. Silence either way.
            let window = clock.nextWindow(frameCount: frameCount)
            outputAbs = window.upperBound
            _ = renderBlock(frameCount, 0, 0)
            return makeUpdate(song: song, reachedEnd: true, didLoop: false)
        }
        let window = clock.nextWindow(frameCount: frameCount)
        let w0 = window.lowerBound
        outputAbs = window.upperBound
        // Hardware path: resolved once per window (existential check,
        // zero-alloc); nil for audio/offline clocks → plain send fallback.
        let hostClock = clock as? HostTimeClock
        let scale = tempoScale
        let rate = clock.sampleRate
        let fps = rate / scale
        let spf = scale / rate
        let totalSeconds = song.prepared.totalSeconds
        let n = frameCount

        // Output offset of song-time `sec`, clamped to never run behind the
        // walk. The 1e-6 nudge (far below half a frame) rescues exact-integer
        // instants (the +1 rule's o+1, window-edge events) from flooring across
        // on float error; true fractional offsets keep flooring.
        func offsetOf(_ sec: Double, o: Int) -> Int {
            let walkBase = songNow - Double(o) * spf
            return max(o, Int((sec - walkBase) * fps + 1e-6))
        }

        func secOf(_ tick: UInt32) -> Double {
            let seg = song.prepared.segments[segPos]
            return seg.startSeconds + seg.tempoMap.tickToSongSeconds(tick)
        }

        func gain(at absFrame: Int64) -> Float {
            guard fading, fadeTotalFrames > 0 else { return 1 }
            let t = 1 - Double(absFrame - fadeStartAbs) / Double(fadeTotalFrames)
            return Float(max(0, min(1, t)))
        }

        // Renders [from, to): executes pending sends, renders audio, advances
        // song time (frozen while pacing), delivers lyrics, checks the tail,
        // and sweeps telemetry. May set songEnded (tail completion).
        func flush(from: Int, to: Int, restoring: Bool = false) {
            for b in 0..<backends.count {
                if !sendBuffers[b].isEmpty {
                    if let hw = backends.hardware(b),
                        let htc = hostClock
                    {
                        // Scheduled: the sub-block cut frame carries the time
                        // (all sends in it share offset 0 — §7.2 restarts).
                        let hostTime = htc.hostTime(
                            forOutputFrame: w0 + Int64(from)
                        )
                        sendBuffers[b].withUnsafeBufferPointer {
                            hw.sendScheduled($0, hostTime: hostTime)
                        }
                    } else {
                        sendBuffers[b].withUnsafeBufferPointer { backends[b].send($0) }
                    }
                    sendBuffers[b].removeAll(keepingCapacity: true)
                }
            }
            let frames = to - from
            guard frames > 0 else { return }
            let segment = song.prepared.segments[segPos]
            let timing = segment.tempoMap.effectTiming(
                at: songNow - segment.startSeconds + spf * 0.999999, scale: scale)
            for b in 0..<backends.count { backends[b].setEffectBeat(timing.beat) }
            if !tailActive, backends.count > 0, let clock = backends.primarySongClock {
                clock.controls(
                    muted: soloCount > 0 ? ~soloBits[0] : muteBits[0], transpose: transpose)
                clock.synchronize(seconds: songNow, secondsPerFrame: spf)
            }
            let rms = renderBlock(frames, gain(at: w0 + Int64(from)), gain(at: w0 + Int64(to)))
            if !awaitingPacing && !restoring {
                songNow = min(songNow + Double(frames) * spf, totalSeconds)
                deliverLyrics(
                    song: song, upToTick: interpTick(song: song), segPos: segPos
                )
            }
            if tailActive, !awaitingPacing {
                var pacingPending = false
                for b in 0..<backends.count {
                    if let pacing = backends.pacing(b),
                        !pacing.isDrained
                    {
                        pacingPending = true
                        break
                    }
                }
                if rms < -72, !pacingPending {
                    tailLowFrames += Int64(frames)
                } else {
                    tailLowFrames = 0
                }
                tailTotalFrames += Int64(frames)
                // Perceptual thresholds (unlike fade, exactness is inaudible,
                // so completion may overshoot within one sub-block).
                if Double(tailLowFrames) >= 0.15 * rate
                    || Double(tailTotalFrames) >= 4 * rate
                {
                    songEnded = true
                }
            }
            // At most one sweep per flush (big windows would duplicate content);
            // the remainder carries so the long-run cadence stays exact.
            framesSinceTelemetry += Int64(frames)
            if framesSinceTelemetry >= Self.telemetryInterval {
                sweepTelemetry()
                framesSinceTelemetry -= Self.telemetryInterval
            }
        }

        /// Whether the loop-end instant competes in the walk (fold OR fade-start;
        /// through-modes and faded postludes never compete). Fold-modes preempt
        /// by offset, so post-loopEnd positions are unreachable except via seek
        /// (seeking into a postlude under infinite folds back at once — the
        /// "infinite = body forever" invariant, preserved).
        func loopCandidateActive() -> Bool {
            // Tail never folds: once the last EOT is processed the ending is
            // committed (even across loop-mode switches mid-tail).
            guard cachedLoopUsable, !tailActive else { return false }
            switch loopMode {
            case .off:
                return false
            case .infinite:
                return true
            case .count(let nn, let fade):
                if fading {
                    // Refolds continue through a postlude-less fade; a faded
                    // postlude plays out.
                    return !cachedHasPostlude
                }
                if loopRound + 1 < nn {
                    return true
                }
                // Last round's end: fades need handling (fade-start, never a
                // fold); fade 0 passes through (EOT transition or postlude).
                return fade > 0
            }
        }

        if awaitingPacing {
            // Frozen for MT-32 digest: ring through, consume nothing.
            flush(from: 0, to: n)
            return makeUpdate(
                song: song, reachedEnd: false, didLoop: false, muteFromFrame: 0
            )
        }

        var o = 0
        var didLoop = false
        var reachedEnd = false

        walk: while o < n {
            // The Sound Canvas has a finite serial input queue. Clock its
            // precomputed loop edits through the normal render callback instead
            // of dumping a whole chase into the first note of the next round.
            // Automatic SC is always the sole backend. Never borrow another
            // backend's event list during handoff.
            if firmwareCursor >= 0 {
                guard segPos < song.loopApplies.count, let plan = song.loopApplies[segPos].first,
                      backends[0].capabilities.contains(.firmwareSysEx) else {
                    firmwareCursor = -1
                    continue walk
                }
                if firmwareWait < 0 {
                    flushApplySends() // parked pedals and note-offs precede the reset
                    backends[0].resetFirmwareForLoop()
                    firmwareWait = Int((rate * 0.21).rounded(.up))
                }
                if firmwareWait == 0 {
                    guard firmwareCursor < plan.firmwareRestore.count else {
                        firmwareCursor = -1
                        continue walk
                    }
                    let edit = plan.firmwareRestore[firmwareCursor]
                    firmwareCursor += 1
                    sendBuffers[0].append(TimedBackendEvent(sampleOffset: 0, port: edit.port,
                                                           channel: edit.channel, event: edit.event))
                    let seconds: Double
                    if case .sysEx(let packet) = edit.event {
                        seconds = Double(packet.slice.length) / 3125 + backends[0].firmwareSettleSeconds(for: packet)
                    } else {
                        seconds = 3.0 / 3125
                    }
                    firmwareWait = max(1, Int((rate * seconds).rounded(.up)))
                }
                let untilEnd = fading ? max(0, Int(fadeStartAbs + fadeTotalFrames - w0) - o) : Int.max
                let step = min(n - o, firmwareWait, untilEnd)
                if step == untilEnd {
                    if step > 0 { flush(from: o, to: o + step, restoring: true); o += step }
                    firmwareCursor = -1
                    songEnded = true
                    hardBoundaryCount &+= 1
                    reachedEnd = true
                    break walk
                }
                flush(from: o, to: o + step, restoring: true)
                firmwareWait -= step
                o += step
                continue walk
            }
            let stream = song.streams[segPos]
            // Candidates; ties break fade > fold > event > EOT (truncate wins,
            // fold preempts endpoint-tick events, EOT events dispatch first).
            var target = n
            var kind = 3  // 0 fade, 1 fold, 2 event, 3 windowEnd/EOT marker
            var isEot = false
            if eventIndex >= stream.count {
                // Exhausted: EOT fires once (tailActive gates the refire — a
                // tailed-out cursor offers no candidates at all).
                if !tailActive {
                    let eotOff = offsetOf(cachedEotSec, o: o)
                    if eotOff < target {
                        target = eotOff
                        isEot = true
                    }
                }
            } else {
                let evOff = offsetOf(secOf(stream[eventIndex].tick), o: o)
                if evOff < target {
                    target = evOff
                    kind = 2
                }
            }
            if loopCandidateActive() {
                let loopOff = offsetOf(cachedLoopEndSec, o: o)
                if loopOff <= target {
                    target = loopOff
                    kind = 1
                    isEot = false
                }
            }
            if fading {
                let fadeOff = max(o, Int(fadeStartAbs + fadeTotalFrames - w0))
                if fadeOff <= target {
                    target = fadeOff
                    kind = 0
                    isEot = false
                }
            }
            // Tempo metadata can fall between two scheduled MIDI messages.
            let segment = song.prepared.segments[segPos]
            if !tailActive,
                let next = segment.tempoMap.effectTiming(
                    at: songNow - segment.startSeconds + spf * 0.999999, scale: scale
                ).next
            {
                let cut = offsetOf(segment.startSeconds + next, o: o)
                if cut > o && cut < target {
                    flush(from: o, to: cut)
                    o = cut
                    continue walk
                }
            }
            if target > o {
                flush(from: o, to: target)
                o = target
            }
            if songEnded {
                reachedEnd = true
                break walk
            }
            if isEot {
                doSegmentEnd(song: song, spf: spf)
            } else if kind == 0 {
                // Fade completion ends the song immediately (both postlude and
                // postlude-less fades truncate; MIDIPlayerEngine silences backends on ended).
                songEnded = true
                hardBoundaryCount &+= 1
                reachedEnd = true
                break walk
            } else if kind == 1 {
                if doLoopEnd(song: song, w0: w0, o: o, rate: rate) {
                    didLoop = true
                } else if awaitingPacing {
                    // Froze for pacing: ring through the rest, consume nothing.
                    flush(from: o, to: n)
                    return makeUpdate(
                        song: song, reachedEnd: false, didLoop: didLoop,
                        muteFromFrame: o
                    )
                }
            } else if kind == 2 {
                dispatchHead(song: song, router: router)
            } else {
                break walk  // target == n == o: window consumed
            }
        }
        if songEnded, o < n {
            // Ended mid-window (fade or tail): the committed remainder renders
            // as silence.
            _ = renderBlock(n - o, 0, 0)
        }
        return makeUpdate(song: song, reachedEnd: reachedEnd, didLoop: didLoop)
    }

    // MARK: - Walk pieces (advance calls; all RT-safe)

    /// Dispatches the head event (routes live, rewrites to destination ports,
    /// processes through CompatEngine, filters notes). Dropped ports are silent (MIDIPlayerEngine
    /// diagnosed the policy at load).
    private func dispatchHead(song: SequencerSong, router: PortRouting) {
        let stream = song.streams[segPos]
        guard eventIndex < stream.count else { return }
        let sev = stream[eventIndex]
        // Separate MIDI ticks may quantize to one output frame. ymfmidi
        // clears its same-tick retrigger guard between them, even without PCM.
        if eventIndex > 0, stream[eventIndex - 1].tick != sev.tick {
            for b in 0..<backends.count
            where !sendBuffers[b].isEmpty && backends[b].capabilities.contains(.ymfmidi) {
                sendBuffers[b].withUnsafeBufferPointer { backends[b].send($0) }
                sendBuffers[b].removeAll(keepingCapacity: true)
            }
        }
        eventIndex += 1
        switch sev.input {
        case .voice(let raw):
            guard let dest = router[raw.port, raw.channel] else { return }
            let b = Int(dest.backend)
            guard b < engines.count, b < backends.count else { return }
            let pre66 =
                engines[b].channelState(port: dest.port, channel: dest.channel)?
                .controllers[66] ?? 0
            let rewritten = RawMIDIEvent(
                tick: raw.tick, kind: raw.kind, channel: dest.channel, port: dest.port,
                data1: raw.data1, data2: raw.data2, payload: raw.payload
            )
            compatOutput.clear()
            engines[b].process(.voice(rewritten), into: &compatOutput)
            handleOutput(
                backend: b, output: compatOutput,
                srcPort: raw.port, srcChannel: raw.channel,
                sourceKey: raw.data1, pre66: pre66
            )
        case .sysEx(let port, let decoded, let handle):
            fanOutSysEx(
                srcPort: port, router: router, firmwarePacket: sev.firmwarePacket,
                driverPacket: sev.originalDriverDT1 ? handle : nil, syntheticReset: sev.syntheticReset,
                skipSetupSend: skipSetupSend(song: song, sev: sev)
            ) {
                .sysEx(port: $0, decoded: decoded, handle: handle)
            }
        case .sysExRaw(let port, let handle):
            fanOutSysEx(
                srcPort: port, router: router, firmwarePacket: sev.firmwarePacket,
                rawDriverDT1: sev.originalDriverDT1, skipSetupSend: skipSetupSend(song: song, sev: sev)
            ) {
                .sysExRaw(port: $0, handle: handle)
            }
        }
    }

    /// Tick-0 setup skip gate (K2TEST10_10): the event was marked at load
    /// and the live device already holds it — the compat process below still
    /// runs (assignment/LCD state), only the pacer send is withheld.
    private func skipSetupSend(song: SequencerSong, sev: ScheduledEvent) -> Bool {
        sev.isPreloadedSetupSysEx && song.setupSysExPreloaded
    }

    /// Port-level fan-out (§7.1.1): one SysEx per distinct destination.
    private func fanOutSysEx(
        srcPort: UInt8, router: PortRouting, firmwarePacket: SysExHandle?,
        driverPacket: SysExHandle? = nil, rawDriverDT1: Bool = false, syntheticReset: Bool = false, skipSetupSend: Bool,
        makeInput: (UInt8) -> CompatInput
    ) {
        var seen = InlineArray<16, UInt16>(repeating: 0xFFFF)
        var seenCount = 0
        for ch in 0..<16 {
            guard let dest = router[srcPort, UInt8(ch)] else { continue }
            let key = UInt16(dest.backend) << 8 | UInt16(dest.port)
            var found = false
            for i in 0..<seenCount where seen[i] == key {
                found = true
                break
            }
            if found { continue }
            if seenCount < 16 {
                seen[seenCount] = key
                seenCount += 1
            }
            let b = Int(dest.backend)
            guard b < engines.count, b < backends.count else { continue }
            compatOutput.clear()
            // Streams outlive a backend swap. Never clear a freshly paced MT-32
            // bank with the reset synthesized for the previous SoundFont backend.
            if syntheticReset, backends.pacing(b) != nil { continue }
            engines[b].process(makeInput(dest.port), into: &compatOutput)
            // Raw DT1 already travels via CompatOutput. Mirror its mode change
            // just like a decoded packet, without writing a second copy.
            if rawDriverDT1 || driverPacket != nil { engines[b].noteOriginalGS(port: dest.port) }
            if let driverPacket, backends[b].capabilities.contains(.ymfmidi) {
                sendBuffers[b].append(TimedBackendEvent(sampleOffset: 0, port: dest.port,
                    channel: 0, event: .sysEx(driverPacket)))
            }
            if backends[b].capabilities.contains(.firmwareSysEx) {
                // Preserve display and channel state, but never apply host DSP or emit
                // multiple packets for a single multi-parameter DT1.
                if let display = compatOutput.display { onDisplay(display) }
                if let packet = firmwarePacket {
                    sendBuffers[b].append(TimedBackendEvent(sampleOffset: 0, port: dest.port,
                        channel: 0, event: .sysEx(packet)))
                }
                continue
            }
            handleOutput(
                backend: b, output: compatOutput,
                srcPort: srcPort, srcChannel: UInt8(ch), sourceKey: 0, pre66: 0,
                dropSysExSend: skipSetupSend && backends.pacing(b) != nil
            )
        }
    }

    /// Executes one CompatEngine output: calls run immediately (file order preserved;
    /// the flush before this offset was the §6.2 cut), events are filtered.
    /// `dropSysExSend` withholds `.sysEx` writes (preloaded MT-32 setup —
    /// the compat state above already updated; the bytes stay off the wire).
    private func handleOutput(
        backend b: Int, output: CompatOutput,
        srcPort: UInt8, srcChannel: UInt8, sourceKey: UInt8, pre66: UInt8,
        dropSysExSend: Bool = false
    ) {
        for i in 0..<output.callCount {
            if let call = output.calls[i] {
                executeCall(backend: b, call: call)
            }
        }
        if let code = output.diagnostic {
            onDiagnostic(code, nil)
        }
        if let display = output.display {
            onDisplay(display)
        }
        let muted = isMuted(sourcePort: srcPort, sourceChannel: srcChannel)
        for i in 0..<output.eventCount {
            guard let cev = output.events[i] else { continue }
            switch cev.event {
            case .noteOn(let note, let velocity) where velocity > 0:
                emitNoteOn(
                    backend: b, destPort: cev.port, destChannel: cev.channel,
                    outputPitch: note, velocity: velocity,
                    sourceKey: sourceKey, muted: muted
                )
            case .noteOff(let note, let velocity), .noteOn(let note, let velocity):
                emitNoteOff(
                    backend: b, destPort: cev.port, destChannel: cev.channel,
                    outputPitch: note, velocity: velocity,
                    sourceKey: sourceKey, muted: muted
                )
            case .controlChange(121, _) where hasNativeSustainPedal(backend: b):
                // Firmware releases the pedal itself. Forget held notes so a
                // later pause/resume cannot replay them after the reset.
                releaseHeld(backend: b, port: cev.port, channel: cev.channel, sustain: true)
                if !muted {
                    sendBuffers[b].append(TimedBackendEvent(sampleOffset: 0, port: cev.port,
                        channel: cev.channel, event: cev.event))
                }
            case .controlChange(let controller, let value)
            where controller == 64 || controller == 66 || controller == 69:
                handlePedalCC(
                    backend: b, destPort: cev.port, destChannel: cev.channel,
                    controller: controller, value: value, muted: muted, pre66: pre66
                )
            default:
                if !muted {
                    if dropSysExSend, case .sysEx = cev.event { continue }
                    sendBuffers[b].append(
                        TimedBackendEvent(
                            sampleOffset: 0, port: cev.port, channel: cev.channel,
                            event: cev.event
                        )
                    )
                }
            }
        }
    }

    /// Loop-end arrival: fold, fade-start, or through (count(n) = n rounds =
    /// n-1 folds; the last round's end fades or passes through, never folds).
    /// Returns true when a fold was performed now.
    private func doLoopEnd(song: SequencerSong, w0: Int64, o: Int, rate: Double) -> Bool {
        let cleanFold = isProvenCleanFold(song: song)
        let needsPacing =
            !cleanFold && segPos < song.loopNeedsPacing.count && song.loopNeedsPacing[segPos]
        switch loopMode {
        case .off:
            return false  // unreachable (unarmed), defensive
        case .infinite:
            if needsPacing, beginFoldDiffs(song: song) {
                enterFoldPacingFreeze()
                return false
            }
            performFold(clean: cleanFold)
            return true
        case .count(let nn, let fade):
            // Already fading (candidacy guarantees postlude-less): refold.
            if fading {
                if needsPacing, beginFoldDiffs(song: song) {
                    enterFoldPacingFreeze()
                    return false
                }
                performFold(clean: cleanFold)
                return true
            }
            if loopRound + 1 < nn {
                if needsPacing, beginFoldDiffs(song: song) {
                    enterFoldPacingFreeze()
                    return false
                }
                performFold(clean: cleanFold)
                return true
            }
            if fade > 0 {
                fading = true
                fadeStartAbs = w0 + Int64(o)
                fadeTotalFrames = max(1, Int64((fade * rate).rounded()))
            }
            // fade == 0: straight through (cursor passes; position disarms).
            return false
        }
    }

    private func enterFoldPacingFreeze() {
        pacingFreezeID &+= 1
        if pacingFreezeID == 0 { pacingFreezeID = 1 }
        awaitingPacing = true
        pendingFold = true
        hardBoundaryCount &+= 1
    }

    /// True when this segment's fold was proven clean at load time and
    /// the live device agrees: every pacing backend carries the proof, its
    /// pacer/diff are idle (nothing in flight for the plain shorts to race),
    /// and the tick-0 setup bytes the proof relies on are still preloaded.
    /// Any doubt returns false, which runs the original reset + diff + chase
    /// + freeze path unchanged. RT-safe (reads only).
    private func isProvenCleanFold(song: SequencerSong) -> Bool {
        guard segPos < song.loopApplies.count else { return false }
        let applies = song.loopApplies[segPos]
        var sawPacing = false
        for b in 0..<min(backends.count, applies.count) {
            guard let pacing = backends.pacing(b) else { continue }
            sawPacing = true
            guard let plan = applies[b].pacingRestore, plan.isCleanFold,
                !plan.cleanNeedsPreload || song.setupSysExPreloaded,
                !pacing.isDiffActive, pacing.pacingPendingCount == 0
            else { return false }
        }
        return sawPacing
    }

    /// Begins the loop-start pacing diff on every pacing backend (RT, at
    /// the freeze instant — queued before the facade's drain wait, so
    /// resume ordering is correct by construction). Returns whether any
    /// backend needs the freeze (clean folds skip it: no pause, no mute,
    /// immediate foldback).
    private func beginFoldDiffs(song: SequencerSong) -> Bool {
        guard segPos < song.loopApplies.count else { return false }
        let applies = song.loopApplies[segPos]
        var freeze = false
        for b in 0..<min(backends.count, applies.count) {
            if let pacing = backends.pacing(b) {
                let plan = applies[b].pacingRestore
                freeze =
                    pacing.beginFold(
                        writes: plan?.writes ?? [], chaseShorts: plan?.chaseShorts ?? [])
                    || freeze
            }
        }
        return freeze
    }

    /// Segment exhaustion at the EOT instant: drains leftover lyrics, releases
    /// all sounding, then tails (last segment) or transitions (+1-frame rule).
    private func doSegmentEnd(song: SequencerSong, spf: Double) {
        deliverLyrics(song: song, upToTick: .max, segPos: segPos)
        releaseAllSounding()
        if segPos + 1 >= song.prepared.segments.count {
            tailActive = true
            tailLowFrames = 0
            tailTotalFrames = 0
        } else {
            hardBoundaryCount &+= 1
            segPos += 1
            eventIndex = 0
            loopRound = 0
            fading = false
            // Type 2 per-segment standards: the new segment's initial
            // standards take effect exactly here, through the same reset core
            // as event-stream resets (calls now, setup events join the pending
            // sends for the boundary flush — port setup is never muted).
            // Locked (override) ports keep their lock.
            if segPos < song.perSegmentStandards.count {
                for entry in song.perSegmentStandards[segPos] {
                    let b = Int(entry.backend)
                    guard b < engines.count, b < backends.count else { continue }
                    let standard =
                        engines[b].portState(port: entry.port)?.lockedStandard
                        ?? entry.standard
                    compatOutput.clear()
                    engines[b].reset(
                        port: entry.port, standard: standard, into: &compatOutput
                    )
                    applySegmentReset(backend: b, output: compatOutput)
                }
            }
            // +1-frame rule: tick 0 of the next segment renders one output
            // frame after the EOT instant. Snapping songNow (rather than a
            // local rebase) carries the rule across window edges.
            songNow = song.prepared.segments[segPos].startSeconds - spf
            if segPos < lyricCount {
                lyricCursors[segPos] = 0
            }
            cacheSegment()
        }
    }

    /// Executes one segment-switch reset output: calls run now, setup
    /// events join the pending sends unmuted (never muted — port setup is
    /// not music; mute state addresses source channels, not this).
    private func applySegmentReset(backend b: Int, output: CompatOutput) {
        for i in 0..<output.callCount {
            if let call = output.calls[i] {
                executeCall(backend: b, call: call)
            }
        }
        guard b < sendBuffers.count else { return }
        for i in 0..<output.eventCount {
            guard let cev = output.events[i] else { continue }
            sendBuffers[b].append(
                TimedBackendEvent(
                    sampleOffset: 0, port: cev.port, channel: cev.channel,
                    event: cev.event
                )
            )
        }
    }

    // MARK: - Notes / pedals

    private func packedKey(backend: Int, port: UInt8, channel: UInt8, sourceKey: UInt8) -> UInt32 {
        UInt32(backend) << 24 | UInt32(port) << 16 | UInt32(channel) << 8 | UInt32(sourceKey)
    }

    private func emitNoteOn(
        backend b: Int, destPort: UInt8, destChannel: UInt8,
        outputPitch: UInt8, velocity: UInt8, sourceKey: UInt8, muted: Bool
    ) {
        let packed = packedKey(
            backend: b, port: destPort, channel: destChannel, sourceKey: sourceKey
        )
        func record(
            _ packed: UInt32, _ sentPitch: Int8, mappedDrum: Bool = false, velocity: UInt8 = 0
        ) {
            switch tracker?.noteOn(
                packed: packed, sentPitch: sentPitch, mappedDrum: mappedDrum,
                velocity: velocity)
            {
            case .overflowEvictedOldest:
                if !trackerOverflowDiagnosed {
                    trackerOverflowDiagnosed = true
                    onDiagnostic(.noteTrackerOverflow, nil)
                }
            case .unseenKeyDropped:
                if !trackerUnseenDiagnosed {
                    trackerUnseenDiagnosed = true
                    onDiagnostic(.noteTrackerUnseenKey, nil)
                }
            case .recorded, nil:
                break
            }
        }

        guard !muted else {
            record(packed, -1)
            return
        }
        let drum =
            engines[b].channelState(port: destPort, channel: destChannel)?.isPercussion ?? false
        let mapped =
            drum
            ? engines[b].generalUserDrumKey(
                port: destPort, channel: destChannel, note: outputPitch) : nil
        let pitched = drum ? Int(mapped ?? outputPitch) : Int(outputPitch) + Int(transpose)
        guard pitched >= 0, pitched <= 127 else {
            // Transposed out of range: consume the slot, send nothing (§6.5).
            record(packed, -1)
            return
        }
        // Percussion is one-shot (velocity 0 = never re-struck after a pause).
        record(packed, Int8(pitched), mappedDrum: mapped != nil, velocity: drum ? 0 : velocity)
        var timed = TimedBackendEvent(
            sampleOffset: 0, port: destPort, channel: destChannel,
            event: .noteOn(note: UInt8(pitched), velocity: velocity)
        )
        if let mapped, mapped != sourceKey { timed.sourceDrumKey = sourceKey }
        sendBuffers[b].append(timed)
    }

    /// Backends declaring `nativeSustainPedal` handle CC64 (Hold Pedal)
    /// natively (sustain-held notes stay held in the synth, with the
    /// synth's own voice-stealing priority) and ignore CC66/CC69.
    private func hasNativeSustainPedal(backend b: Int) -> Bool {
        b < backends.count && backends[b].capabilities.contains(.nativeSustainPedal)
    }

    private func ignoresHoldPedals(backend b: Int) -> Bool {
        b < backends.count && backends[b].capabilities.contains(.ignoresHoldPedals)
    }

    private func emitNoteOff(
        backend b: Int, destPort: UInt8, destChannel: UInt8,
        outputPitch: UInt8, velocity: UInt8, sourceKey: UInt8, muted: Bool
    ) {
        let packed = packedKey(
            backend: b, port: destPort, channel: destChannel, sourceKey: sourceKey
        )
        if muted {
            // Muting edges always drain first, so a muted Off can only consume
            // or orphan — never re-sound. Orphans still send (stuck-note
            // safety silences; muting never protects a stuck note).
            switch tracker?.noteOff(packed: packed) ?? .orphan {
            case .send, .consume:
                break
            case .orphan:
                onDiagnostic(.orphanNoteOff, nil)
                sendBuffers[b].append(
                    TimedBackendEvent(
                        sampleOffset: 0, port: destPort, channel: destChannel,
                        event: .noteOff(note: outputPitch, velocity: velocity)
                    )
                )
            }
            return
        }
        switch tracker?.noteOff(packed: packed) ?? .orphan {
        case .send(let pitch):
            let offVelocity = tracker?.lastOffVelocity ?? 0
            // Offs fire at the recorded (transposed-at-On) pitch — never
            // re-transposed (acceptance: drum-key stability across flips).
            // A driver without pedal support must not replay released keys on resume.
            let state =
                ignoresHoldPedals(backend: b)
                ? nil : engines[b].channelState(port: destPort, channel: destChannel)
            let sustainDown = (state?.controllers[64] ?? 0) >= 64
            if hasNativeSustainPedal(backend: b) {
                // Native-pedal parity: forward Note Off immediately so the
                // synth holds the poly under CC64 itself (preserving its
                // stealing priority) and never simulate unsupported CC66.
                sendBuffers[b].append(
                    TimedBackendEvent(
                        sampleOffset: 0, port: destPort, channel: destChannel,
                        event: .noteOff(note: pitch, velocity: velocity)
                    )
                )
                if sustainDown {
                    heldAppend(
                        packed: packed, pitch: pitch,
                        bySustain: true, bySost: false, sendOffOnRelease: false,
                        velocity: offVelocity
                    )
                }
                return
            }
            let sostDown = (state?.controllers[66] ?? 0) >= 64
            let member = sostDown && sostContains(packed)
            if sustainDown || member {
                heldAppend(
                    packed: packed, pitch: pitch,
                    bySustain: sustainDown, bySost: member, sendOffOnRelease: true,
                    velocity: offVelocity
                )
            } else {
                sendBuffers[b].append(
                    TimedBackendEvent(
                        sampleOffset: 0, port: destPort, channel: destChannel,
                        event: .noteOff(note: pitch, velocity: velocity)
                    )
                )
            }
        case .consume:
            break
        case .orphan:
            onDiagnostic(.orphanNoteOff, nil)
            sendBuffers[b].append(
                TimedBackendEvent(
                    sampleOffset: 0, port: destPort, channel: destChannel,
                    event: .noteOff(note: outputPitch, velocity: velocity)
                )
            )
        }
    }

    /// Pedal CCs: the hold model follows CompatEngine outputs (uniform even when muted —
    /// muted channels hold nothing, so model updates are harmless no-ops).
    private func handlePedalCC(
        backend b: Int, destPort: UInt8, destChannel: UInt8,
        controller: UInt8, value: UInt8, muted: Bool, pre66: UInt8
    ) {
        guard !ignoresHoldPedals(backend: b) else { return }
        // Cause before effect: the CC itself sends first, then the model acts
        // (pedal-up releases read as "pedal lifted, notes released").
        if !muted {
            sendBuffers[b].append(
                TimedBackendEvent(
                    sampleOffset: 0, port: destPort, channel: destChannel,
                    event: .controlChange(controller: controller, value: value)
                )
            )
        }
        if controller == 66 {
            // Native-pedal backends ignore CC66 (Sostenuto); do not simulate it.
            guard !hasNativeSustainPedal(backend: b) else { return }
            let isDown = value >= 64
            if isDown, pre66 < 64 {
                snapshotSost(backend: b, port: destPort, channel: destChannel)
            } else if !isDown {
                releaseHeld(backend: b, port: destPort, channel: destChannel, sustain: false)
                clearSostWhere {
                    $0 & 0xFFFF_FF00 == UInt32(b) << 24 | UInt32(destPort) << 16
                        | UInt32(destChannel) << 8
                }
            }
        } else if controller == 64, value < 64 {
            releaseHeld(backend: b, port: destPort, channel: destChannel, sustain: true)
        }
    }

    // MARK: - Fold / release primitives (shared by the walk and applies)

    /// Full foldback (§6.4 A): park pedals, Off all sounding, clear last
    /// round's accounting (no All Sound Off, effect tails ring), restore the
    /// loop-start state, jump the cursor. Loop-start notes re-trigger from the
    /// stream; the application itself is state only.
    private func performFold(clean: Bool) {
        releaseAllSounding()
        loopRound += 1
        if let song, segPos < song.loopApplies.count {
            let applies = song.loopApplies[segPos]
            for b in 0..<min(backends.count, applies.count) {
                if b < engines.count, !applies[b].restorePorts.isEmpty {
                    engines[b].restoreLoopPorts(applies[b].restorePorts)
                }
                if b == 0, applies[b].firmwareReset || !applies[b].firmwareRestore.isEmpty,
                   backends[b].capabilities.contains(.firmwareSysEx) {
                    firmwareCursor = 0
                    firmwareWait = applies[b].firmwareReset ? -1 : 0
                }
                for call in applies[b].calls {
                    executeCall(backend: b, call: call)
                }
                for cev in applies[b].events {
                    sendBuffers[b].append(
                        TimedBackendEvent(
                            sampleOffset: 0, port: cev.port, channel: cev.channel,
                            event: cev.event
                        )
                    )
                }
                // Proven-clean fold: restore the few controllers whose
                // loop-end value differs, as ordinary shorts (no reset/diff).
                if clean, let plan = applies[b].pacingRestore {
                    for cev in plan.cleanEvents {
                        sendBuffers[b].append(
                            TimedBackendEvent(
                                sampleOffset: 0, port: cev.port, channel: cev.channel,
                                event: cev.event
                            )
                        )
                    }
                }
            }
        }
        eventIndex = cachedLoopStartIndex
        songNow -= cachedLoopLenSec
        if segPos < lyricCount {
            lyricCursors[segPos] = firstLyricIndex(segPos: segPos, tick: cachedLoopStartTick)
        }
    }

    /// Parks pedals, Offs everything sounding + held, and wipes accounting.
    /// Appends to the send buffers (callers flush).
    private func releaseAllSounding() {
        for b in 0..<min(backends.count, engines.count) {
            for p in 0..<engines[b].portCount {
                for c in 0..<16 {
                    parkPedals(backend: b, port: UInt8(p), channel: UInt8(c))
                }
            }
        }
        drainTracker(prefix: 0, mask: 0)
        flushHeldAll()
        sostCount = 0
        pausedSnapshot = false
        tracker?.clear()
    }

    private func drainTracker(prefix: UInt32, mask: UInt32) {
        tracker?.drainSounding(prefix: prefix, mask: mask) { [self] packed, pitch in
            let b = Int(packed >> 24)
            guard b < sendBuffers.count, b < backends.count else { return }
            sendBuffers[b].append(
                TimedBackendEvent(
                    sampleOffset: 0,
                    port: UInt8((packed >> 16) & 0xFF),
                    channel: UInt8((packed >> 8) & 0xFF),
                    event: .noteOff(note: pitch, velocity: 64)
                )
            )
        }
    }

    private func parkPedals(backend b: Int, port: UInt8, channel: UInt8) {
        guard b < engines.count, b < sendBuffers.count else { return }
        guard !ignoresHoldPedals(backend: b) else { return }
        guard let state = engines[b].channelState(port: port, channel: channel) else { return }
        if hasNativeSustainPedal(backend: b) {
            // Native-pedal backends honor CC64 only (CC66/CC69 ignored).
            if state.controllers[64] >= 64 {
                sendBuffers[b].append(
                    TimedBackendEvent(
                        sampleOffset: 0, port: port, channel: channel,
                        event: .controlChange(controller: 64, value: 0)
                    )
                )
            }
            return
        }
        for cc in [64, 66, 69] as [UInt8] {
            if state.controllers[Int(cc)] >= 64 {
                sendBuffers[b].append(
                    TimedBackendEvent(
                        sampleOffset: 0, port: port, channel: channel,
                        event: .controlChange(controller: cc, value: 0)
                    )
                )
            }
        }
    }

    private func restorePedals(backend b: Int, port: UInt8, channel: UInt8) {
        // CompatEngine's CC state is the logical truth (§6.5 mute design); nonzero
        // values return to the backend, zeros are already parked.
        guard b < engines.count, b < sendBuffers.count else { return }
        guard !ignoresHoldPedals(backend: b) else { return }
        guard let state = engines[b].channelState(port: port, channel: channel) else { return }
        if hasNativeSustainPedal(backend: b) {
            let value = state.controllers[64]
            if value >= 64 {
                sendBuffers[b].append(
                    TimedBackendEvent(
                        sampleOffset: 0, port: port, channel: channel,
                        event: .controlChange(controller: 64, value: value)
                    )
                )
            }
            return
        }
        for cc in [64, 66, 69] as [UInt8] {
            let value = state.controllers[Int(cc)]
            if value >= 64 {
                sendBuffers[b].append(
                    TimedBackendEvent(
                        sampleOffset: 0, port: port, channel: channel,
                        event: .controlChange(controller: cc, value: value)
                    )
                )
            }
        }
    }

    private func heldAppend(
        packed: UInt32, pitch: UInt8, bySustain: Bool, bySost: Bool,
        sendOffOnRelease: Bool, velocity: UInt8 = 0
    ) {
        guard heldCount < Self.heldCapacity else {
            // Fail open (sends through; backends steal past polyphony anyway).
            if sendOffOnRelease {
                let b = Int(packed >> 24)
                guard b < sendBuffers.count else { return }
                sendBuffers[b].append(
                    TimedBackendEvent(
                        sampleOffset: 0,
                        port: UInt8((packed >> 16) & 0xFF),
                        channel: UInt8((packed >> 8) & 0xFF),
                        event: .noteOff(note: pitch, velocity: 64)
                    )
                )
            }
            return
        }
        heldBuf[heldCount] = HeldNote(
            packed: packed, pitch: pitch, bySustain: bySustain, bySost: bySost,
            sendOffOnRelease: sendOffOnRelease, velocity: velocity
        )
        heldCount += 1
    }

    private func releaseHeld(backend b: Int, port: UInt8, channel: UInt8, sustain: Bool) {
        let prefix = UInt32(b) << 24 | UInt32(port) << 16 | UInt32(channel) << 8
        var i = 0
        while i < heldCount {
            if heldBuf[i].packed & 0xFFFF_FF00 == prefix {
                if sustain {
                    heldBuf[i].bySustain = false
                } else {
                    heldBuf[i].bySost = false
                }
                if !heldBuf[i].bySustain, !heldBuf[i].bySost {
                    let entry = heldBuf[i]
                    if entry.sendOffOnRelease {
                        let eb = Int(entry.packed >> 24)
                        if eb < sendBuffers.count {
                            sendBuffers[eb].append(
                                TimedBackendEvent(
                                    sampleOffset: 0,
                                    port: UInt8((entry.packed >> 16) & 0xFF),
                                    channel: UInt8((entry.packed >> 8) & 0xFF),
                                    event: .noteOff(note: entry.pitch, velocity: 64)
                                )
                            )
                        }
                    }
                    heldCount -= 1
                    heldBuf[i] = heldBuf[heldCount]
                    continue
                }
            }
            i += 1
        }
    }

    private func flushHeldAll() {
        for i in 0..<heldCount {
            let entry = heldBuf[i]
            guard entry.sendOffOnRelease else { continue }
            let b = Int(entry.packed >> 24)
            guard b < sendBuffers.count else { continue }
            sendBuffers[b].append(
                TimedBackendEvent(
                    sampleOffset: 0,
                    port: UInt8((entry.packed >> 16) & 0xFF),
                    channel: UInt8((entry.packed >> 8) & 0xFF),
                    event: .noteOff(note: entry.pitch, velocity: 64)
                )
            )
        }
        heldCount = 0
    }

    private func flushHeldWhere(_ matches: (UInt32) -> Bool) {
        var i = 0
        while i < heldCount {
            if matches(heldBuf[i].packed) {
                let entry = heldBuf[i]
                if entry.sendOffOnRelease {
                    let b = Int(entry.packed >> 24)
                    if b < sendBuffers.count {
                        sendBuffers[b].append(
                            TimedBackendEvent(
                                sampleOffset: 0,
                                port: UInt8((entry.packed >> 16) & 0xFF),
                                channel: UInt8((entry.packed >> 8) & 0xFF),
                                event: .noteOff(note: entry.pitch, velocity: 64)
                            )
                        )
                    }
                }
                heldCount -= 1
                heldBuf[i] = heldBuf[heldCount]
            } else {
                i += 1
            }
        }
    }

    private func snapshotSost(backend b: Int, port: UInt8, channel: UInt8) {
        // Packed-only membership is FIFO-correct: snapshotted records are the
        // oldest under their keys, and Offs consume oldest-first — post-pedal
        // Ons under the same key correctly stay unheld.
        let prefix = UInt32(b) << 24 | UInt32(port) << 16 | UInt32(channel) << 8
        tracker?.forEachSounding(prefix: prefix, mask: 0xFFFF_FF00) { [self] packed, _ in
            if sostCount < Self.heldCapacity {
                sostBuf[sostCount] = packed
                sostCount += 1
            }
        }
    }

    private func sostContains(_ packed: UInt32) -> Bool {
        for i in 0..<sostCount where sostBuf[i] == packed {
            return true
        }
        return false
    }

    private func clearSostWhere(_ matches: (UInt32) -> Bool) {
        var i = 0
        while i < sostCount {
            if matches(sostBuf[i]) {
                sostCount -= 1
                sostBuf[i] = sostBuf[sostCount]
            } else {
                i += 1
            }
        }
    }

    // MARK: - Small pieces

    private func executeCall(backend b: Int, call: CompatBackendCall) {
        guard b < backends.count else { return }
        switch call {
        case .reset(let port, let standard):
            backends[b].reset(port: port, standard: standard)
        case .setMasterVolume(let port, let gain):
            backends[b].setMasterVolume(port: port, gain)
        case .setMasterTuning(let port, let coarse, let fine):
            backends[b].setMasterTuning(port: port, coarseSemitones: coarse, fineCents: fine)
        case .setEffectParameters(let port, let params):
            backends[b].setEffectParameters(port: port, params)
        case .setOctaveTuning(let port, let channel, let tuning):
            backends[b].setOctaveTuning(port: port, channel: channel, tuning)
        case .clearDrumKeyParameters(let port):
            backends[b].clearDrumKeyParameters(port: port)
        case .setTuningTable(let port, let bank, let program, let cents):
            backends[b].setTuningTable(port: port, bank: bank, program: program, cents: cents)
        }
    }

    /// Direct-sends everything pending (apply* path: pre-advance, offset 0).
    private func flushApplySends() {
        for b in 0..<min(backends.count, sendBuffers.count) {
            if !sendBuffers[b].isEmpty {
                sendBuffers[b].withUnsafeBufferPointer { backends[b].send($0) }
                sendBuffers[b].removeAll(keepingCapacity: true)
            }
        }
    }

    private func isMuted(sourcePort: UInt8, sourceChannel: UInt8) -> Bool {
        guard sourcePort < 128 else { return false }
        if soloCount > 0 {
            return !testBit(soloBits, sourcePort: sourcePort, sourceChannel: sourceChannel)
        }
        return testBit(muteBits, sourcePort: sourcePort, sourceChannel: sourceChannel)
    }

    private func testBit(
        _ bits: InlineArray<32, UInt64>, sourcePort: UInt8, sourceChannel: UInt8
    ) -> Bool {
        let idx = Int(sourcePort) * 16 + Int(sourceChannel & 0x0F)
        return (bits[idx / 64] >> (idx % 64)) & 1 == 1
    }

    private func setBit(
        _ bits: inout InlineArray<32, UInt64>,
        sourcePort: UInt8, sourceChannel: UInt8, muted: Bool
    ) {
        guard sourcePort < 128 else { return }
        let idx = Int(sourcePort) * 16 + Int(sourceChannel & 0x0F)
        if muted {
            bits[idx / 64] |= 1 << (idx % 64)
        } else {
            bits[idx / 64] &= ~(1 << (idx % 64))
        }
    }

    /// Interpolated position tick (progress advances through gaps; lyrics fire
    /// on time even with no nearby events).
    private func interpTick(song: SequencerSong) -> UInt32 {
        let seg = song.prepared.segments[segPos]
        let local = max(0, songNow - seg.startSeconds)
        return min(seg.tempoMap.songSecondsToTick(local), seg.endTick)
    }

    private func deliverLyrics(song: SequencerSong, upToTick: UInt32, segPos: Int) {
        guard segPos < song.lyrics.count, segPos < lyricCount else { return }
        let timeline = song.lyrics[segPos]
        let seg = song.prepared.segments[segPos]
        while lyricCursors[segPos] < timeline.count
            && timeline[lyricCursors[segPos]].tick <= upToTick
        {
            let entry = timeline[lyricCursors[segPos]]
            lyricCursors[segPos] += 1
            onLyric(seg.startSeconds + seg.tempoMap.tickToSongSeconds(entry.tick), entry.text)
        }
    }

    private func firstLyricIndex(segPos: Int, tick: UInt32) -> Int {
        guard let song, segPos < song.lyrics.count else { return 0 }
        let timeline = song.lyrics[segPos]
        var lo = 0
        var hi = timeline.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if timeline[mid].tick < tick {
                lo = mid + 1
            } else {
                hi = mid
            }
        }
        return lo
    }

    private func makeUpdate(
        song: SequencerSong, reachedEnd: Bool, didLoop: Bool,
        muteFromFrame: Int? = nil
    ) -> TransportUpdate {
        let seg = song.prepared.segments[segPos]
        return TransportUpdate(
            position: SongPosition(
                segment: seg.index,
                tick: Int64(interpTick(song: song)),
                songSeconds: min(songNow, song.prepared.totalSeconds)
            ),
            reachedEnd: reachedEnd,
            didLoop: didLoop,
            awaitingPacing: awaitingPacing,
            pacingFreezeID: awaitingPacing ? pacingFreezeID : 0,
            muteFromFrame: muteFromFrame
        )
    }

    /// Refreshes per-segment caches (degenerate/empty loops disarm silently —
    /// MIDIPlayerEngine already diagnosed them at load via LoopDetector).
    private func cacheSegment() {
        guard let song, segPos < song.prepared.segments.count, segPos < song.streams.count
        else {
            cachedLoopUsable = false
            return
        }
        let seg = song.prepared.segments[segPos]
        let stream = song.streams[segPos]
        cachedEotSec = seg.startSeconds + seg.tempoMap.tickToSongSeconds(seg.endTick)
        cachedHasPostlude = seg.loop.endTick < seg.endTick
        guard seg.loop.enabled, seg.loop.startTick < seg.loop.endTick else {
            cachedLoopUsable = false
            return
        }
        var lo = 0
        var hi = stream.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if stream[mid].tick < seg.loop.startTick {
                lo = mid + 1
            } else {
                hi = mid
            }
        }
        guard lo < stream.count else {
            cachedLoopUsable = false  // empty region: never fold (no hang)
            return
        }
        cachedLoopUsable = true
        cachedLoopStartIndex = lo
        cachedLoopStartTick = seg.loop.startTick
        cachedLoopEndSec =
            seg.startSeconds + seg.tempoMap.tickToSongSeconds(seg.loop.endTick)
        cachedLoopLenSec =
            cachedLoopEndSec
            - (seg.startSeconds + seg.tempoMap.tickToSongSeconds(seg.loop.startTick))
    }

    /// Full channel sweep (every 1024 output frames): one tracker pass buckets
    /// sent pitches, the held buffer joins in, then each channel emits with
    /// CompatEngine program/bank/drum state and un-transposed masks.
    private func sweepTelemetry() {
        let channelCount = Self.maxBackends * Self.bucketPorts * 16
        for i in 0..<(channelCount * 2) {
            telemetryBuckets[i] = 0
        }
        func bucketIndex(backend: Int, port: UInt8, channel: UInt8) -> Int? {
            let p = Int(port)
            guard backend >= 0, backend < Self.maxBackends, p < Self.bucketPorts else {
                return nil
            }
            return ((backend * Self.bucketPorts) + p) * 16 + Int(channel & 0x0F)
        }
        func addPitch(backend: Int, port: UInt8, channel: UInt8, pitch: Int) {
            guard pitch >= 0, pitch <= 127,
                let idx = bucketIndex(
                    backend: backend, port: port, channel: channel
                )
            else { return }
            if pitch < 64 {
                telemetryBuckets[idx * 2] |= 1 << pitch
            } else {
                telemetryBuckets[idx * 2 + 1] |= 1 << (pitch - 64)
            }
        }
        tracker?.forEachSounding(prefix: 0, mask: 0) { [self] packed, sent in
            let b = Int(packed >> 24)
            let port = UInt8((packed >> 16) & 0xFF)
            let channel = UInt8((packed >> 8) & 0xFF)
            guard b < engines.count else { return }
            let drum = engines[b].channelState(port: port, channel: channel)?.isPercussion ?? false
            addPitch(
                backend: b, port: port, channel: channel,
                pitch: drum ? Int(sent) : Int(sent) - Int(transpose)
            )
        }
        for i in 0..<heldCount where !heldBuf[i].suspended {
            let packed = heldBuf[i].packed
            addPitch(
                backend: Int(packed >> 24),
                port: UInt8((packed >> 16) & 0xFF),
                channel: UInt8((packed >> 8) & 0xFF),
                pitch: Int(packed & 0xFF)  // sourceKey = original pitch
            )
        }
        for b in 0..<min(backends.count, engines.count) {
            let capabilities = backends[b].capabilities
            for p in 0..<min(engines[b].portCount, Self.bucketPorts) {
                guard let port = engines[b].portState(port: UInt8(p)) else { continue }
                for c in 0..<16 {
                    let state = port.channels[c]
                    let source: PresetSourceID?
                    let appliedBank: UInt8?
                    if !state.unresolved, case .catalog(let id, let bank, _) = state.selection {
                        source = id
                        appliedBank = UInt8(exactly: bank)
                    } else {
                        source = nil
                        appliedBank = nil
                    }
                    let idx = ((b * Self.bucketPorts) + p) * 16 + c
                    onTelemetry(
                        ChannelTelemetry(
                            backend: UInt8(b), port: UInt8(p), channel: UInt8(c),
                            program: state.program ?? 0,
                            bankMSB: state.bankMSB ?? 0,
                            bankLSB: state.bankLSB ?? 0,
                            isDrum: state.isPercussion,
                            activeMaskLo: telemetryBuckets[idx * 2],
                            activeMaskHi: telemetryBuckets[idx * 2 + 1],
                            volume: state.controllers[7],
                            pan: state.controllers[10],
                            reverbSend: capabilities.contains(.nativeSynthParameters)
                                ? state.effectiveReverbSend : state.controllers[91],
                            chorusSend: state.controllers[93], appliedSource: source,
                            customTimbre: backends[b].usesCustomTimbre(port: UInt8(p), channel: UInt8(c)),
                            pitchBend: state.pitchBend,
                            lastFallback: state.lastFallback,
                            xgKitBank: state.xgKitBank, appliedBank: appliedBank,
                            effects: port.channelEffects(c, capabilities: capabilities)
                        )
                    )
                }
            }
        }
    }
}
