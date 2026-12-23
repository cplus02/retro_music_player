// SPDX-License-Identifier: GPL-3.0-or-later
// Single-FM-engine backend (WP2b): ymfm YMF262 chips, registered as
// BackendID.ymf262 in WP2b-2. Data layer (WOPLBank / OPL3RegisterPlan /
// OPL3VoiceAllocator) does parsing, register planning and allocation;
// this file owns chip instances, event handling and rendering.
//
// Threading (@unchecked Sendable): exclusive owner alone may call at any
// moment (§7.4), same contract as the other FM backends. Configure /
// bank / chip-count changes are control-side only and rebuild state.

import CYMFM
import Foundation
import MidiAudio
import MidiCompat
import MidiEngineCore
import Synchronization

public final class YMF262Backend: PeakReportingBackend, DroppedVoiceCountingBackend,
    ArenaConsumingBackend, @unchecked Sendable
{
    public static let defaultNumChips = 12
    public static let minNumChips = 1
    public static let maxNumChips = 12
    public static let maxBlockFrames = 4096
    private static let channelCount = 16
    private static let keyCount = 128
    private static let masterClock: UInt32 = 14_318_180
    static let nativeRate = 49_716  // upstream rounding of 14_318_180 / 288

    public let id = "ymf262"
    public var listeningTrimDB: Float { isOriginal ? 0 : 0.4 }
    public let displayName = "OPL3 (ymfm)"
    public let supportedPortCount = 1
    /// Professional mode keeps the legacy capability set. Original
    /// mode additionally declares `ignoresHoldPedals`: the sequencer
    /// then never simulates CC64 by delaying note-offs (upstream
    /// ignores CC64 and releases immediately).
    public var capabilities: BackendCapabilities {
        isOriginal
            ? [.masterVolume, .ignoresHoldPedals, .ymfmidi] : [.masterVolume]
    }

    private struct ChannelState {
        var msb: UInt8 = 0
        var lsb: UInt8 = 0
        var program: UInt8 = 0
        var volume: UInt8 = 100  // CC7 default
        var expression: UInt8 = 127  // CC11 default
        var pan: UInt8 = 64  // CC10 default (center)
        var drum: Bool = false
        var bendValue: UInt16 = 8192  // 14-bit pitch bend, center
        var bendRangeSemitones: UInt8 = 2  // RPN 0 coarse (GM default)
        var bendRangeCents: UInt8 = 0  // RPN 0 fine
        /// Current bend offset in semitones.
        var bendSemitones: Double {
            (Double(bendValue) - 8192) / 8192
                * (Double(bendRangeSemitones) + Double(bendRangeCents) / 100)
        }
        var sustainPedal: Bool = false  // CC64
        var portamento: Bool = false  // CC65
        var portamentoTime: UInt8 = 0  // CC5 (0...127)
        var modWheel: UInt8 = 0  // CC1
        var channelPressure: UInt8 = 0
    }

    /// Fixed-size inline register list (max 4 operators), so
    /// note-on never heap-allocates for per-voice register data.
    struct LevelRegisters {
        var count: UInt8 = 0
        private var v0: UInt16 = 0
        private var v1: UInt16 = 0
        private var v2: UInt16 = 0
        private var v3: UInt16 = 0

        init() {}

        init(_ a: UInt16, _ b: UInt16) {
            v0 = a
            v1 = b
            count = 2
        }

        init(_ a: UInt16, _ b: UInt16, _ c: UInt16, _ d: UInt16) {
            v0 = a
            v1 = b
            v2 = c
            v3 = d
            count = 4
        }

        mutating func append(_ value: UInt16) {
            switch count {
            case 0: v0 = value
            case 1: v1 = value
            case 2: v2 = value
            default: v3 = value
            }
            count &+= 1
        }

        subscript(_ index: Int) -> UInt16 {
            switch index {
            case 0: return v0
            case 1: return v1
            case 2: return v2
            default: return v3
            }
        }
    }

    /// Fixed-size inline byte list (max 4), parallel to
    /// `LevelRegisters` (patch TL bytes for live CC7/CC11).
    struct Byte4 {
        var count: UInt8 = 0
        private var v0: UInt8 = 0
        private var v1: UInt8 = 0
        private var v2: UInt8 = 0
        private var v3: UInt8 = 0

        init() {}

        init(_ a: UInt8, _ b: UInt8) {
            v0 = a
            v1 = b
            count = 2
        }

        init(_ a: UInt8, _ b: UInt8, _ c: UInt8, _ d: UInt8) {
            v0 = a
            v1 = b
            v2 = c
            v3 = d
            count = 4
        }

        mutating func append(_ value: UInt8) {
            switch count {
            case 0: v0 = value
            case 1: v1 = value
            case 2: v2 = value
            default: v3 = value
            }
            count &+= 1
        }

        subscript(_ index: Int) -> UInt8 {
            switch index {
            case 0: return v0
            case 1: return v1
            case 2: return v2
            default: return v3
            }
        }
    }

    private struct LiveVoice {
        var block: Int
        var fnum: Int
        var levelRegisters: LevelRegisters
        /// MIDI channel that owns this voice (bend / CC7 / CC11 routing).
        var midiChannel: UInt8
        /// Effective note before pitch bend (fixed/noteOffset resolved).
        var baseTarget: Double
        /// Patch KSL_TL bytes parallel to `levelRegisters` (live CC7/CC11).
        var tlPatchBytes: Byte4
        /// Effective velocity (offset applied) at note-on (live CC7/CC11).
        var effectiveVelocity: UInt8
        /// Patch delayOff (ms): release-protection duration (koff).
        var delayOffMs: UInt16 = 0
        /// MIDI note number (poly-pressure routing).
        var note: UInt8
        /// Poly-pressure detune in cents (0...100, [INFERENCE] mapping).
        var polyCents: Double = 0
        /// Rhythm-mode voice: BD-triggered, never key-off'd via B0.
        var isRhythm: Bool = false
        var rhythm: OPL3RhythmKind? = nil
        /// AIL scale-flag bits parallel to `levelRegisters`
        /// (bit i set = operator i scales with live CC7/CC11).
        var tlScaledMask: UInt8 = 0
        /// Portamento: current glide position (semitones, pre-bend) and
        /// whether it is still travelling toward `baseTarget`.
        var glideNow: Double = 0
        var gliding: Bool = false
        /// Low-nibble connection/feedback bits of this physical
        /// channel's C0 register (live CC10 preserves them).
        var fbConn: UInt8 = 0
        /// Constant added to the base note for this voice (noteOffset1,
        /// or noteOffset2 + secondVoiceDetune for a pseudo-4op second
        /// voice). Glide positions are stored absolute (shift included);
        /// this lets a retrigger recover the raw glide position.
        var pitchShift: Double = 0
        /// Octave fold currently applied to this voice's multipliers
        /// (see OPL3RegisterPlan.foldedPitch). 0 = unfolded.
        var octaveFold: Int = 0
        /// Original (unfolded) avekf bytes parallel to levelRegisters,
        /// used statelessly for fold rewrites. Fixed-size inline value
        /// (max 4 operators) so note-on never heap-allocates for this.
        /// Empty when another live voice rewrites this slot's operators
        /// (true-4op partner: the master covers all four operators).
        struct AvekfOriginals {
            var count: UInt8 = 0
            private var v0: UInt8 = 0
            private var v1: UInt8 = 0
            private var v2: UInt8 = 0
            private var v3: UInt8 = 0

            init() {}

            init(_ a: UInt8) {
                v0 = a
                count = 1
            }

            init(_ a: UInt8, _ b: UInt8) {
                v0 = a
                v1 = b
                count = 2
            }

            init(_ a: UInt8, _ b: UInt8, _ c: UInt8, _ d: UInt8) {
                v0 = a
                v1 = b
                v2 = c
                v3 = d
                count = 4
            }

            subscript(_ index: Int) -> UInt8 {
                switch index {
                case 0: return v0
                case 1: return v1
                case 2: return v2
                default: return v3
                }
            }
        }

        var avekfOriginals: AvekfOriginals = AvekfOriginals()
        /// True-4op partner half: pitch is synced from its master
        /// (channel - 3, same chip) instead of being recomputed.
        var isFourOperatorPartner: Bool = false
    }
    private var chips: [OpaquePointer] = []
    private var bankSet: WOPLBankSet
    /// True while `bankSet` is the bundled DMXOPL builtin: volume,
    /// pan thresholds, drum-kit selection, blank fallback and
    /// second-voice detune then follow ymfmidi `player.cpp` /
    /// `patches.cpp`. A successfully loaded custom WOPL clears it
    /// and keeps the legacy AIL model above. Set only on the
    /// control side (init / loadBank), read on the RT send path.
    private var usesBuiltinBankModel = true
    /// Original (upstream ymfmidi 0.6.0) mode: one chip driven by
    /// `OPL3OriginalDriver` instead of the improved allocator/plan.
    public let isOriginal: Bool
    private var origDriver: OPL3OriginalDriver?
    private var activeArena: PayloadArena?
    private var allocator = OPL3VoiceAllocator(chipCount: YMF262Backend.defaultNumChips)
    /// Serializes allocator access between the send path and the render
    /// path's advance(). Product playback is already serialized by the
    /// EngineRenderCore gate; the lock keeps direct-backend callers
    /// (tests) race-free too. Held only for O(slots) integer work.
    private let allocatorLock = NSLock()

    private func withAllocator<T>(_ body: () -> T) -> T {
        allocatorLock.lock()
        defer { allocatorLock.unlock() }
        return body()
    }
    /// Rhythm mode (chip 0 BD/SD/HH/TOM/TOP): on when the loaded bank has
    /// any rhythm-classified percussion instrument (decision C).
    private var rhythmEnabled = false
    /// BD trigger bits currently held (libADLMIDI m_regBD equivalent).
    private var rhythmKeyBits: UInt8 = 0
    /// BD trigger bits last written to chip 0, the bits the chip
    /// actually generated in its last native chunk, and retrigger
    /// bits whose clear has been written but whose set must wait
    /// for one generated off-sample (see pendingKonBits).
    private var currentBdTriggerBits: UInt8 = 0
    private var generatedBdTriggerBits: UInt8 = 0
    private var pendingBdBits: UInt8 = 0
    /// Per-chip KON shadows (one bit per physical channel 0...17,
    /// max 12 chips): `currentKonBits` is the last B0 key state
    /// written, `generatedKonBits` is that state snapshot at the
    /// last native generate chunk (what the chip envelope has
    /// actually heard), and `pendingKonBits` marks retriggers
    /// whose key-off is written but whose key-on is deferred by
    /// one native sample so ymfm sees a fresh off->on edge.
    private var currentKonBits: [UInt32] = [UInt32](repeating: 0, count: YMF262Backend.maxNumChips)
    private var generatedKonBits: [UInt32] = [UInt32](
        repeating: 0, count: YMF262Backend.maxNumChips)
    private var pendingKonBits: [UInt32] = [UInt32](repeating: 0, count: YMF262Backend.maxNumChips)
    /// Melodic slots installed since the last generated chunk (fresh
    /// keys the chip envelope has not heard yet). Shadow-only:
    /// excluded from silent reclaim until a render generates them.
    private var dirtySinceGeneratedBits: [UInt32] = [UInt32](
        repeating: 0, count: YMF262Backend.maxNumChips)
    private var channelStates: [ChannelState]
    private var numChips = YMF262Backend.defaultNumChips
    private var deviceSampleRate: Double = 0
    private var resamplerL: WindowedSincResampler?
    private var resamplerR: WindowedSincResampler?
    private var fouropBytes: [UInt8] = Array(
        repeating: 0, count: YMF262Backend.defaultNumChips)
    /// Per-chip 0x104 pair bits whose topology change has been written
    /// but not yet generated (one native sample must pass so ymfm
    /// remaps operators before any KON on that pair). Cleared per
    /// generated chunk in render; install defers KON while set.
    private var fouropPendingBits: [UInt8] = Array(repeating: 0, count: YMF262Backend.maxNumChips)
    private var masterVol = LinearSmoothedGain(value: 1.0, sampleRate: 48_000)
    /// Number of voices currently gliding (render skips the scan at 0).
    private var glidingCount = 0
    /// Reused snapshot buffer for per-channel voice scans (no alloc).
    private var voiceScanScratch: [OPL3VoiceAllocator.Slot] = []
    /// Reused TL-offset buffer for register-plan callbacks (count
    /// fixed at 4, overwritten per note-on; no allocation).
    private var tlOffsetScratch: [Int] = [0, 0, 0, 0]
    private var activeBits: [UInt64]
    private var activeCounts: [UInt8]
    private var mixPeak: (l: Float, r: Float) = (0, 0)
    private var liveVoices: [OPL3VoiceAllocator.Slot: LiveVoice] = [:]
    /// Sounding rhythm voices keyed by kind: BD/SD/HH/TOM/TOP share
    /// physical channels pairwise, so a Slot-keyed map would conflate
    /// snare with hi-hat (and tom with cymbal).
    private var rhythmLiveVoices: [OPL3RhythmKind: LiveVoice] = [:]
    /// Keyed-off melodic slots still ringing a release tail, by
    /// previous owner channel (-1 = none), indexed chip*18+channel
    /// over the maximum 12 chips. Only CC120 needs this (it clears
    /// the slot's C0 output bits); bend/poly/glide scans never see
    /// tails, so a released slot can never be re-keyed-on. Cleared
    /// when the slot is reprogrammed. Fixed-size, preallocated.
    private var melodicTailOwners: [Int8] = [Int8](
        repeating: -1, count: YMF262Backend.maxNumChips * 18)
    /// Same for rhythm, indexed by kind (see rhythmKindIndex).
    private var rhythmTailOwners: [Int8] = [Int8](repeating: -1, count: 5)
    private var rhythmScanScratch: [OPL3RhythmKind] = []
    /// Professional mode sums chips without averaging. Keep ~3 dB of
    /// headroom instead of the legacy libADLMIDI reference trim (0.361).
    private static let calibrationGain: Float = 0.72
    /// Builtin-only 5 Hz one-pole DC-blocking highpass (ymfmidi
    /// `player.cpp` setFilter + generate): `coef = 1/(1 + 2*pi*5/rate)`,
    /// per channel `out = coef * (out + in - lastIn)`. Coefficient is
    /// recomputed in `configure` at the output rate; states are plain
    /// scalars (no RT allocation) and cleared on configure /
    /// allSoundOff (which reset also routes through). Custom banks
    /// bypass it entirely (legacy output bit-identical).
    private var hpCoef: Float = Float(1.0 / (1.0 + 2.0 * Double.pi * 5.0 / 48000.0))
    private var hpLastInL: Float = 0
    private var hpLastInR: Float = 0
    private var hpLastOutL: Float = 0
    private var hpLastOutR: Float = 0
    /// Flush threshold for the HP state: only consulted when the
    /// current and previous inputs are both exactly zero, so it can
    /// never gate a sounding signal — it only terminates the
    /// geometric decay tail (and its denormals) once the residual is
    /// below audibility. 1e-8 matches the effects unit's idle
    /// epsilon and is below half an LSB of 24-bit PCM (2^-25).
    private static let hpFlushEpsilon: Float = 1e-8

    private func resetHighpass() {
        hpLastInL = 0
        hpLastInR = 0
        hpLastOutL = 0
        hpLastOutR = 0
    }
    private var chipMixL = [Int32](repeating: 0, count: 4096)
    private var chipMixR = [Int32](repeating: 0, count: 4096)
    private var chipOutL = [Int32](repeating: 0, count: 4096)
    private var chipOutR = [Int32](repeating: 0, count: 4096)
    /// Notes held by the sustain pedal, per channel (16 x 128 flags).
    private var heldNotes: [[Bool]] = (0..<16).map { _ in
        [Bool](repeating: false, count: 128)
    }

    // Register-write ring (test seam, control-side enabled; preallocated
    // so the RT path never allocates when recording).
    private var registerRecordingEnabled = false
    private var registerRing: [(chip: UInt8, address: UInt16, data: UInt8)]
    private var registerHead = 0
    private var registerCount = 0
    private static let registerRingCapacity = 8192

    /// - Parameter bankData: initial custom WOPL bank (AIL model);
    ///   nil uses the bundled DMXOPL builtin `dmxopl.wopl` (ymfmidi
    ///   model). An unparseable `bankData` also falls back to the
    ///   bundled builtin (the factory layer owns surfacing that).
    public init(bankData: Data? = nil, original: Bool = false) {
        isOriginal = original
        activeBits = [UInt64](
            repeating: 0, count: Self.channelCount * Self.keyCount / 64
        )
        activeCounts = [UInt8](repeating: 0, count: Self.channelCount)
        registerRing = Array(
            repeating: (chip: 0, address: 0, data: 0), count: Self.registerRingCapacity)
        let custom = bankData.flatMap { try? WOPLBankParser.parse($0) }
        usesBuiltinBankModel = custom == nil
        // CC7 default stays at the project-wide 100 (ChannelState,
        // matching PortAndChannelState), NOT ymfmidi's 127: chase
        // restores CC7=100 on seek, so a builtin-only 127 default
        // would jump audibly between fresh playback and seek.
        channelStates = Self.defaultChannelStates()
        if let custom {
            bankSet = custom
        } else {
            // Bundled DMXOPL is parser-verified by WOPL tests.
            bankSet = try! WOPLBankParser.parse(Self.bundledBank())
        }
        rhythmEnabled = bankSet.hasRhythmInstruments
        if original {
            numChips = 1
            let driver = OPL3OriginalDriver()
            driver.install(bankSet: bankSet)
            origDriver = driver
        }
        allocator = OPL3VoiceAllocator(
            chipCount: numChips, rhythmReserved: rhythmEnabled)
        rhythmLiveVoices.reserveCapacity(5)
        rhythmScanScratch.reserveCapacity(5)
    }

    deinit {
        for chip in chips { cymf262_free(chip) }
    }

    private static func defaultChannelStates() -> [ChannelState] {
        (0..<16).map { ch in
            var s = ChannelState()
            s.drum = ch == 9
            return s
        }
    }

    private static func bundledBank() throws -> Data {
        // SwiftPM copies the file to the resource-bundle root.
        guard
            let url = Bundle.module.url(forResource: "dmxopl", withExtension: "wopl")
        else {
            throw EngineError.backendInitFailed("ymf262: dmxopl.wopl missing")
        }
        return try Data(contentsOf: url)
    }

    private var configured: Bool { !chips.isEmpty && deviceSampleRate > 0 }

    // MARK: - Control side (configure / banks / chips; never RT)

    public var sampleRate: Double { deviceSampleRate }

    public func configure(sampleRate: Double) throws {
        guard sampleRate > 0, sampleRate.isFinite else {
            throw EngineError.backendInitFailed("ymf262: bad sample rate")
        }
        teardownChips()
        deviceSampleRate = sampleRate
        makeChips(count: numChips)
        makeResamplers(outputRate: sampleRate)
        if isOriginal {
            origDriver?.setOutputRate(sampleRate)
            origDriver?.resetFilterState()
            origDriver?.resetAll()
        }
        allocator = OPL3VoiceAllocator(chipCount: numChips, rhythmReserved: rhythmEnabled)
        channelStates = Self.defaultChannelStates()
        masterVol = LinearSmoothedGain(value: 1.0, sampleRate: sampleRate)
        hpCoef = Float(1.0 / (1.0 + 2.0 * Double.pi * 5.0 / sampleRate))
        resetHighpass()
        clearTracking()
        liveVoices.removeAll(keepingCapacity: true)
        liveVoices.reserveCapacity(Self.maxNumChips * 18)
        voiceScanScratch.reserveCapacity(Self.maxNumChips * 18)
        rhythmLiveVoices.removeAll(keepingCapacity: true)
        resetTailOwners()
        rhythmKeyBits = 0
        resetKeyTracking()
        glidingCount = 0
        mixPeak = (0, 0)
    }

    /// Chip count (clamped to 1...12; control-side only, never RT-safe).
    /// Growing appends fresh chips and leaves sounding voices untouched;
    /// shrinking silences and rebuilds (voices on removed chips must stop).
    public func setNumChips(_ count: Int) {
        let clamped = clampedChips(count)
        if isOriginal { return }
        guard clamped != numChips else { return }
        let growing = clamped > numChips
        numChips = clamped
        guard configured else { return }
        if growing {
            for _ in 0..<(clamped - chips.count) {
                let freshIndex = chips.count
                let chip = cymf262_new(Self.masterClock)!
                cymf262_reset(chip)
                cymf262_write(chip, 0x105, 0x01)  // OPL3 new mode before any 0x1xx
                chips.append(chip)
                fouropBytes.append(0)
                currentKonBits[freshIndex] = 0
                dirtySinceGeneratedBits[freshIndex] = 0
                fouropPendingBits[freshIndex] = 0
                generatedKonBits[freshIndex] = 0
                pendingKonBits[freshIndex] = 0
            }
            writeDeepBits()
            withAllocator { allocator.setChipCount(clamped) }
        } else {
            doAllSoundOff()
            teardownChips()
            makeChips(count: numChips)
            withAllocator { allocator.setChipCount(numChips) }
        }
    }

    /// Parses and installs a custom WOPL bank (AIL model). Throws
    /// `backendInitFailed` on any parse rejection (the previous bank
    /// and model stay installed); the factory constructs the backend
    /// on the bundled builtin first, so a rejected custom file there
    /// leaves the builtin sounding and the factory reports it.
    public func loadBank(_ data: Data) throws {
        let parsed: WOPLBankSet
        do {
            parsed = try WOPLBankParser.parse(data)
        } catch {
            throw EngineError.backendInitFailed("ymf262: bank rejected (\(error))")
        }
        bankSet = parsed
        usesBuiltinBankModel = false
        rhythmEnabled = bankSet.hasRhythmInstruments
        if isOriginal {
            origDriver?.install(bankSet: parsed)
            if configured { origDriver?.resetAll() }
            return
        }
        allocator = OPL3VoiceAllocator(chipCount: numChips, rhythmReserved: rhythmEnabled)
        if configured {
            doAllSoundOff()
            writeDeepBits()
        }
    }

    public func loadBankFile(path: String) throws {
        let data: Data
        do {
            data = try Data(contentsOf: URL(fileURLWithPath: path))
        } catch {
            throw EngineError.backendInitFailed("ymf262: cannot read bank (\(error))")
        }
        try loadBank(data)
    }

    private func clampedChips(_ count: Int) -> Int {
        min(Self.maxNumChips, max(Self.minNumChips, count))
    }

    private func teardownChips() {
        for chip in chips { cymf262_free(chip) }
        chips.removeAll()
    }

    private func makeChips(count: Int) {
        chips = []
        fouropBytes = Array(repeating: 0, count: count)
        resetKeyTracking()
        for _ in 0..<count {
            let chip = cymf262_new(Self.masterClock)!
            cymf262_reset(chip)
            cymf262_write(chip, 0x105, 0x01)  // OPL3 new mode before any 0x1xx
            chips.append(chip)
        }
        writeDeepBits()
        if isOriginal, let driver = origDriver, let firstChip = chips.first {
            driver.attach(chip: firstChip) { [weak self] addr, data in
                guard let self, !self.chips.isEmpty else { return }
                self.writeReg(self.chips[0], addr, data)
            }
        }
    }

    /// BD byte = bank deep bits, plus AM/VIB depth bits while any
    /// channel's mod wheel or channel pressure is active. BD is
    /// chip-global: wheel/pressure from any channel affects all chips
    /// (documented side effect, spec §5).
    private func bdByte(chipIndex: Int, trigger: UInt8 = 0) -> UInt8 {
        var bd: UInt8 = 0
        if bankSet.deepTremolo { bd |= 0x80 }
        if bankSet.deepVibrato { bd |= 0x40 }
        let modActive = channelStates.contains { $0.modWheel > 0 || $0.channelPressure > 0 }
        if modActive { bd |= 0xC0 }
        if rhythmEnabled && chipIndex == 0 { bd |= 0x20 }
        return bd | trigger
    }

    private func writeDeepBits() {
        if isOriginal { return }  // Upstream never writes 0xBD.
        for (index, chip) in chips.enumerated() {
            // Chip 0 re-writes the rhythm trigger bits last written
            // (currentBdTriggerBits, which excludes any pending
            // retrigger bit) so deep/mod changes neither key off
            // sounding drums nor fire a deferred retrigger early.
            let held: UInt8 = index == 0 ? currentBdTriggerBits : 0
            writeReg(chip, 0xBD, bdByte(chipIndex: index, trigger: held))
        }
    }

    private func makeResamplers(outputRate: Double) {
        let maxInput = 70_000
        resamplerL = WindowedSincResampler(
            inputRate: Double(Self.nativeRate), outputRate: outputRate,
            maxInputPerCall: maxInput)
        resamplerR = WindowedSincResampler(
            inputRate: Double(Self.nativeRate), outputRate: outputRate,
            maxInputPerCall: maxInput)
    }

    // MARK: - Test seam (register recording; control-side toggle)

    func setRegisterRecordingEnabled(_ enabled: Bool) {
        registerRecordingEnabled = enabled
        if enabled {
            registerHead = 0
            registerCount = 0
        }
    }

    func recordedRegisterWrites() -> [(address: UInt16, data: UInt8)] {
        guard registerCount > 0 else { return [] }
        let start =
            (registerHead - registerCount + Self.registerRingCapacity)
            % Self.registerRingCapacity
        return (0..<registerCount).map {
            let e = registerRing[(start + $0) % Self.registerRingCapacity]
            return (address: e.address, data: e.data)
        }
    }

    /// Same recording with the chip index each write went to.
    func recordedRegisterWritesWithChipForTesting()
        -> [(chip: Int, address: UInt16, data: UInt8)]
    {
        guard registerCount > 0 else { return [] }
        let start =
            (registerHead - registerCount + Self.registerRingCapacity)
            % Self.registerRingCapacity
        return (0..<registerCount).map {
            let e = registerRing[(start + $0) % Self.registerRingCapacity]
            return (chip: Int(e.chip), address: e.address, data: e.data)
        }
    }

    func numChipsForTesting() -> Int { numChips }
    func isOriginalForTesting() -> Bool { isOriginal }

    public func setActiveArena(_ arena: PayloadArena?) {
        activeArena = arena
    }

    func bankCountsForTesting() -> (melodic: Int, percussion: Int) {
        (bankSet.melodicBanks.count, bankSet.percussionBanks.count)
    }
    private var lastAllocationOutcome: OPL3VoiceAllocator.Outcome = []

    func lastAllocationOutcomeForTesting() -> OPL3VoiceAllocator.Outcome {
        lastAllocationOutcome
    }

    private var lastAllocation: OPL3VoiceAllocator.Allocation?

    func lastAllocationForTesting() -> OPL3VoiceAllocator.Allocation? {
        lastAllocation
    }

    /// Silent-reclaim provider for the allocator: the chip's EG
    /// silent mask restricted to generated state. Excludes slots
    /// installed since the last generated chunk (dirty), deferred
    /// retriggers (pending KON), slots whose written KON differs
    /// from the generated snapshot, and rhythm-reserved channels
    /// 6...8 on chip 0. Reads only shadow state and never touches
    /// the allocator, so it is safe to call from inside noteOn
    /// under the allocator lock (Swift exclusivity: no allocator
    /// access here). The C mask itself returns 0 before the first
    /// generated frame and excludes pending 4op topology.
    private func silentMask(chip chipIndex: Int) -> UInt32 {
        guard chips.indices.contains(chipIndex) else { return 0 }
        var mask = cymf262_silent_mask(chips[chipIndex])
        mask &= ~dirtySinceGeneratedBits[chipIndex]
        mask &= ~pendingKonBits[chipIndex]
        mask &= ~(currentKonBits[chipIndex] ^ generatedKonBits[chipIndex])
        if chipIndex == 0 && rhythmEnabled {
            mask &= ~((UInt32(1) << 6) | (UInt32(1) << 7) | (UInt32(1) << 8))
        }
        return mask
    }

    /// Voices eaten since the last consume: dropped note-ons (no voice
    /// at all) plus stolen sounding voices. Written on the send path,
    /// drained on the render thread by EngineRenderCore's poll, which
    /// reads `droppedVoiceDiagnostic` only when the total is > 0.
    private let droppedVoiceCount = Atomic<UInt32>(0)
    private let stolenVoiceCount = Atomic<UInt32>(0)
    /// Whether the current consume period contained a steal (set in
    /// consume, read by droppedVoiceDiagnostic right after).
    private let stolenThisPeriod = Atomic<UInt32>(0)
    /// 1 once the one-per-song stolen diagnostic has been reported.
    private let stolenVoiceReported = Atomic<UInt32>(0)

    public func consumeDroppedVoiceCount() -> UInt32 {
        let dropped = droppedVoiceCount.exchange(0, ordering: .acquiring)
        let stolen = stolenVoiceCount.exchange(0, ordering: .acquiring)
        let orig =
            isOriginal ? (origDriver?.drainVoiceCounts() ?? 0) : 0
        stolenThisPeriod.store(stolen > 0 || orig > 0 ? 1 : 0, ordering: .relaxed)
        return dropped + stolen + orig
    }

    public var droppedVoiceDiagnostic: DiagnosticCode {
        if stolenThisPeriod.load(ordering: .relaxed) == 1,
            stolenVoiceReported.compareExchange(
                expected: 0, desired: 1, ordering: .acquiring
            ).exchanged
        {
            return .ymf262VoiceStolen
        }
        return .ymf262VoiceDropped
    }

    // MARK: - RT side (SequencerEngine / MIDIPlayerEngine-RT)

    public func reset(port: UInt8, standard: MIDIStandard) {
        guard configured, port == 0 else { return }
        if isOriginal {
            // Driver owns its channel state; rebuilding the
            // professional array here only allocates on the RT path.
            origDriver?.resetAll()
            // resetAll restores GM; the transport standard wins
            // for seek/loop bank replay.
            switch standard {
            case .gs:
                origDriver?.syncMIDIType(.rolandGS)
            case .xg:
                origDriver?.syncMIDIType(.yamahaXG)
            case .gm2:
                origDriver?.syncMIDIType(.generalMIDI2)
            case .gm1, .mt32:
                origDriver?.syncMIDIType(.generalMIDI)
            }
            masterVol.snapTo(1.0)
            clearTracking()
            mixPeak = (0, 0)
            return
        }
        doAllSoundOff()
        channelStates = Self.defaultChannelStates()
        masterVol.snapTo(1.0)
    }

    public func send(_ events: UnsafeBufferPointer<TimedBackendEvent>) {
        guard configured else { return }
        if isOriginal {
            sendOriginal(events)
            origDriver?.fillActiveCounts(&activeCounts)
            return
        }
        for timed in events {
            guard timed.port == 0, timed.channel < 16 else { continue }
            let ch = timed.channel
            switch timed.event {
            case .noteOn(let note, let velocity):
                if velocity == 0 {
                    noteOff(ch, note)
                } else {
                    noteOn(ch, note, velocity)
                }
            case .pitchBend(let value):
                channelStates[Int(ch)].bendValue = value
                applyBend(ch)
            case .channelPressure(let pressure):
                channelStates[Int(ch)].channelPressure = pressure
                writeDeepBits()
            case .pitchBendRange(let semitones, let cents):
                channelStates[Int(ch)].bendRangeSemitones = semitones
                channelStates[Int(ch)].bendRangeCents = cents
                applyBend(ch)
            case .noteOff(let note, _):
                noteOff(ch, note)
            case .controlChange(let controller, let value):
                controlChange(ch, controller, value)
            case .programChange(let program):
                channelStates[Int(ch)].program = program
            case .setDrumChannel(let isDrum):
                channelStates[Int(ch)].drum = isDrum
            case .polyPressure(let note, let pressure):
                applyPolyPressure(ch, note: note, pressure: pressure)
            case .selectPreset, .channelFineTuning,
                .channelCoarseTuning, .modDepthRange,
                .drumKeyParameter, .clearChannelDrumKeyParameters, .sysEx,
                .tuningSelect, .sf2Generator, .awe32Parameter, .nativeParametersClear:
                break  // Tuning/sysex events remain ignored by design.
            }
        }
    }

    /// Original-mode event routing: upstream `midiEvent` surface
    /// only. Events without an upstream counterpart are ignored.
    private func sendOriginal(_ events: UnsafeBufferPointer<TimedBackendEvent>) {
        guard let driver = origDriver else { return }
        var lastOffset: Int32? = nil
        for timed in events {
            guard timed.port == 0, timed.channel < 16 else { continue }
            // Upstream clears justChanged/duration after each
            // sequence-update batch. Batch boundaries here are
            // offset changes within the buffer plus the buffer
            // end, so a short note's off in a later batch/offset
            // releases instead of being swallowed (no long ring).
            if let lastOffset, timed.sampleOffset != lastOffset {
                driver.tickDurations()
            }
            lastOffset = timed.sampleOffset
            let ch = timed.channel
            switch timed.event {
            case .noteOn(let note, let velocity):
                if velocity == 0 {
                    driver.midiNoteOff(channel: ch, note: note)
                } else {
                    driver.midiNoteOn(channel: ch, note: note, velocity: velocity)
                }
            case .noteOff(let note, _):
                driver.midiNoteOff(channel: ch, note: note)
            case .pitchBend(let value):
                driver.midiPitchControl(
                    channel: ch, pitch: (Double(Int(value)) - 8192.0) / 8192.0)
            case .pitchBendRange(let semitones, _):
                // Upstream RPN 00 has no fine/cents component.
                driver.setBendRange(channel: ch, semitones: semitones)
            case .controlChange(let controller, let value):
                driver.midiControlChange(channel: ch, control: controller, value: value)
            case .programChange(let program):
                driver.midiProgramChange(channel: ch, patchNum: program)
            case .setDrumChannel:
                // No upstream counterpart: percussion is the ch9
                // default plus SysEx drum maps / XG CC0. Ignoring
                // the generic event avoids channels flipping in
                // and out of percussion behind the driver's back.
                break
            case .sysEx(let handle):
                if let activeArena {
                    driver.midiSysEx(activeArena[handle.slice])
                }
            case .selectPreset, .channelPressure, .polyPressure,
                .channelFineTuning, .channelCoarseTuning, .modDepthRange,
                .drumKeyParameter, .clearChannelDrumKeyParameters, .tuningSelect, .sf2Generator,
                .awe32Parameter, .nativeParametersClear:
                break
            }
        }
        if lastOffset != nil { driver.tickDurations() }
    }

    public func setMasterVolume(port: UInt8, _ linearGain: Float) {
        guard port == 0 else { return }
        masterVol.setTarget(linearGain)
    }

    public func setMasterTuning(port: UInt8, coarseSemitones: Int8, fineCents: Float) {}
    public func setEffectParameters(port: UInt8, _ params: EffectParameters) {}
    public func setOctaveTuning(port: UInt8, channel: UInt8, _ tuning: OctaveTuning) {}

    public func allNotesOff(port: UInt8?) {
        guard configured, port == nil || port == 0 else { return }
        if isOriginal {
            origDriver?.allNotesOff()
            origDriver?.fillActiveCounts(&activeCounts)
            return
        }
        _ = withAllocator { allocator.allNotesOff(channel: nil) }
        voiceScanScratch.removeAll(keepingCapacity: true)
        for slot in liveVoices.keys { voiceScanScratch.append(slot) }
        for slot in voiceScanScratch { releaseMelodicSlot(slot) }
        rhythmScanScratch.removeAll(keepingCapacity: true)
        for kind in rhythmLiveVoices.keys { rhythmScanScratch.append(kind) }
        for kind in rhythmScanScratch { releaseRhythmVoice(kind) }
        clearTracking()
    }

    public func allSoundOff(port: UInt8?) {
        guard configured, port == nil || port == 0 else { return }
        if isOriginal {
            origDriver?.allSoundOff()
            origDriver?.resetFilterState()
            origDriver?.fillActiveCounts(&activeCounts)
            mixPeak = (0, 0)
            return
        }
        doAllSoundOff()
    }

    /// Advance gliding voices by one block (Rust per-sample glide at
    /// block rate): step = blockSeconds / max(seconds, 0.005) * 12
    /// semitones, seconds = (CC5 / 127) * 0.8. Bend/poly apply on top
    /// of the glide position every block.
    private func stepGlides(frameCount: Int) {
        let blockSeconds = Double(frameCount) / Double(max(deviceSampleRate, 1))
        voiceScanScratch.removeAll(keepingCapacity: true)
        for (slot, voice) in liveVoices where voice.gliding {
            voiceScanScratch.append(slot)
        }
        // Pass 0 advances independent voices; pass 1 syncs true-4op
        // partners from their already-advanced masters (no second
        // pitch computation for the same sounding pitch).
        for pass in 0...1 {
            for slot in voiceScanScratch {
                guard var voice = liveVoices[slot] else { continue }
                if (pass == 1) != voice.isFourOperatorPartner { continue }
                if pass == 1, syncGlideFromMaster(slot, &voice) {
                    liveVoices[slot] = voice
                    continue
                }
                let state = channelStates[Int(voice.midiChannel)]
                advanceGlide(&voice, state: state, blockSeconds: blockSeconds)
                let effective =
                    effectiveBase(voice) + state.bendSemitones
                    + voice.polyCents / 100
                let plan = OPL3RegisterPlan.foldedPitch(midiNote: effective)
                if plan.block != voice.block || plan.fnum != voice.fnum
                    || plan.octaveFold != voice.octaveFold
                {
                    applyPitchPlan(slot: slot, voice: &voice, plan: plan)
                }
                liveVoices[slot] = voice
            }
        }
    }

    public func render(
        left: UnsafeMutablePointer<Float>, right: UnsafeMutablePointer<Float>,
        frameCount: Int
    ) {
        guard frameCount > 0 else { return }
        precondition(frameCount <= Self.maxBlockFrames, "block exceeds 4096 (E17 contract)")
        guard configured, let resamplerL, let resamplerR else {
            left.initialize(repeating: 0, count: frameCount)
            right.initialize(repeating: 0, count: frameCount)
            return
        }
        if isOriginal, let driver = origDriver {
            driver.fillActiveCounts(&activeCounts)
            driver.generate(
                left: left, right: right, frameCount: frameCount
            ) {
                Double(self.masterVol.next())
            }
            var peakL: Float = 0
            var peakR: Float = 0
            for i in 0..<frameCount {
                peakL = max(peakL, abs(left[i]))
                peakR = max(peakR, abs(right[i]))
            }
            mixPeak = (peakL, peakR)
            return
        }
        withAllocator {
            allocator.advance(
                byNativeSamples: max(
                    resamplerL.inputNeeded(forOutputs: frameCount),
                    resamplerR.inputNeeded(forOutputs: frameCount)))
        }
        if glidingCount > 0 {
            stepGlides(frameCount: frameCount)
        }
        let needed = max(
            resamplerL.inputNeeded(forOutputs: frameCount),
            resamplerR.inputNeeded(forOutputs: frameCount))
        var producedL = 0
        var producedR = 0
        var remaining = needed
        // Deferred retriggers fire after exactly one generated
        // off-sample: split the first chunk to a single native
        // sample (total generated samples unchanged), then apply
        // the latest KON/BD. A zero-input render (needed == 0)
        // never enters the loop and preserves the pending state.
        let deferred = hasPendingKeyOns
        var firedDeferred = false
        while remaining > 0 {
            var chunk = min(remaining, Self.maxBlockFrames)
            if deferred && !firedDeferred { chunk = 1 }
            remaining -= chunk
            for i in 0..<chunk {
                chipMixL[i] = 0
                chipMixR[i] = 0
            }
            for (chipIndex, chip) in chips.enumerated() {
                generatedKonBits[chipIndex] = currentKonBits[chipIndex]
                if chipIndex == 0 {
                    generatedBdTriggerBits = currentBdTriggerBits
                }
                chipOutL.withUnsafeMutableBufferPointer { lp in
                    chipOutR.withUnsafeMutableBufferPointer { rp in
                        cymf262_generate(chip, lp.baseAddress, rp.baseAddress, UInt32(chunk))
                    }
                }
                for i in 0..<chunk {
                    chipMixL[i] &+= chipOutL[i]
                    chipMixR[i] &+= chipOutR[i]
                }
            }
            // This chunk generated with the new 0x104 topology in
            // effect; deferred KONs may now fire (below).
            for i in chips.indices { fouropPendingBits[i] = 0 }
            producedL += chipMixL.withUnsafeBufferPointer { src in
                resamplerL.process(
                    src.baseAddress!, count: chunk, into: left + producedL,
                    capacity: frameCount - producedL)
            }
            producedR += chipMixR.withUnsafeBufferPointer { src in
                resamplerR.process(
                    src.baseAddress!, count: chunk, into: right + producedR,
                    capacity: frameCount - producedR)
            }
            if deferred && !firedDeferred {
                firePendingKeyOns()
                firedDeferred = true
            }
        }
        if needed > 0 {
            // Every installed slot has now been generated at least
            // once in this render; fresh-key exclusion lifts. (A
            // just-fired deferred retrigger whose on-sample is not
            // yet generated stays excluded via current^generated.)
            for i in dirtySinceGeneratedBits.indices { dirtySinceGeneratedBits[i] = 0 }
        }
        if producedL < frameCount {
            (left + producedL).initialize(repeating: 0, count: frameCount - producedL)
        }
        if producedR < frameCount {
            (right + producedR).initialize(repeating: 0, count: frameCount - producedR)
        }
        let calibration = Self.calibrationGain
        var peakL: Float = 0
        var peakR: Float = 0
        if usesBuiltinBankModel {
            // ymfmidi generate(): gain first (updateMIDI), then the
            // 5 Hz HP per output sample — zero-filled tail samples
            // included, so the state decays exactly like upstream.
            for i in 0..<frameCount {
                peakL = max(peakL, abs(left[i]))
                peakR = max(peakR, abs(right[i]))
                let gain = masterVol.next() * calibration
                let inL = left[i] * gain
                let inR = right[i] * gain
                let prevInL = hpLastInL
                let prevInR = hpLastInR
                hpLastOutL = hpCoef * (hpLastOutL + inL - prevInL)
                hpLastOutR = hpCoef * (hpLastOutR + inR - prevInR)
                hpLastInL = inL
                hpLastInR = inR
                if inL == 0 && prevInL == 0 && abs(hpLastOutL) < Self.hpFlushEpsilon {
                    hpLastOutL = 0
                }
                if inR == 0 && prevInR == 0 && abs(hpLastOutR) < Self.hpFlushEpsilon {
                    hpLastOutR = 0
                }
                left[i] = hpLastOutL
                right[i] = hpLastOutR
            }
        } else {
            for i in 0..<frameCount {
                peakL = max(peakL, abs(left[i]))
                peakR = max(peakR, abs(right[i]))
                let gain = masterVol.next() * calibration
                left[i] *= gain
                right[i] *= gain
            }
        }
        mixPeak = (peakL, peakR)
    }

    public func peak(port: UInt8, channel: UInt8) -> (l: Float, r: Float) {
        guard port == 0, channel < Self.channelCount else { return (0, 0) }
        return activeCounts[Int(channel)] > 0 ? mixPeak : (0, 0)
    }

    /// Pitch base before bend/poly: the glide position while gliding.
    private func effectiveBase(_ voice: LiveVoice) -> Double {
        voice.gliding ? voice.glideNow : voice.baseTarget
    }

    /// Advance one voice's glide by one block (see stepGlides).
    private func advanceGlide(
        _ voice: inout LiveVoice, state: ChannelState, blockSeconds: Double
    ) {
        if !state.portamento || state.portamentoTime == 0 {
            if voice.gliding {
                voice.gliding = false
                glidingCount -= 1
            }
            voice.glideNow = voice.baseTarget
            return
        }
        let seconds = max(Double(state.portamentoTime) / 127 * 0.8, 0.005)
        let step = blockSeconds / seconds * 12
        if voice.glideNow < voice.baseTarget {
            voice.glideNow = min(voice.baseTarget, voice.glideNow + step)
        } else {
            voice.glideNow = max(voice.baseTarget, voice.glideNow - step)
        }
        if abs(voice.glideNow - voice.baseTarget) < 1e-9, voice.gliding {
            voice.gliding = false
            glidingCount -= 1
        }
    }

    /// Apply one folded-pitch plan to a voice: rewrite the operator
    /// multipliers (statelessly, from the original avekf bytes) only
    /// when the fold count changes, then write A0/B0. A pending
    /// deferred retrigger stays pending (key-on bit withheld) until
    /// firePendingKeyOns; the slot's latest block/fnum are already
    /// stored so the deferred fire uses them.
    private func applyPitchPlan(
        slot: OPL3VoiceAllocator.Slot, voice: inout LiveVoice,
        plan: (block: Int, fnum: Int, octaveFold: Int)
    ) {
        if plan.octaveFold != voice.octaveFold {
            voice.octaveFold = plan.octaveFold
            let chip = chips[slot.chip]
            let count = min(Int(voice.avekfOriginals.count), Int(voice.levelRegisters.count))
            for index in 0..<count {
                writeReg(
                    chip, UInt16(voice.levelRegisters[index] - 0x20),
                    OPL3RegisterPlan.foldedAvekf(
                        voice.avekfOriginals[index], octaveFold: plan.octaveFold))
            }
        }
        voice.block = plan.block
        voice.fnum = plan.fnum
        writeKeyOn(
            slot: slot, block: plan.block, fnum: plan.fnum, on: !isPendingKon(slot))
    }

    private func fourMasterSlot(of slot: OPL3VoiceAllocator.Slot)
        -> OPL3VoiceAllocator.Slot
    {
        OPL3VoiceAllocator.Slot(chip: slot.chip, channel: slot.channel - 3)
    }

    /// Sync a true-4op partner's pitch from its (already updated)
    /// master: same block/fnum/fold, no recomputation and no
    /// multiplier rewrite (the master covers all four operators).
    /// Returns false only if the master is somehow gone.
    private func syncPitchFromMaster(
        _ slot: OPL3VoiceAllocator.Slot, _ voice: inout LiveVoice
    ) -> Bool {
        guard voice.isFourOperatorPartner,
            let master = liveVoices[fourMasterSlot(of: slot)]
        else { return false }
        voice.block = master.block
        voice.fnum = master.fnum
        voice.octaveFold = master.octaveFold
        writeKeyOn(
            slot: slot, block: master.block, fnum: master.fnum,
            on: !isPendingKon(slot))
        return true
    }

    private func syncGlideFromMaster(
        _ slot: OPL3VoiceAllocator.Slot, _ voice: inout LiveVoice
    ) -> Bool {
        guard voice.isFourOperatorPartner,
            let master = liveVoices[fourMasterSlot(of: slot)]
        else { return false }
        let wasGliding = voice.gliding
        voice.glideNow = master.glideNow
        voice.gliding = master.gliding
        if wasGliding, !voice.gliding { glidingCount -= 1 }
        voice.block = master.block
        voice.fnum = master.fnum
        voice.octaveFold = master.octaveFold
        writeKeyOn(
            slot: slot, block: master.block, fnum: master.fnum,
            on: !isPendingKon(slot))
        return true
    }

    /// Re-apply the channel's current bend to its sounding voices.
    private func applyBend(_ ch: UInt8) {
        let bend = channelStates[Int(ch)].bendSemitones
        voiceScanScratch.removeAll(keepingCapacity: true)
        // Sounding melodic voices only (liveVoices membership is the
        // proof of life; channel+note active bits are not). Rhythm
        // voices are keyed via BD and never take melodic key-on writes.
        for (slot, voice) in liveVoices where voice.midiChannel == ch {
            voiceScanScratch.append(slot)
        }
        for pass in 0...1 {
            for slot in voiceScanScratch {
                guard var voice = liveVoices[slot] else { continue }
                if (pass == 1) != voice.isFourOperatorPartner { continue }
                if pass == 1, syncPitchFromMaster(slot, &voice) {
                    liveVoices[slot] = voice
                    continue
                }
                let plan = OPL3RegisterPlan.foldedPitch(
                    midiNote: effectiveBase(voice) + bend + voice.polyCents / 100)
                applyPitchPlan(slot: slot, voice: &voice, plan: plan)
                liveVoices[slot] = voice
            }
        }
    }

    /// Poly pressure -> per-voice detune (max +100 cents).
    /// [INFERENCE] OPL3 has no per-voice LFO depth register (spec §5
    /// "mod depth 微調"); a static detune is the closest audible
    /// mapping without per-voice LFOs.
    private func applyPolyPressure(_ ch: UInt8, note: UInt8, pressure: UInt8) {
        voiceScanScratch.removeAll(keepingCapacity: true)
        for (slot, voice) in liveVoices
        where voice.midiChannel == ch && voice.note == note {
            voiceScanScratch.append(slot)
        }
        let cents = Double(pressure) / 127 * 100
        for pass in 0...1 {
            for slot in voiceScanScratch {
                guard var voice = liveVoices[slot] else { continue }
                if (pass == 1) != voice.isFourOperatorPartner { continue }
                if pass == 1, voice.isFourOperatorPartner,
                    let master = liveVoices[fourMasterSlot(of: slot)]
                {
                    voice.polyCents = master.polyCents
                    _ = syncPitchFromMaster(slot, &voice)
                    liveVoices[slot] = voice
                    continue
                }
                voice.polyCents = cents
                let bend = channelStates[Int(ch)].bendSemitones
                let plan = OPL3RegisterPlan.foldedPitch(
                    midiNote: effectiveBase(voice) + bend + voice.polyCents / 100)
                applyPitchPlan(slot: slot, voice: &voice, plan: plan)
                liveVoices[slot] = voice
            }
        }
    }

    // MARK: - Private RT helpers (zero-alloc)

    private func writeReg(_ chip: OpaquePointer, _ address: UInt16, _ data: UInt8) {
        cymf262_write(chip, address, data)
        if registerRecordingEnabled {
            // Chip index is resolved only while recording (test seam).
            let chipIndex = chips.firstIndex(where: { $0 == chip }) ?? 0
            registerRing[registerHead] = (chip: UInt8(chipIndex), address: address, data: data)
            registerHead = (registerHead + 1) % Self.registerRingCapacity
            registerCount = min(registerCount + 1, Self.registerRingCapacity)
        }
    }

    private func resetKeyTracking() {
        for i in currentKonBits.indices {
            currentKonBits[i] = 0
            generatedKonBits[i] = 0
            pendingKonBits[i] = 0
            dirtySinceGeneratedBits[i] = 0
            fouropPendingBits[i] = 0
        }
        currentBdTriggerBits = 0
        generatedBdTriggerBits = 0
        pendingBdBits = 0
    }

    // Slot chips are allocator-issued (0..<chipCount, chipCount is
    // clamped to the 12-entry shadow arrays), so no bounds checks here.
    private func isPendingKon(_ slot: OPL3VoiceAllocator.Slot) -> Bool {
        pendingKonBits[slot.chip] & (UInt32(1) << UInt32(slot.channel)) != 0
    }

    private func cancelPendingKon(_ slot: OPL3VoiceAllocator.Slot) {
        pendingKonBits[slot.chip] &= ~(UInt32(1) << UInt32(slot.channel))
    }

    /// Write A0/B0 for one physical channel and mirror the KON bit
    /// into the current shadow. Pitch writes for a voice with a
    /// deferred retrigger must pass `on: false` (callers use
    /// `!isPendingKon(slot)`) so bend/poly/glide never fire it
    /// before the off-sample has been generated.
    private func writeKeyOn(
        slot: OPL3VoiceAllocator.Slot, block: Int, fnum: Int, on: Bool
    ) {
        // Direct A0/B0 writes (identical encoding to
        // OPL3RegisterPlan.keyOnWrites/keyOffWrites) to keep the
        // render-time deferred fire allocation-free.
        let base = OPL3RegisterPlan.channelOffset(slot.channel)
        let chip = chips[slot.chip]
        writeReg(chip, UInt16(0xA0 + base), UInt8(fnum & 0xFF))
        var b0 = UInt8(((block & 7) << 2) | ((fnum >> 8) & 0x03))
        if on { b0 |= 0x20 }
        writeReg(chip, UInt16(0xB0 + base), b0)
        let bit = UInt32(1) << UInt32(slot.channel)
        if on { currentKonBits[slot.chip] |= bit } else { currentKonBits[slot.chip] &= ~bit }
    }

    private func keyOff(_ slot: OPL3VoiceAllocator.Slot) {
        guard let live = liveVoices[slot] else { return }
        writeKeyOn(slot: slot, block: live.block, fnum: live.fnum, on: false)
    }

    private func writeBdChip0() {
        guard !chips.isEmpty else { return }
        writeReg(chips[0], 0xBD, bdByte(chipIndex: 0, trigger: currentBdTriggerBits))
    }

    /// Fire every deferred retrigger after its one generated
    /// off-sample: melodic KON uses each live voice's latest
    /// block/fnum (bend/poly/glide may have advanced it while
    /// pending); rhythm sets the pending BD bit(s).
    private func firePendingKeyOns() {
        for chipIndex in chips.indices {
            let pending = pendingKonBits[chipIndex]
            guard pending != 0 else { continue }
            pendingKonBits[chipIndex] = 0
            for channel in 0..<18 where pending & (UInt32(1) << UInt32(channel)) != 0 {
                let slot = OPL3VoiceAllocator.Slot(chip: chipIndex, channel: channel)
                guard let voice = liveVoices[slot] else { continue }
                writeKeyOn(slot: slot, block: voice.block, fnum: voice.fnum, on: true)
            }
        }
        if pendingBdBits != 0 {
            currentBdTriggerBits |= pendingBdBits
            pendingBdBits = 0
            writeBdChip0()
        }
    }

    private var hasPendingKeyOns: Bool {
        if pendingBdBits != 0 { return true }
        for chipIndex in chips.indices {
            if pendingKonBits[chipIndex] != 0 { return true }
        }
        return false
    }

    /// BD trigger (ymfm restarts envelopes only on off->on edges):
    /// if the bit was on at the last generated sample, clear it now
    /// and defer the set by one native sample; otherwise set it
    /// immediately (fresh hit, or the off state was generated).
    private func rhythmTrigger(_ kind: OPL3RhythmKind) {
        let bit = kind.bdBit
        rhythmKeyBits |= bit
        if generatedBdTriggerBits & bit != 0 {
            currentBdTriggerBits &= ~bit
            pendingBdBits |= bit
        } else {
            pendingBdBits &= ~bit
            currentBdTriggerBits |= bit
        }
        writeBdChip0()
    }

    private func rhythmRelease(_ kind: OPL3RhythmKind) {
        guard rhythmKeyBits & kind.bdBit != 0 else { return }
        rhythmKeyBits &= ~kind.bdBit
        pendingBdBits &= ~kind.bdBit
        currentBdTriggerBits &= ~kind.bdBit
        writeBdChip0()
    }

    /// Reset tail-owner tables in place (fixed preallocation kept).
    private func resetTailOwners() {
        for i in melodicTailOwners.indices { melodicTailOwners[i] = -1 }
        for i in rhythmTailOwners.indices { rhythmTailOwners[i] = -1 }
    }

    private func rhythmKindIndex(_ kind: OPL3RhythmKind) -> Int {
        switch kind {
        case .bassDrum: return 0
        case .snare: return 1
        case .tomTom: return 2
        case .cymbal: return 3
        case .hiHat: return 4
        }
    }

    /// Release one sounding melodic voice: arm allocator koff
    /// protection, stop glide bookkeeping, B0 key-off, then leave
    /// the sounding set. The chip envelope keeps ringing the tail
    /// (recorded in melodicTailOwners for CC120); no bend/poly/
    /// glide scan can ever re-key-on this slot again.
    private func releaseMelodicSlot(_ slot: OPL3VoiceAllocator.Slot) {
        guard let live = liveVoices[slot] else { return }
        let samples = Int(live.delayOffMs) * Self.nativeRate / 1000
        withAllocator { allocator.setKoff(slot: slot, samples: samples) }
        if live.gliding { glidingCount -= 1 }
        keyOff(slot)
        cancelPendingKon(slot)
        liveVoices[slot] = nil
        melodicTailOwners[slot.chip * 18 + slot.channel] = Int8(live.midiChannel)
    }

    /// Release one sounding rhythm voice by kind (never by physical
    /// slot, which a second kind may share): clear its BD bit and
    /// record the tail owner.
    private func releaseRhythmVoice(_ kind: OPL3RhythmKind) {
        guard let live = rhythmLiveVoices[kind] else { return }
        rhythmRelease(kind)
        rhythmLiveVoices[kind] = nil
        rhythmTailOwners[rhythmKindIndex(kind)] = Int8(live.midiChannel)
    }

    private func hasSoundingVoice(channel: UInt8, note: UInt8) -> Bool {
        for voice in liveVoices.values
        where voice.midiChannel == channel && voice.note == note { return true }
        for voice in rhythmLiveVoices.values
        where voice.midiChannel == channel && voice.note == note { return true }
        return false
    }

    /// Clear active/held bits for a note with no sounding voice left
    /// (stolen, sound-off, ...). A same-note replacement keeps them.
    private func clearBookkeepingIfNoSoundingVoice(_ ch: UInt8, _ note: UInt8) {
        guard !hasSoundingVoice(channel: ch, note: note) else { return }
        clearActive(ch, note)
        heldNotes[Int(ch)][Int(note)] = false
    }

    /// An evicted slot was taken away from its previous owner:
    /// key it off, drop its bookkeeping unless a same-note voice
    /// still sounds, and forget its tail only when the slot itself
    /// is the new slot/partner (direct comparison, no array). A
    /// freed 4-op partner keeps its tail until later reuse.
    private func handleEvictedSlot(
        _ slot: OPL3VoiceAllocator.Slot, rhythmKind: OPL3RhythmKind?,
        newSlot: OPL3VoiceAllocator.Slot, newPartner: OPL3VoiceAllocator.Slot?
    ) {
        let repurposed = slot == newSlot || slot == newPartner
        if let rhythmKind {
            if let voice = rhythmLiveVoices[rhythmKind] {
                let ch = voice.midiChannel
                let note = voice.note
                releaseRhythmVoice(rhythmKind)
                if repurposed {
                    rhythmTailOwners[rhythmKindIndex(rhythmKind)] = -1
                }
                clearBookkeepingIfNoSoundingVoice(ch, note)
            } else if repurposed {
                rhythmTailOwners[rhythmKindIndex(rhythmKind)] = -1
            }
            return
        }
        if let voice = liveVoices[slot] {
            let ch = voice.midiChannel
            let note = voice.note
            releaseMelodicSlot(slot)
            if repurposed { melodicTailOwners[slot.chip * 18 + slot.channel] = -1 }
            clearBookkeepingIfNoSoundingVoice(ch, note)
        } else if repurposed {
            melodicTailOwners[slot.chip * 18 + slot.channel] = -1
        }
    }

    /// CC120 Sound Off for one channel: first release its sounding
    /// voices normally (koff + key-off / BD-bit clear, which also
    /// records the tails), then mute every tail of the channel in
    /// one pass. Melodic tails sit on their own physical channel,
    /// so clearing C0 output bits is instant digital silence.
    /// Rhythm kinds share C registers with a sibling drum, so they
    /// mute only their own operators (TL=63, derived from the kind)
    /// instead. Other channels/chips/controllers are untouched.
    private func channelAllSoundOff(_ ch: UInt8) {
        _ = withAllocator { allocator.allNotesOff(channel: ch) }
        voiceScanScratch.removeAll(keepingCapacity: true)
        for (slot, voice) in liveVoices where voice.midiChannel == ch {
            voiceScanScratch.append(slot)
        }
        for slot in voiceScanScratch { releaseMelodicSlot(slot) }
        rhythmScanScratch.removeAll(keepingCapacity: true)
        for (kind, voice) in rhythmLiveVoices where voice.midiChannel == ch {
            rhythmScanScratch.append(kind)
        }
        for kind in rhythmScanScratch { releaseRhythmVoice(kind) }
        let owner = Int8(ch)
        for chip in chips.indices {
            for channel in 0..<18 where melodicTailOwners[chip * 18 + channel] == owner {
                writeReg(
                    chips[chip],
                    UInt16(0xC0 + OPL3RegisterPlan.channelOffset(channel)), 0)
            }
        }
        for kind in OPL3RhythmKind.allCases
        where rhythmTailOwners[rhythmKindIndex(kind)] == owner {
            for index in 0..<OPL3RegisterPlan.rhythmOperatorCount(kind) {
                let spec = OPL3RegisterPlan.rhythmOperatorSpec(kind, index: index)
                let reg = OPL3RegisterPlan.register(opnum: spec.opnum, kind: .level)
                writeReg(chips[0], UInt16(reg), 0x3F)
            }
        }
        for note in 0..<Self.keyCount {
            clearActive(ch, UInt8(note))
            heldNotes[Int(ch)][note] = false
        }
    }

    /// Highest currently held note on a channel (portamento source,
    /// Rust channel_last_note semantics).
    private func highestHeldNote(on ch: UInt8) -> UInt8? {
        for note in stride(from: 127, through: 0, by: -1) where isActive(ch, UInt8(note)) {
            return UInt8(note)
        }
        return nil
    }

    /// Glide start for one voice (Rust rules): from the channel's
    /// last held note, or — on a retrigger — the old voice's current
    /// raw glide position (its absolute position minus its own
    /// shift), so the new voice's shift applies throughout the glide.
    private func glideStart(
        shift: Double, old: LiveVoice?, retrigger: Bool, state: ChannelState,
        baseNote: Double, channel ch: UInt8
    ) -> (glideNow: Double, gliding: Bool) {
        let target = baseNote + shift
        guard state.portamento, state.portamentoTime > 0 else {
            return (glideNow: target, gliding: false)
        }
        let rawStart: Double
        if retrigger, let old {
            rawStart = (old.gliding ? old.glideNow : old.baseTarget) - old.pitchShift
        } else if let from = highestHeldNote(on: ch) {
            rawStart = Double(from)
        } else {
            rawStart = baseNote
        }
        let start = rawStart + shift
        return (glideNow: start, gliding: abs(start - target) > 0.001)
    }

    /// Prepare a slot for a new melodic voice: glide bookkeeping,
    /// tail-owner reset, and the deferred-retrigger decision. A slot
    /// whose KON was on at the last generated sample needs a fresh
    /// off->on edge, so its key-on is deferred by one native sample
    /// in render; fresh slots key on immediately. Decided from the
    /// generated snapshot, not the allocation outcome. The caller
    /// stores the voice after applying pitch (single store).
    private func prepareSlotForInstall(slot: OPL3VoiceAllocator.Slot, voice: LiveVoice) {
        if let old = liveVoices[slot], old.gliding { glidingCount -= 1 }
        if voice.gliding { glidingCount += 1 }
        melodicTailOwners[slot.chip * 18 + slot.channel] = -1
        let bit = UInt32(1) << UInt32(slot.channel)
        dirtySinceGeneratedBits[slot.chip] |= bit
        // A slot whose pair topology changed must also wait for the
        // new 0x104 mapping: one generated native sample remaps the
        // operators before KON (free pseudo halves may sit on any
        // chip/pair, incl. a former true-4op half).
        if generatedKonBits[slot.chip] & bit != 0 || fouropTopologyPending(slot: slot) {
            pendingKonBits[slot.chip] |= bit
        } else {
            pendingKonBits[slot.chip] &= ~bit
        }
    }

    /// Install a voice and apply its pitch (computed once here).
    private func installAndPitch(
        slot: OPL3VoiceAllocator.Slot, voice: LiveVoice, effectiveNote: Double
    ) -> (block: Int, fnum: Int, octaveFold: Int) {
        prepareSlotForInstall(slot: slot, voice: voice)
        var installed = voice
        let plan = OPL3RegisterPlan.foldedPitch(midiNote: effectiveNote)
        applyPitchPlan(slot: slot, voice: &installed, plan: plan)
        liveVoices[slot] = installed
        return plan
    }

    /// Install a voice with an already-computed plan (true-4op
    /// partner: same sounding pitch as its master).
    private func installAndPitch(
        slot: OPL3VoiceAllocator.Slot, voice: LiveVoice,
        plan: (block: Int, fnum: Int, octaveFold: Int)
    ) {
        prepareSlotForInstall(slot: slot, voice: voice)
        var installed = voice
        applyPitchPlan(slot: slot, voice: &installed, plan: plan)
        liveVoices[slot] = installed
    }

    /// Builtin instrument resolution (ymfmidi `findPatch`): blank
    /// slots are absent from the patch map upstream, so lookup falls
    /// back to bank (0,0), then to program/note 0. Melodic banks are
    /// found by the (MSB, LSB) pair — on the DMXOPL bank this is
    /// equivalent to ymfmidi's single-byte key (GS banks carry MSB,
    /// XG banks LSB, never both). Percussion kits are selected by
    /// the drum channel's program number (LSB 16 = Power Kit,
    /// 25 = TR-808 Kit in the bundled bank), not by CC0/CC32.
    private func builtinInstrument(state: ChannelState, note: UInt8) -> WOPLInstrument? {
        func sounding(_ bank: WOPLBank?, program: UInt8) -> WOPLInstrument? {
            guard let inst = bank?.instrument(program: program), !inst.isBlank else {
                return nil
            }
            return inst
        }
        if state.drum {
            let kit =
                bankSet.percussionBanks.first(where: { $0.msb == 0 && $0.lsb == state.program })
                ?? bankSet.percussionBanks.first(where: { $0.msb == 0 && $0.lsb == 0 })
                ?? bankSet.percussionBanks.first
            if let inst = sounding(kit, program: note) { return inst }
            let bank0 =
                bankSet.percussionBanks.first(where: { $0.msb == 0 && $0.lsb == 0 })
                ?? bankSet.percussionBanks.first
            return sounding(bank0, program: note) ?? sounding(bank0, program: 0)
        }
        let bank = bankSet.melodicBank(msb: state.msb, lsb: state.lsb)
        if let inst = sounding(bank, program: state.program) { return inst }
        let bank0 =
            bankSet.melodicBanks.first(where: { $0.msb == 0 && $0.lsb == 0 })
            ?? bankSet.melodicBanks.first
        return sounding(bank0, program: state.program) ?? sounding(bank0, program: 0)
    }

    private func noteOn(_ ch: UInt8, _ note: UInt8, _ velocity: UInt8) {
        let wasHeld = heldNotes[Int(ch)][Int(note)]
        heldNotes[Int(ch)][Int(note)] = false
        let state = channelStates[Int(ch)]
        let ast = state
        let instrument: WOPLInstrument?
        if usesBuiltinBankModel {
            instrument = builtinInstrument(state: ast, note: note)
        } else if ast.drum {
            instrument = bankSet.percussionBank(msb: ast.msb, lsb: ast.lsb)?
                .instrument(program: note)
        } else {
            instrument = bankSet.melodicBank(msb: ast.msb, lsb: ast.lsb)?
                .instrument(program: ast.program)
        }
        guard let instrument else { return }
        // Blank instrument (custom banks only; the builtin resolver
        // returns nil instead): dummy active note only — no slot, no
        // registers, no eviction. markActive keeps
        // note-off / sustain-pedal release and portamento source
        // working; a voice already sounding this note is untouched,
        // so its later release still runs normally.
        if instrument.isBlank {
            // Restore the pedal-held flag: a still-sounding voice on
            // this note must still release when the pedal lifts.
            heldNotes[Int(ch)][Int(note)] = wasHeld
            markActive(ch, note)
            return
        }
        let instrumentKey =
            (ast.drum ? 0x20_0000 : 0) | (Int(ast.msb) << 14) | (Int(ast.lsb) << 7)
            | Int(ast.drum ? note : ast.program)
        let rhythmKind: OPL3RhythmKind? =
            (rhythmEnabled && ast.drum)
            ? instrument.rhythmKind.map { wopl in
                switch wopl {
                case .bassDrum: return .bassDrum
                case .snare: return .snare
                case .tomTom: return .tomTom
                case .cymbal: return .cymbal
                case .hiHat: return .hiHat
                }
            } : nil
        // Pseudo-4op (WOPL flags 4op|pseudo) sounds as two independent
        // 2-op voices on arbitrary slots (.pseudoFourOperator: any
        // two slots, possibly across chips); the allocator degrades
        // it to a single 2-op voice when no second slot is available.
        let kind: OPL3VoiceAllocator.Kind =
            rhythmKind.map { .rhythm($0) }
            ?? (instrument.kind == .twoOperator
                ? .twoOperator
                : (instrument.kind == .pseudoFourOperator
                    ? .pseudoFourOperator : .fourOperator))
        // New-note steal hint (existing levelHint model; also stamped
        // via setLevelHint after install below).
        let incomingLevel = levelHint(
            effectiveVelocity: effectiveVelocity(for: instrument, velocity: velocity), state: ast)
        guard
            let alloc = withAllocator({
                allocator.noteOn(
                    channel: ch, key: note, kind: kind, instrumentKey: instrumentKey,
                    incomingLevel: incomingLevel,
                    // Synchronous, nonescaping: a weak capture boxes every note in Debug.
                    silentMask: { chipIndex in self.silentMask(chip: chipIndex) })
            })
        else {
            droppedVoiceCount.wrappingAdd(1, ordering: .relaxed)
            return
        }
        lastAllocation = alloc
        for evicted in alloc.evicted {
            handleEvictedSlot(
                evicted, rhythmKind: rhythmKind, newSlot: alloc.slot,
                newPartner: alloc.partner)
        }
        let chip = chips[alloc.slot.chip]
        if let rhythmKind {
            noteOnRhythm(
                kind: rhythmKind, alloc: alloc, chip: chip, instrument: instrument,
                state: ast, channel: ch, note: note, velocity: velocity)
            withAllocator {
                allocator.setInstrumentKey(slot: alloc.slot, instrumentKey)
                if let partner = alloc.partner {
                    allocator.setInstrumentKey(slot: partner, instrumentKey)
                }
            }
            if alloc.outcome.contains(.stolen) {
                stolenVoiceCount.wrappingAdd(1, ordering: .relaxed)
            }
            lastAllocationOutcome = alloc.outcome
            return
        }
        let paired =
            alloc.partner != nil
            && !alloc.outcome.contains(.degradedToTwoOperator)
        let trueFour = paired && instrument.kind == .fourOperator
        let pseudoFour = paired && instrument.kind == .pseudoFourOperator
        if trueFour {
            let byte = OPL3RegisterPlan.fourOperatorByte(
                current: fouropBytes[alloc.slot.chip],
                masterChannel: alloc.slot.channel, enabled: true)
            if byte != fouropBytes[alloc.slot.chip] {
                fouropBytes[alloc.slot.chip] = byte
                writeReg(chip, 0x104, byte)
                if let mask = fourOperatorMask(forChannel: alloc.slot.channel) {
                    fouropPendingBits[alloc.slot.chip] |= mask
                }
            }
        } else {
            // A single (2-op/degraded) voice, and each independent
            // half of a pseudo-4op pair, must clear that pair's
            // 0x104 bit on its own chip (other pairs preserved); a
            // stale set bit would chain the voice into that chip's
            // partner operators. A free pseudo partner may sit on
            // another chip and in another pair, so both halves clear
            // their own (chip, pair) bit.
            clearFourOperatorBit(slot: alloc.slot)
            if pseudoFour, let partner = alloc.partner {
                clearFourOperatorBit(slot: partner)
            }
        }
        let panOutputs = panOutputs(for: ast.pan)
        // Scale flags (shared by both models, see ailScaleFlags):
        // true 4-op uses the coupled table; 2-op and each pseudo-4op
        // half use their own pair's FM/AM flags. TL magnitudes come
        // from the current bank's model inside ailTlOffsets.
        let ail = ailTlOffsets(
            for: instrument, velocity: velocity, state: ast, fourOperator: trueFour)
        OPL3RegisterPlan.instrumentWrites(
            instrument: instrument, channel: alloc.slot.channel,
            fourOperator: trueFour, outputLeft: panOutputs.left,
            outputRight: panOutputs.right, tlOffsets: tlOffsetScratch, secondVoice: nil,
            write: { address, data in writeReg(chip, UInt16(address), data) })
        if pseudoFour, let partner = alloc.partner {
            // Second voice writes go to the partner's own chip (may
            // differ from the master chip for a free pseudo pair).
            let partnerChip = chips[partner.chip]
            OPL3RegisterPlan.pseudoSecondVoiceWrites(
                instrument: instrument, channel: partner.channel,
                outputLeft: panOutputs.left, outputRight: panOutputs.right,
                tlOffsets: tlOffsetScratch,
                write: { address, data in
                    writeReg(partnerChip, UInt16(address), data)
                })
        }
        // Rust engine alignment (engine.rs:804): on the drum channel the
        // patch's fixed note wins even without the fixed-pitch flag.
        // resolvedFixedNote wraps values > 127 down by 128 (upstream).
        let baseNote: Double =
            (ast.drum || instrument.isFixedPitch) && instrument.fixedNote > 0
            ? Double(instrument.resolvedFixedNote) : Double(note)
        let shift1 = Double(instrument.noteOffset1)
        // Builtin second-voice detune (ymfmidi patches.cpp): the
        // WOPL detune byte as semitones /64, multiplicative in
        // frequency and therefore additive here. Custom banks keep
        // the ADLMIDI secondVoiceDetune conversion.
        let shift2 =
            Double(instrument.noteOffset2)
            + (usesBuiltinBankModel
                ? Double(instrument.detune) / 64
                : instrument.secondVoiceDetune)
        let retrigger = alloc.outcome.contains(.retrigger)
        let masterGlide = glideStart(
            shift: shift1, old: liveVoices[alloc.slot], retrigger: retrigger,
            state: ast, baseNote: baseNote, channel: ch)
        let effVel = effectiveVelocity(for: instrument, velocity: velocity)
        // ymfm-order scale flags: levelRegisters order is [mod, carrier, ...]
        // (WOPL indices [1, 0] in 2-op, [1, 0, 3, 2] in true 4-op).
        var masterScaledMask: UInt8 = 0
        if ail.scale(1) { masterScaledMask |= 1 << 0 }
        if ail.scale(0) { masterScaledMask |= 1 << 1 }
        if trueFour && ail.scale(3) { masterScaledMask |= 1 << 2 }
        if trueFour && ail.scale(2) { masterScaledMask |= 1 << 3 }
        var partnerScaledMask: UInt8 = 0
        if ail.scale(3) { partnerScaledMask |= 1 << 0 }
        if ail.scale(2) { partnerScaledMask |= 1 << 1 }
        let levelRegs = levelRegisters(
            channel: alloc.slot.channel, fourOperator: trueFour)
        let masterPatchBytes =
            trueFour
            ? Byte4(
                instrument.ops[1].kslTl, instrument.ops[0].kslTl,
                instrument.ops[3].kslTl, instrument.ops[2].kslTl)
            : Byte4(instrument.ops[1].kslTl, instrument.ops[0].kslTl)
        let masterAvekf =
            trueFour
            ? LiveVoice.AvekfOriginals(
                instrument.ops[1].avekf, instrument.ops[0].avekf,
                instrument.ops[3].avekf, instrument.ops[2].avekf)
            : LiveVoice.AvekfOriginals(instrument.ops[1].avekf, instrument.ops[0].avekf)
        let masterPlan = installAndPitch(
            slot: alloc.slot,
            voice: LiveVoice(
                block: 0, fnum: 0, levelRegisters: levelRegs,
                midiChannel: ch, baseTarget: baseNote + shift1,
                tlPatchBytes: masterPatchBytes, effectiveVelocity: effVel,
                delayOffMs: instrument.delayOffMs, note: note, tlScaledMask: masterScaledMask,
                glideNow: masterGlide.glideNow, gliding: masterGlide.gliding,
                fbConn: instrument.fbConn1 & 0x0F, pitchShift: shift1,
                avekfOriginals: masterAvekf),
            effectiveNote: masterGlide.glideNow + ast.bendSemitones)
        if let partner = alloc.partner {
            if trueFour {
                // Same sounding pitch as the master: reuse its plan
                // (no recomputation); the master's fold rewrite
                // already covered all four operators.
                installAndPitch(
                    slot: partner,
                    voice: LiveVoice(
                        block: 0, fnum: 0,
                        levelRegisters: levelRegisters(
                            channel: partner.channel, fourOperator: false),
                        midiChannel: ch, baseTarget: baseNote + shift1,
                        tlPatchBytes: Byte4(instrument.ops[3].kslTl, instrument.ops[2].kslTl),
                        effectiveVelocity: effVel, delayOffMs: instrument.delayOffMs,
                        note: note, tlScaledMask: partnerScaledMask,
                        glideNow: masterGlide.glideNow, gliding: masterGlide.gliding,
                        fbConn: instrument.fbConn2 & 0x0F, pitchShift: shift1,
                        isFourOperatorPartner: true),
                    plan: masterPlan)
            } else {
                // Pseudo-4op second voice: independent pitch from
                // noteOffset2 + second-voice detune, own glide/bend.
                let partnerGlide = glideStart(
                    shift: shift2, old: liveVoices[partner], retrigger: retrigger,
                    state: ast, baseNote: baseNote, channel: ch)
                _ = installAndPitch(
                    slot: partner,
                    voice: LiveVoice(
                        block: 0, fnum: 0,
                        levelRegisters: levelRegisters(
                            channel: partner.channel, fourOperator: false),
                        midiChannel: ch, baseTarget: baseNote + shift2,
                        tlPatchBytes: Byte4(instrument.ops[3].kslTl, instrument.ops[2].kslTl),
                        effectiveVelocity: effVel, delayOffMs: instrument.delayOffMs,
                        note: note, tlScaledMask: partnerScaledMask,
                        glideNow: partnerGlide.glideNow, gliding: partnerGlide.gliding,
                        fbConn: instrument.fbConn2 & 0x0F, pitchShift: shift2,
                        avekfOriginals: LiveVoice.AvekfOriginals(
                            instrument.ops[3].avekf, instrument.ops[2].avekf)),
                    effectiveNote: partnerGlide.glideNow + ast.bendSemitones)
            }
        }
        // Steal hint only (never touches volume): normalized model
        // term, consistent with live CC7/CC11 updates.
        let levelHint = levelHint(effectiveVelocity: effVel, state: ast)
        withAllocator { allocator.setLevelHint(slot: alloc.slot, levelHint) }
        if let partner = alloc.partner {
            withAllocator { allocator.setLevelHint(slot: partner, levelHint) }
        }
        markActive(ch, note)
        withAllocator { allocator.setInstrumentKey(slot: alloc.slot, instrumentKey) }
        if let partner = alloc.partner {
            withAllocator { allocator.setInstrumentKey(slot: partner, instrumentKey) }
        }
        if alloc.outcome.contains(.stolen) {
            stolenVoiceCount.wrappingAdd(1, ordering: .relaxed)
        }
        lastAllocationOutcome = alloc.outcome
    }

    /// Rhythm voice: write only this drum's own operator(s), pitch
    /// without the key-on bit, then BD-trigger. The shared channel's
    /// other drum's operators are never touched.
    private func noteOnRhythm(
        kind rhythmKind: OPL3RhythmKind, alloc: OPL3VoiceAllocator.Allocation,
        chip: OpaquePointer, instrument: WOPLInstrument, state: ChannelState,
        channel ch: UInt8, note: UInt8, velocity: UInt8
    ) {
        let effVel = effectiveVelocity(for: instrument, velocity: velocity)
        // Only the active model's term is computed.
        let mv = usesBuiltinBankModel ? 0 : ailMidiVolume(effectiveVelocity: effVel, state: state)
        let atten =
            usesBuiltinBankModel ? ymfmidiAtten(effectiveVelocity: effVel, state: state) : 0
        let amScale = instrument.fbConn1 & 1 != 0
        // resolvedFixedNote wraps values > 127 down by 128 (upstream).
        let baseNote: Double =
            (state.drum || instrument.isFixedPitch) && instrument.fixedNote > 0
            ? Double(instrument.resolvedFixedNote) : Double(note)
        let targetNote = baseNote + Double(instrument.noteOffset1)
        let plan = OPL3RegisterPlan.foldedPitch(
            midiNote: targetNote + state.bendSemitones)
        let specCount = OPL3RegisterPlan.rhythmOperatorCount(rhythmKind)
        var levelRegs = LevelRegisters()
        var patchBytes = Byte4()
        var scaledMask: UInt8 = 0
        var avekfFirst: UInt8 = 0
        var avekfSecond: UInt8 = 0
        for index in 0..<specCount {
            let spec = OPL3RegisterPlan.rhythmOperatorSpec(rhythmKind, index: index)
            let op = instrument.ops[spec.woplIndex]
            let scaled = spec.isCarrier || amScale
            let patchTl = Int(op.kslTl & 0x3F)
            let tl =
                usesBuiltinBankModel
                ? builtinTL(patch: patchTl, atten: atten, scale: scaled)
                : ailTl(patch: patchTl, midiVolume: mv, scale: scaled)
            if scaled { scaledMask |= UInt8(1) << UInt8(index) }
            if index == 0 {
                avekfFirst = op.avekf
            } else {
                avekfSecond = op.avekf
            }
            writeReg(
                chip,
                UInt16(OPL3RegisterPlan.register(opnum: spec.opnum, kind: .character)),
                OPL3RegisterPlan.foldedAvekf(op.avekf, octaveFold: plan.octaveFold))
            let levelReg = OPL3RegisterPlan.register(opnum: spec.opnum, kind: .level)
            writeReg(chip, UInt16(levelReg), (op.kslTl & 0xC0) | UInt8(tl))
            levelRegs.append(UInt16(levelReg))
            patchBytes.append(op.kslTl)
            writeReg(
                chip, UInt16(OPL3RegisterPlan.register(opnum: spec.opnum, kind: .attackDecay)),
                op.atdec)
            writeReg(
                chip,
                UInt16(OPL3RegisterPlan.register(opnum: spec.opnum, kind: .sustainRelease)),
                op.susrel)
            writeReg(
                chip, UInt16(OPL3RegisterPlan.register(opnum: spec.opnum, kind: .waveform)),
                op.wave)
        }
        let pan = panOutputs(for: state.pan)
        let outputBits: UInt8 = (pan.left ? 0x10 : 0) | (pan.right ? 0x20 : 0)
        // Pan/output bits live in the physical channel's C register;
        // unwritten (0) mutes the channel, so every drum writes its own.
        switch rhythmKind {
        case .bassDrum:
            writeReg(
                chip, UInt16(0xC0 + OPL3RegisterPlan.channelOffset(6)),
                (instrument.fbConn1 & 0x0F) | outputBits)
        case .snare, .hiHat:
            writeReg(chip, UInt16(0xC0 + OPL3RegisterPlan.channelOffset(7)), outputBits)
        case .tomTom, .cymbal:
            writeReg(chip, UInt16(0xC0 + OPL3RegisterPlan.channelOffset(8)), outputBits)
        }
        writeKeyOn(slot: alloc.slot, block: plan.block, fnum: plan.fnum, on: false)
        rhythmTailOwners[rhythmKindIndex(rhythmKind)] = -1
        rhythmLiveVoices[rhythmKind] = LiveVoice(
            block: plan.block, fnum: plan.fnum, levelRegisters: levelRegs,
            midiChannel: ch, baseTarget: targetNote, tlPatchBytes: patchBytes,
            effectiveVelocity: effVel, delayOffMs: instrument.delayOffMs, note: note,
            isRhythm: true,
            rhythm: rhythmKind,
            tlScaledMask: scaledMask,
            fbConn: rhythmKind == .bassDrum ? instrument.fbConn1 & 0x0F : 0,
            pitchShift: Double(instrument.noteOffset1), octaveFold: plan.octaveFold,
            avekfOriginals: specCount > 1
                ? LiveVoice.AvekfOriginals(avekfFirst, avekfSecond)
                : LiveVoice.AvekfOriginals(avekfFirst))
        rhythmTrigger(rhythmKind)
        withAllocator { allocator.setLevelHint(slot: alloc.slot, Double(velocity) / 127) }
        markActive(ch, note)
    }

    /// 0x104 pair mask for either half of a 4-op pair
    /// (0+3, 1+4, 2+5, 9+12, 10+13, 11+14 -> bits 0...5); nil for
    /// channels outside every pair.
    private func fourOperatorMask(forChannel channel: Int) -> UInt8? {
        switch channel {
        case 0, 3: return 0x01
        case 1, 4: return 0x02
        case 2, 5: return 0x04
        case 9, 12: return 0x08
        case 10, 13: return 0x10
        case 11, 14: return 0x20
        default: return nil
        }
    }

    /// Former hardware-pair mate channel on the same chip, if any.
    private func fourOperatorMateChannel(_ channel: Int) -> Int? {
        switch channel {
        case 0, 1, 2, 9, 10, 11: return channel + 3
        case 3, 4, 5, 12, 13, 14: return channel - 3
        default: return nil
        }
    }

    /// Clear one slot's pair bit in its own chip's 0x104 shadow,
    /// writing the register only when the byte actually changes.
    /// On an actual 1->0 untie, first close the C0 output routing
    /// of the mate half when it has no live voice: the mate keeps
    /// ringing its release tail, and reinterpreting it as an
    /// independent 2-op channel would promote its former modulator
    /// (not routed while chained) into an audible carrier -- a
    /// voice the silent proof judged inaudible as part of the
    /// 4-op group can become audible on its own. Closing C0
    /// (before the 0x104 write) silences the tail digitally; a
    /// mate reused by this allocation is reprogrammed afterwards.
    private func clearFourOperatorBit(slot: OPL3VoiceAllocator.Slot) {
        guard let mask = fourOperatorMask(forChannel: slot.channel),
            chips.indices.contains(slot.chip),
            fouropBytes.indices.contains(slot.chip)
        else { return }
        let byte = fouropBytes[slot.chip] & ~mask
        if byte != fouropBytes[slot.chip] {
            if let mateChannel = fourOperatorMateChannel(slot.channel) {
                let mate = OPL3VoiceAllocator.Slot(chip: slot.chip, channel: mateChannel)
                if liveVoices[mate] == nil {
                    writeReg(
                        chips[slot.chip],
                        UInt16(0xC0 + OPL3RegisterPlan.channelOffset(mateChannel)), 0)
                }
            }
            fouropBytes[slot.chip] = byte
            writeReg(chips[slot.chip], 0x104, byte)
            fouropPendingBits[slot.chip] |= mask
        }
    }

    /// True while this slot's pair topology change is written but no
    /// native sample has been generated since (KON must wait).
    private func fouropTopologyPending(slot: OPL3VoiceAllocator.Slot) -> Bool {
        guard let mask = fourOperatorMask(forChannel: slot.channel),
            fouropPendingBits.indices.contains(slot.chip)
        else { return false }
        return fouropPendingBits[slot.chip] & mask != 0
    }

    private func levelRegisters(channel: Int, fourOperator: Bool) -> LevelRegisters {
        func reg(_ slot: Int) -> UInt16 {
            UInt16(
                OPL3RegisterPlan.register(
                    opnum: OPL3RegisterPlan.operatorOpnum(channel: channel, slot: slot),
                    kind: .level))
        }
        return fourOperator
            ? LevelRegisters(reg(0), reg(1), reg(2), reg(3))
            : LevelRegisters(reg(0), reg(1))
    }

    private func panOutputs(for pan: UInt8) -> (left: Bool, right: Bool) {
        if usesBuiltinBankModel {
            // ymfmidi player.cpp updatePanning: <32 left only,
            // >=96 right only, otherwise both outputs.
            if pan < 32 { return (true, false) }
            if pan >= 96 { return (false, true) }
            return (true, true)
        }
        if pan < 48 { return (true, false) }
        if pan >= 80 { return (false, true) }
        return (true, true)
    }

    // Builtin volume model (ymfmidi player.cpp updateVolume,
    // 94b0ab1): atten = opl_volume_map[(velocity * channelVolume) >> 9]
    // added to the patch TL (capped 0x3f) of the active carriers
    // only. The map is Nuke.YKT's, per the upstream comment
    // ("lookup table shamelessly stolen from Nuke.YKT").
    //
    // CC11 is NOT upstream (ymfmidi has no case 11): the channel
    // volume fed to the table is the AIL CC7*CC11 synthesis (the
    // first stage of libADLMIDI `oplModel_ailVolume`, shared with
    // `ailMidiVolume` below via `synthesizedVolume`), applied
    // *before* the quotient. At CC11=127 the synthesis returns
    // CC7 exactly — including CC7=1, which maps to 0 yet still
    // yields table index 0 for every velocity, as upstream does —
    // so upstream TLs are exact; at CC11=0 the synthesized volume
    // is 0, atten is the table's maximum and scaled carriers cap
    // at TL 63 (silent).
    private static let ymfmidiVolumeMap: [Int] = [
        80, 63, 40, 36, 32, 28, 23, 21,
        19, 17, 15, 14, 13, 12, 11, 10,
        9, 8, 7, 6, 5, 5, 4, 4,
        3, 3, 2, 2, 1, 1, 0, 0,
    ]

    /// AIL CC7*CC11 synthesis (first stage of `ailMidiVolume`).
    private func synthesizedVolume(state: ChannelState) -> Int {
        var volume = (Int(state.volume) * Int(state.expression) * 2) >> 8
        if volume != 0 { volume += 1 }
        return min(volume, 127)
    }

    private func ymfmidiAtten(effectiveVelocity: UInt8, state: ChannelState) -> Int {
        // Index is 0...31: both factors are clamped to 0...127.
        Self.ymfmidiVolumeMap[
            (Int(effectiveVelocity) * synthesizedVolume(state: state)) >> 9]
    }

    private func builtinTL(patch: Int, atten: Int, scale: Bool) -> Int {
        scale ? min(63, patch + atten) : patch
    }

    // AIL volume model (libADLMIDI model_ail.c oplModel_ailVolume):
    // midiVolume from channel volume/expression and the velocity graph,
    // applied in the inverted-TL ("loudness") domain to the operators
    // the voice mode selects (doMod/doCar). In 2-op FM the modulator
    // is NOT scaled, preserving patch modulation depth.
    private static let ailVelocityGraph: [Int] = [
        82, 85, 88, 91, 94, 97, 100, 103,
        106, 109, 112, 115, 118, 121, 124, 127,
    ]

    private func effectiveVelocity(for instrument: WOPLInstrument, velocity: UInt8) -> UInt8 {
        if usesBuiltinBankModel {
            // ymfmidi midiNoteOn: clamp(velocity + patch.velocity, 0, 127).
            return UInt8(min(127, max(0, Int(velocity) + Int(instrument.velocityOffset))))
        }
        return UInt8(min(127, max(1, Int(velocity) + Int(instrument.velocityOffset))))
    }

    /// Steal-priority hint (never the audible level itself).
    private func levelHint(effectiveVelocity: UInt8, state: ChannelState) -> Double {
        if usesBuiltinBankModel {
            return Double(effectiveVelocity) * Double(synthesizedVolume(state: state))
                / 16129.0
        }
        return Double(ailMidiVolume(effectiveVelocity: effectiveVelocity, state: state)) / 127
    }

    private func ailMidiVolume(effectiveVelocity: UInt8, state: ChannelState) -> Int {
        var midiVolume = synthesizedVolume(state: state)
        let vel = Self.ailVelocityGraph[Int(effectiveVelocity >> 3)]
        midiVolume = (midiVolume * vel * 2) >> 8
        if midiVolume != 0 { midiVolume += 1 }
        return min(midiVolume, 127)
    }

    /// AIL TL rewrite for one operator: loudness (63 - patchTL) scaled
    /// by midiVolume/127 when the voice mode selects this operator.
    private func ailTl(patch: Int, midiVolume: Int, scale: Bool) -> Int {
        let loud = 63 - patch
        let scaled = scale ? loud * midiVolume / 127 : loud
        return 63 - scaled
    }

    /// doMod/doCar per WOPL pair from upstream libADLMIDI's `do_ops`
    /// table (GPL-3.0-or-later, `adlmidi_opl3.cpp` touchNote):
    /// connection bit selects FM/AM. Rows are (mod, car) per pair —
    /// FM-FM: (F,F)/(F,T); AM-FM: (T,F)/(F,T); FM-AM: (F,T)/(F,T);
    /// AM-AM: (T,F)/(T,T), i.e. the first pair's carrier is NOT scaled.
    /// The same rows are ymfmidi `activeCarriers` (player.cpp): 2-op
    /// scales the carrier (plus the modulator when AM); true 4-op
    /// scales per the FM/AM combination with the AM-AM first carrier
    /// unscaled. One flag table therefore serves both models.
    private func ailScaleFlags(
        instrument: WOPLInstrument, fourOperator: Bool
    ) -> (car1: Bool, mod1: Bool, car2: Bool, mod2: Bool) {
        let am1 = instrument.fbConn1 & 1 != 0
        let am2 = instrument.fbConn2 & 1 != 0
        guard fourOperator else {
            // 2-op: FM = carrier only, AM = both.
            return (true, am1, true, am2)
        }
        let idx = (am1 ? 1 : 0) + (am2 ? 2 : 0)
        let first: (mod: Bool, car: Bool)
        switch idx {
        case 0: first = (false, false)
        case 1: first = (true, false)
        case 2: first = (false, true)
        default: first = (true, false)  // AM-AM: carrier unscaled (do_ops[5])
        }
        let second: (mod: Bool, car: Bool) = idx == 3 ? (true, true) : (false, true)
        return (first.car, first.mod, second.car, second.mod)
    }

    /// Scale flags by WOPL operator index (bit i = ops[i] scales
    /// with live CC7/CC11), returned by `ailTlOffsets`.
    private struct AilValues {
        var scaleMask: UInt8 = 0

        func scale(_ woplIndex: Int) -> Bool {
            scaleMask & (UInt8(1) << UInt8(woplIndex)) != 0
        }
    }

    /// Per-WOPL-operator TL offsets (model absolute TL minus patch
    /// TL), indexed by WOPL operator (0 carrier1, 1 modulator1,
    /// 2 carrier2, 3 modulator2), written into `tlOffsetScratch`
    /// for the register-plan callbacks, plus the scale flags for
    /// live CC7/CC11 updates. Builtin: ymfmidi atten addition;
    /// custom: AIL loudness scaling. No heap allocation.
    private func ailTlOffsets(
        for instrument: WOPLInstrument, velocity: UInt8, state: ChannelState,
        fourOperator: Bool
    ) -> AilValues {
        let flags = ailScaleFlags(instrument: instrument, fourOperator: fourOperator)
        let effVel = effectiveVelocity(for: instrument, velocity: velocity)
        // Only the active model's term is computed.
        let mv = usesBuiltinBankModel ? 0 : ailMidiVolume(effectiveVelocity: effVel, state: state)
        let atten =
            usesBuiltinBankModel ? ymfmidiAtten(effectiveVelocity: effVel, state: state) : 0
        var values = AilValues()
        if flags.car1 { values.scaleMask |= 1 << 0 }
        if flags.mod1 { values.scaleMask |= 1 << 1 }
        if flags.car2 { values.scaleMask |= 1 << 2 }
        if flags.mod2 { values.scaleMask |= 1 << 3 }
        for i in 0..<4 {
            let patch = Int(instrument.ops[i].kslTl & 0x3F)
            tlOffsetScratch[i] =
                usesBuiltinBankModel
                ? builtinTL(patch: patch, atten: atten, scale: values.scale(i)) - patch
                : ailTl(patch: patch, midiVolume: mv, scale: values.scale(i)) - patch
        }
        return values
    }

    /// Re-write TL registers of the channel's sounding voices after a
    /// CC7/CC11 change (current bank's model, operators selected at
    /// note-on). Sounding melodic and rhythm voices only; release
    /// tails keep the level they were released at (CC120 mutes them
    /// separately).
    private func applyChannelTerm(_ ch: UInt8) {
        let state = channelStates[Int(ch)]
        voiceScanScratch.removeAll(keepingCapacity: true)
        for (slot, voice) in liveVoices where voice.midiChannel == ch {
            voiceScanScratch.append(slot)
        }
        for slot in voiceScanScratch {
            guard let voice = liveVoices[slot] else { continue }
            applyVoiceTerm(slot: slot, voice: voice, state: state)
            // Refresh the steal hint from the same model term
            // (melodic slots incl. 4-op partners, which are
            // separate liveVoices entries); hint only, the volume
            // itself was applied by applyVoiceTerm above.
            let hint = levelHint(effectiveVelocity: voice.effectiveVelocity, state: state)
            withAllocator { allocator.setLevelHint(slot: slot, hint) }
        }
        rhythmScanScratch.removeAll(keepingCapacity: true)
        for (kind, voice) in rhythmLiveVoices where voice.midiChannel == ch {
            rhythmScanScratch.append(kind)
        }
        for kind in rhythmScanScratch {
            guard let voice = rhythmLiveVoices[kind] else { continue }
            applyVoiceTerm(
                slot: OPL3VoiceAllocator.Slot(
                    chip: 0, channel: OPL3VoiceAllocator.rhythmPhysicalChannel(kind)),
                voice: voice, state: state)
        }
    }

    private func applyVoiceTerm(
        slot: OPL3VoiceAllocator.Slot, voice: LiveVoice, state: ChannelState
    ) {
        // Only the active model's term is computed.
        let mv =
            usesBuiltinBankModel
            ? 0 : ailMidiVolume(effectiveVelocity: voice.effectiveVelocity, state: state)
        let atten =
            usesBuiltinBankModel
            ? ymfmidiAtten(effectiveVelocity: voice.effectiveVelocity, state: state) : 0
        let chip = chips[slot.chip]
        for i in 0..<Int(voice.levelRegisters.count) {
            let reg = voice.levelRegisters[i]
            let patch = i < Int(voice.tlPatchBytes.count) ? voice.tlPatchBytes[i] : 0
            let scaled = voice.tlScaledMask & (UInt8(1) << UInt8(i)) != 0
            let tl: Int
            if usesBuiltinBankModel {
                tl = builtinTL(
                    patch: Int(patch & 0x3F), atten: atten, scale: scaled)
            } else {
                tl = ailTl(patch: Int(patch & 0x3F), midiVolume: mv, scale: scaled)
            }
            writeReg(chip, reg, (patch & 0xC0) | UInt8(tl))
        }
    }

    /// Live CC10: rewrite only the C0 pan/output bits of sounding
    /// voices (melodic masters and 4-op partners keep their own
    /// connection bits; rhythm keeps its per-kind C register).
    private func applyPan(_ ch: UInt8) {
        let out = panOutputs(for: channelStates[Int(ch)].pan)
        let bits: UInt8 = (out.left ? 0x10 : 0) | (out.right ? 0x20 : 0)
        voiceScanScratch.removeAll(keepingCapacity: true)
        for (slot, voice) in liveVoices where voice.midiChannel == ch {
            voiceScanScratch.append(slot)
        }
        for slot in voiceScanScratch {
            guard let voice = liveVoices[slot] else { continue }
            writeReg(
                chips[slot.chip],
                UInt16(0xC0 + OPL3RegisterPlan.channelOffset(slot.channel)),
                voice.fbConn | bits)
        }
        rhythmScanScratch.removeAll(keepingCapacity: true)
        for (kind, voice) in rhythmLiveVoices where voice.midiChannel == ch {
            rhythmScanScratch.append(kind)
        }
        for kind in rhythmScanScratch {
            guard let voice = rhythmLiveVoices[kind] else { continue }
            writeReg(
                chips[0],
                UInt16(
                    0xC0
                        + OPL3RegisterPlan.channelOffset(
                            OPL3VoiceAllocator.rhythmPhysicalChannel(kind))),
                voice.fbConn | bits)
        }
    }

    private func noteOff(_ ch: UInt8, _ note: UInt8) {
        if channelStates[Int(ch)].sustainPedal {
            heldNotes[Int(ch)][Int(note)] = true
            return
        }
        releaseNote(ch, note)
    }

    private func releaseNote(_ ch: UInt8, _ note: UInt8) {
        // Snapshot the sounding entries first: the allocator also
        // frees the 4-op partner, whose entry matches the same
        // channel+note here.
        voiceScanScratch.removeAll(keepingCapacity: true)
        for (slot, voice) in liveVoices
        where voice.midiChannel == ch && voice.note == note {
            voiceScanScratch.append(slot)
        }
        rhythmScanScratch.removeAll(keepingCapacity: true)
        for (kind, voice) in rhythmLiveVoices
        where voice.midiChannel == ch && voice.note == note {
            rhythmScanScratch.append(kind)
        }
        _ = withAllocator { allocator.noteOff(channel: ch, key: note) }
        for slot in voiceScanScratch { releaseMelodicSlot(slot) }
        for kind in rhythmScanScratch { releaseRhythmVoice(kind) }
        clearActive(ch, note)
    }

    private func releaseHeldNotes(_ ch: UInt8) {
        for note in 0..<128 where heldNotes[Int(ch)][note] {
            heldNotes[Int(ch)][note] = false
            releaseNote(ch, UInt8(note))
        }
    }

    private func controlChange(_ ch: UInt8, _ controller: UInt8, _ value: UInt8) {
        switch controller {
        case 0:
            channelStates[Int(ch)].msb = value
        case 32:
            channelStates[Int(ch)].lsb = value
        case 64:
            channelStates[Int(ch)].sustainPedal = value >= 64
            if value < 64 { releaseHeldNotes(ch) }
        case 7:
            channelStates[Int(ch)].volume = value
            applyChannelTerm(ch)
        case 11:
            channelStates[Int(ch)].expression = value
            applyChannelTerm(ch)
        case 1:
            channelStates[Int(ch)].modWheel = value
            writeDeepBits()
        case 5:
            channelStates[Int(ch)].portamentoTime = value
        case 65:
            channelStates[Int(ch)].portamento = value >= 64
        case 10:
            channelStates[Int(ch)].pan = value
            applyPan(ch)
        case 120:  // Sound Off: only this channel, tails included.
            channelAllSoundOff(ch)
        case 121:  // RP-015 Reset All Controllers (PortAndChannelState:
            // resetControllersRP015). Preserve program/bank, CC7, CC10,
            // CC5, drum assignment and bend range; reset expression,
            // bend, pressures, sustain/mod/portamento switches.
            releaseHeldNotes(ch)
            channelStates[Int(ch)].expression = 127
            channelStates[Int(ch)].bendValue = 8192
            channelStates[Int(ch)].sustainPedal = false
            channelStates[Int(ch)].portamento = false
            channelStates[Int(ch)].modWheel = 0
            channelStates[Int(ch)].channelPressure = 0
            voiceScanScratch.removeAll(keepingCapacity: true)
            for (slot, voice) in liveVoices where voice.midiChannel == ch {
                voiceScanScratch.append(slot)
            }
            for slot in voiceScanScratch {
                if var voice = liveVoices[slot] {
                    voice.polyCents = 0
                    liveVoices[slot] = voice
                }
            }
            applyChannelTerm(ch)
            applyBend(ch)
            writeDeepBits()
        case 123:  // All Notes Off on this channel: per-note note-off
            // semantics, so a down sustain pedal keeps voices sounding
            // (held) until CC64 is lifted.
            if channelStates[Int(ch)].sustainPedal {
                for note in 0..<Self.keyCount where isActive(ch, UInt8(note)) {
                    heldNotes[Int(ch)][note] = true
                }
            } else {
                for note in 0..<Self.keyCount where isActive(ch, UInt8(note)) {
                    heldNotes[Int(ch)][note] = false
                    releaseNote(ch, UInt8(note))
                }
            }
        default:
            break
        }
    }

    private func doAllSoundOff() {
        guard configured else { return }
        // Chip reset for exact digital silence. (TL=63 writes alone leave
        // a measured ~-48 dB residual while envelopes release, so the
        // next block would not be all-zero.)
        for chip in chips {
            cymf262_reset(chip)
            cymf262_write(chip, 0x105, 0x01)  // restore OPL3 new mode
        }
        fouropBytes = Array(repeating: 0, count: chips.count)
        rhythmKeyBits = 0
        resetKeyTracking()
        glidingCount = 0
        writeDeepBits()  // rhythm bits cleared by reset; deep bits restored
        withAllocator { allocator.allSoundOff() }
        liveVoices.removeAll(keepingCapacity: true)
        rhythmLiveVoices.removeAll(keepingCapacity: true)
        resetTailOwners()
        clearTracking()
        mixPeak = (0, 0)
        for ch in 0..<16 {
            for note in 0..<128 { heldNotes[ch][note] = false }
        }
        // Flush resampler history so no pre-silence samples ring out.
        resamplerL?.reset()
        resamplerR?.reset()
        resetHighpass()
    }
    private func bitIndex(_ channel: UInt8, _ note: UInt8) -> (word: Int, mask: UInt64) {
        let bit = Int(channel) * Self.keyCount + Int(note)
        return (bit / 64, UInt64(1) << UInt64(bit % 64))
    }

    private func markActive(_ channel: UInt8, _ note: UInt8) {
        let (word, mask) = bitIndex(channel, note)
        if activeBits[word] & mask == 0 {
            activeBits[word] |= mask
            activeCounts[Int(channel)] = min(255, activeCounts[Int(channel)] + 1)
        }
    }

    private func clearActive(_ channel: UInt8, _ note: UInt8) {
        let (word, mask) = bitIndex(channel, note)
        if activeBits[word] & mask != 0 {
            activeBits[word] &= ~mask
            activeCounts[Int(channel)] = max(0, activeCounts[Int(channel)] - 1)
        }
    }

    private func isActive(_ channel: UInt8, _ note: UInt8) -> Bool {
        let (word, mask) = bitIndex(channel, note)
        return activeBits[word] & mask != 0
    }

    private func clearTracking() {
        for i in activeBits.indices { activeBits[i] = 0 }
        for i in activeCounts.indices { activeCounts[i] = 0 }
    }
}
