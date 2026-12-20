// SPDX-License-Identifier: GPL-3.0-or-later
// Single-FM-engine backend (WP2b): ymfm YMF262 chips behind the same
// surface as ADLMIDIBackend/OPL3Backend, registered as BackendID.ymf262
// in WP2b-2. Data layer (WOPLBank / OPL3RegisterPlan /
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
    @unchecked Sendable
{
    public static let defaultNumChips = 4
    public static let minNumChips = 1
    public static let maxNumChips = 6
    public static let maxBlockFrames = 4096
    private static let channelCount = 16
    private static let keyCount = 128
    private static let masterClock: UInt32 = 14_318_180
    static let nativeRate = 49_716  // upstream rounding of 14_318_180 / 288

    public let id = "ymf262"
    public let displayName = "OPL3 (ymfm)"
    public let supportedPortCount = 1
    public let capabilities: BackendCapabilities = [.masterVolume]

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

    private struct LiveVoice {
        var block: Int
        var fnum: Int
        var levelRegisters: [Int]
        /// MIDI channel that owns this voice (bend / CC7 / CC11 routing).
        var midiChannel: UInt8
        /// Effective note before pitch bend (fixed/noteOffset resolved).
        var baseTarget: Double
        /// Patch KSL_TL bytes parallel to `levelRegisters` (live CC7/CC11).
        var tlPatchBytes: [UInt8]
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
        /// AIL scale flags parallel to `levelRegisters` (live CC7/CC11).
        var tlScaled: [Bool] = []
        /// Portamento: current glide position (semitones, pre-bend) and
        /// whether it is still travelling toward `baseTarget`.
        var glideNow: Double = 0
        var gliding: Bool = false
    }

    private var chips: [OpaquePointer] = []
    private var bankSet: WOPLBankSet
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
    private var channelStates: [ChannelState]
    private var numChips = YMF262Backend.defaultNumChips
    private var deviceSampleRate: Double = 0
    private var resamplerL: WindowedSincResampler?
    private var resamplerR: WindowedSincResampler?
    private var fouropBytes: [UInt8] = Array(
        repeating: 0, count: YMF262Backend.defaultNumChips)
    private var masterVol = LinearSmoothedGain(value: 1.0, sampleRate: 48_000)
    /// Number of voices currently gliding (render skips the scan at 0).
    private var glidingCount = 0
    /// Reused snapshot buffer for per-channel voice scans (no alloc).
    private var voiceScanScratch: [OPL3VoiceAllocator.Slot] = []
    private var activeBits: [UInt64]
    private var activeCounts: [UInt8]
    private var mixPeak: (l: Float, r: Float) = (0, 0)
    private var liveVoices: [OPL3VoiceAllocator.Slot: LiveVoice] = [:]
    /// Fixed output gain fitted on the 7 licensed reference tracks
    /// against libADLMIDI after the AIL timbre fix (mean RMS diff
    /// +2.84 dB at 0.5 (clamped unity probe)). Chip outputs are summed without dividing by
    /// chip count (sum energy is chip-count invariant).
    private static let calibrationGain: Float = 0.361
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
    private var registerRing: [(address: UInt16, data: UInt8)]
    private var registerHead = 0
    private var registerCount = 0
    private static let registerRingCapacity = 8192

    /// - Parameter bankData: initial WOPL bank; nil uses the bundled
    ///   fatman.wopl. An unparseable `bankData` also falls back to the
    ///   bundled bank (the factory layer in WP2b-2 owns surfacing that).
    public init(bankData: Data? = nil) {
        activeBits = [UInt64](
            repeating: 0, count: Self.channelCount * Self.keyCount / 64
        )
        activeCounts = [UInt8](repeating: 0, count: Self.channelCount)
        registerRing = Array(
            repeating: (address: 0, data: 0), count: Self.registerRingCapacity)
        channelStates = Self.defaultChannelStates()
        let bundled = try! Self.bundledBank()
        if let bankData, let parsed = try? WOPLBankParser.parse(bankData) {
            bankSet = parsed
        } else {
            // Bundled fatman is parser-verified by WOPL tests.
            bankSet = try! WOPLBankParser.parse(bundled)
        }
        _ = bundled
        rhythmEnabled = bankSet.hasRhythmInstruments
        allocator = OPL3VoiceAllocator(
            chipCount: numChips, rhythmReserved: rhythmEnabled)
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
        // SwiftPM copies the file to the resource-bundle root, not OPL3/.
        guard
            let url = Bundle.module.url(forResource: "fatman", withExtension: "wopl")
                ?? Bundle.module.url(
                    forResource: "fatman", withExtension: "wopl", subdirectory: "OPL3")
        else {
            throw EngineError.backendInitFailed("ymf262: fatman.wopl missing")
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
        allocator = OPL3VoiceAllocator(chipCount: numChips, rhythmReserved: rhythmEnabled)
        channelStates = Self.defaultChannelStates()
        masterVol = LinearSmoothedGain(value: 1.0, sampleRate: sampleRate)
        clearTracking()
        liveVoices.removeAll()
        mixPeak = (0, 0)
    }

    /// Chip count (clamped to 1...6; control-side only, never RT-safe).
    /// Growing appends fresh chips and leaves sounding voices untouched;
    /// shrinking silences and rebuilds (voices on removed chips must stop).
    public func setNumChips(_ count: Int) {
        let clamped = clampedChips(count)
        guard clamped != numChips else { return }
        let growing = clamped > numChips
        numChips = clamped
        guard configured else { return }
        if growing {
            for _ in 0..<(clamped - chips.count) {
                let chip = cymf262_new(Self.masterClock)!
                cymf262_reset(chip)
                cymf262_write(chip, 0x105, 0x01)  // OPL3 new mode before any 0x1xx
                chips.append(chip)
                fouropBytes.append(0)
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

    /// Parses and installs a WOPL bank. Throws `backendInitFailed` on any
    /// parse rejection (the previous bank stays installed); the factory
    /// layer (WP2b-2) owns falling back to the bundled bank + diagnostic.
    public func loadBank(_ data: Data) throws {
        let parsed: WOPLBankSet
        do {
            parsed = try WOPLBankParser.parse(data)
        } catch {
            throw EngineError.backendInitFailed("ymf262: bank rejected (\(error))")
        }
        bankSet = parsed
        rhythmEnabled = bankSet.hasRhythmInstruments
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
        for _ in 0..<count {
            let chip = cymf262_new(Self.masterClock)!
            cymf262_reset(chip)
            cymf262_write(chip, 0x105, 0x01)  // OPL3 new mode before any 0x1xx
            chips.append(chip)
        }
        writeDeepBits()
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
        for (index, chip) in chips.enumerated() {
            // Chip 0 re-writes the held rhythm bits so deep/mod changes
            // do not key-off sounding drums.
            let held: UInt8 = index == 0 ? rhythmKeyBits : 0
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
        return (0..<registerCount).map { registerRing[(start + $0) % Self.registerRingCapacity] }
    }

    func numChipsForTesting() -> Int { numChips }

    func bankCountsForTesting() -> (melodic: Int, percussion: Int) {
        (bankSet.melodicBanks.count, bankSet.percussionBanks.count)
    }
    private var lastAllocationOutcome: OPL3VoiceAllocator.Outcome = []

    func lastAllocationOutcomeForTesting() -> OPL3VoiceAllocator.Outcome {
        lastAllocationOutcome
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
        stolenThisPeriod.store(stolen > 0 ? 1 : 0, ordering: .relaxed)
        return dropped + stolen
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
        doAllSoundOff()
        channelStates = Self.defaultChannelStates()
        masterVol.snapTo(1.0)
    }

    public func send(_ events: UnsafeBufferPointer<TimedBackendEvent>) {
        guard configured else { return }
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
                .drumKeyParameter, .sysEx,
                .tuningSelect, .sf2Generator, .awe32Parameter, .nativeParametersClear:
                break  // Tuning/sysex events remain ignored by design.
            }
        }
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
        for slot in withAllocator({ allocator.allNotesOff(channel: nil) }) {
            releaseSlot(slot)
        }
        clearTracking()
    }

    public func allSoundOff(port: UInt8?) {
        guard configured, port == nil || port == 0 else { return }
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
        for slot in voiceScanScratch {
            guard var voice = liveVoices[slot] else { continue }
            let state = channelStates[Int(voice.midiChannel)]
            if !state.portamento || state.portamentoTime == 0 {
                voice.gliding = false
                voice.glideNow = voice.baseTarget
                glidingCount -= 1
            } else {
                let seconds = max(Double(state.portamentoTime) / 127 * 0.8, 0.005)
                let step = blockSeconds / seconds * 12
                if voice.glideNow < voice.baseTarget {
                    voice.glideNow = min(voice.baseTarget, voice.glideNow + step)
                } else {
                    voice.glideNow = max(voice.baseTarget, voice.glideNow - step)
                }
                if abs(voice.glideNow - voice.baseTarget) < 1e-9 {
                    voice.gliding = false
                    glidingCount -= 1
                }
            }
            let effective = voice.glideNow + state.bendSemitones + voice.polyCents / 100
            let p = OPL3RegisterPlan.pitch(midiNote: effective)
            if p.block != voice.block || p.fnum != voice.fnum {
                voice.block = p.block
                voice.fnum = p.fnum
                let chip = chips[slot.chip]
                for w in OPL3RegisterPlan.keyOnWrites(
                    channel: slot.channel, block: p.block, fnum: p.fnum)
                {
                    writeReg(chip, UInt16(w.address), w.data)
                }
            }
            liveVoices[slot] = voice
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
        while remaining > 0 {
            let chunk = min(remaining, Self.maxBlockFrames)
            remaining -= chunk
            for i in 0..<chunk {
                chipMixL[i] = 0
                chipMixR[i] = 0
            }
            for chip in chips {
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
        for i in 0..<frameCount {
            peakL = max(peakL, abs(left[i]))
            peakR = max(peakR, abs(right[i]))
            let gain = masterVol.next() * calibration
            left[i] *= gain
            right[i] *= gain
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

    /// Re-apply the channel's current bend to its sounding voices.
    private func applyBend(_ ch: UInt8) {
        let bend = channelStates[Int(ch)].bendSemitones
        voiceScanScratch.removeAll(keepingCapacity: true)
        for (slot, voice) in liveVoices
        where voice.midiChannel == ch && isActive(voice.midiChannel, voice.note) {
            voiceScanScratch.append(slot)
        }
        for slot in voiceScanScratch {
            guard var voice = liveVoices[slot] else { continue }
            let p = OPL3RegisterPlan.pitch(
                midiNote: effectiveBase(voice) + bend + voice.polyCents / 100)
            voice.block = p.block
            voice.fnum = p.fnum
            liveVoices[slot] = voice
            let chip = chips[slot.chip]
            for w in OPL3RegisterPlan.keyOnWrites(
                channel: slot.channel, block: p.block, fnum: p.fnum)
            {
                writeReg(chip, UInt16(w.address), w.data)
            }
        }
    }

    /// Poly pressure -> per-voice detune (max +100 cents).
    /// [INFERENCE] OPL3 has no per-voice LFO depth register (spec \u00a75
    /// "mod depth \u5fae\u8abf"); a static detune is the closest audible
    /// mapping without per-voice LFOs.
    private func applyPolyPressure(_ ch: UInt8, note: UInt8, pressure: UInt8) {
        voiceScanScratch.removeAll(keepingCapacity: true)
        for (slot, voice) in liveVoices
        where voice.midiChannel == ch && voice.note == note
            && isActive(voice.midiChannel, voice.note)
        {
            voiceScanScratch.append(slot)
        }
        for slot in voiceScanScratch {
            guard var voice = liveVoices[slot] else { continue }
            voice.polyCents = Double(pressure) / 127 * 100
            let bend = channelStates[Int(ch)].bendSemitones
            let p = OPL3RegisterPlan.pitch(
                midiNote: effectiveBase(voice) + bend + voice.polyCents / 100)
            voice.block = p.block
            voice.fnum = p.fnum
            liveVoices[slot] = voice
            let chip = chips[slot.chip]
            for w in OPL3RegisterPlan.keyOnWrites(
                channel: slot.channel, block: p.block, fnum: p.fnum)
            {
                writeReg(chip, UInt16(w.address), w.data)
            }
        }
    }

    // MARK: - Private RT helpers (zero-alloc)

    private func writeReg(_ chip: OpaquePointer, _ address: UInt16, _ data: UInt8) {
        cymf262_write(chip, address, data)
        if registerRecordingEnabled {
            registerRing[registerHead] = (address: address, data: data)
            registerHead = (registerHead + 1) % Self.registerRingCapacity
            registerCount = min(registerCount + 1, Self.registerRingCapacity)
        }
    }

    private func keyOff(_ slot: OPL3VoiceAllocator.Slot) {
        guard let live = liveVoices[slot] else { return }
        let chip = chips[slot.chip]
        let b0 = UInt16(0xB0 + OPL3RegisterPlan.channelOffset(slot.channel))
        writeReg(
            chip, b0, UInt8(((live.block & 7) << 2) | ((live.fnum >> 8) & 0x03)))
    }

    /// BD trigger with explicit retrigger: if the bit is already held,
    /// clear it first (ymfm restarts envelopes only on off->on edges).
    private func rhythmTrigger(_ kind: OPL3RhythmKind) {
        let bit = kind.bdBit
        if rhythmKeyBits & bit != 0 {
            writeReg(chips[0], 0xBD, bdByte(chipIndex: 0, trigger: rhythmKeyBits & ~bit))
        }
        rhythmKeyBits |= bit
        writeReg(chips[0], 0xBD, bdByte(chipIndex: 0, trigger: rhythmKeyBits))
    }

    private func rhythmRelease(_ kind: OPL3RhythmKind) {
        guard rhythmKeyBits & kind.bdBit != 0 else { return }
        rhythmKeyBits &= ~kind.bdBit
        writeReg(chips[0], 0xBD, bdByte(chipIndex: 0, trigger: rhythmKeyBits))
    }

    /// Release one voice: rhythm voices clear their BD bit; melodic
    /// voices take the B0 key-off path.
    private func releaseSlot(_ slot: OPL3VoiceAllocator.Slot) {
        if let live = liveVoices[slot], let kind = live.rhythm {
            rhythmRelease(kind)
            liveVoices[slot] = nil
        } else {
            if let live = liveVoices[slot] {
                let samples = Int(live.delayOffMs) * Self.nativeRate / 1000
                withAllocator { allocator.setKoff(slot: slot, samples: samples) }
            }
            if var live = liveVoices[slot], live.gliding {
                live.gliding = false
                liveVoices[slot] = live
                glidingCount -= 1
            }
            keyOff(slot)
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

    private func noteOn(_ ch: UInt8, _ note: UInt8, _ velocity: UInt8) {
        heldNotes[Int(ch)][Int(note)] = false
        let state = channelStates[Int(ch)]
        let ast = state
        let instrument: WOPLInstrument?
        if ast.drum {
            instrument = bankSet.percussionBank(msb: ast.msb, lsb: ast.lsb)?
                .instrument(program: note)
        } else {
            instrument = bankSet.melodicBank(msb: ast.msb, lsb: ast.lsb)?
                .instrument(program: ast.program)
        }
        guard let instrument else { return }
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
        let kind: OPL3VoiceAllocator.Kind =
            rhythmKind.map { .rhythm($0) }
            ?? (instrument.kind == .fourOperator ? .fourOperator : .twoOperator)
        guard
            let alloc = withAllocator({
                allocator.noteOn(channel: ch, key: note, kind: kind, instrumentKey: instrumentKey)
            })
        else {
            droppedVoiceCount.wrappingAdd(1, ordering: .relaxed)
            return
        }
        for evicted in alloc.evicted {
            releaseSlot(evicted)
            liveVoices[evicted] = nil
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
        let useFour =
            kind == .fourOperator
            && !alloc.outcome.contains(.degradedToTwoOperator)
        if useFour {
            let byte = OPL3RegisterPlan.fourOperatorByte(
                current: fouropBytes[alloc.slot.chip],
                masterChannel: alloc.slot.channel, enabled: true)
            fouropBytes[alloc.slot.chip] = byte
            writeReg(chip, 0x104, byte)
        }
        let panOutputs = panOutputs(for: ast.pan)
        let ail = ailTlOffsets(
            for: instrument, velocity: velocity, state: ast, fourOperator: useFour)
        let tlOffsets = ail.offsets
        let writes = OPL3RegisterPlan.instrumentWrites(
            instrument: instrument, channel: alloc.slot.channel,
            fourOperator: useFour, outputLeft: panOutputs.left,
            outputRight: panOutputs.right, tlOffsets: tlOffsets)
        for w in writes {
            writeReg(chip, UInt16(w.address), w.data)
        }
        // Rust engine alignment (engine.rs:804): on the drum channel the
        // patch's fixed note wins even without the fixed-pitch flag.
        let baseNote: Double =
            (ast.drum || instrument.isFixedPitch) && instrument.fixedNote > 0
            ? Double(min(instrument.fixedNote, 127)) : Double(note)
        let targetNote = baseNote + Double(instrument.noteOffset1)
        // Portamento (Rust rules): glide from the channel's last held
        // note; a retrigger keeps its current glide position.
        var glideNow = targetNote
        var gliding = false
        if rhythmKind == nil, ast.portamento, ast.portamentoTime > 0 {
            if alloc.outcome.contains(.retrigger),
                let oldVoice = liveVoices[alloc.slot]
            {
                glideNow = oldVoice.gliding ? oldVoice.glideNow : oldVoice.baseTarget
            } else if let from = highestHeldNote(on: ch) {
                glideNow = Double(from)
            }
            gliding = abs(glideNow - targetNote) > 0.001
        }
        let p = OPL3RegisterPlan.pitch(midiNote: glideNow + ast.bendSemitones)
        let effVel = effectiveVelocity(for: instrument, velocity: velocity)
        // ymfm-order scale flags: levelRegisters order is [mod, carrier, ...]
        let masterScaled =
            useFour
            ? [ail.scales[1], ail.scales[0], ail.scales[3], ail.scales[2]]
            : [ail.scales[1], ail.scales[0]]
        let levelRegs = levelRegisters(
            channel: alloc.slot.channel, fourOperator: useFour)
        // levelRegisters order is [mod, carrier, ...] (ymfm opnums);
        // WOPL indices for those slots are [1, 0] (2op) / [1, 0, 3, 2] (4op).
        let masterPatchBytes = (useFour ? [1, 0, 3, 2] : [1, 0]).map {
            instrument.ops[$0].kslTl
        }
        if let oldVoice = liveVoices[alloc.slot], oldVoice.gliding {
            glidingCount -= 1
        }
        if gliding { glidingCount += 1 }
        liveVoices[alloc.slot] = LiveVoice(
            block: p.block, fnum: p.fnum, levelRegisters: levelRegs,
            midiChannel: ch, baseTarget: targetNote,
            tlPatchBytes: masterPatchBytes, effectiveVelocity: effVel,
            delayOffMs: instrument.delayOffMs, note: note, tlScaled: masterScaled,
            glideNow: glideNow, gliding: gliding)
        for w in OPL3RegisterPlan.keyOnWrites(
            channel: alloc.slot.channel, block: p.block, fnum: p.fnum)
        {
            writeReg(chip, UInt16(w.address), w.data)
        }
        if let partner = alloc.partner {
            if let oldPartner = liveVoices[partner], oldPartner.gliding {
                glidingCount -= 1
            }
            if gliding { glidingCount += 1 }
            liveVoices[partner] = LiveVoice(
                block: p.block, fnum: p.fnum,
                levelRegisters: levelRegisters(channel: partner.channel, fourOperator: false),
                midiChannel: ch, baseTarget: targetNote,
                tlPatchBytes: [instrument.ops[3].kslTl, instrument.ops[2].kslTl],
                effectiveVelocity: effVel, delayOffMs: instrument.delayOffMs, note: note,
                tlScaled: [ail.scales[3], ail.scales[2]],
                glideNow: glideNow, gliding: gliding)
            for w in OPL3RegisterPlan.keyOnWrites(
                channel: partner.channel, block: p.block, fnum: p.fnum)
            {
                writeReg(chip, UInt16(w.address), w.data)
            }
        }
        withAllocator { allocator.setLevelHint(slot: alloc.slot, Double(velocity) / 127) }
        if let partner = alloc.partner {
            withAllocator { allocator.setLevelHint(slot: partner, Double(velocity) / 127) }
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
        let mv = ailMidiVolume(effectiveVelocity: effVel, state: state)
        let amScale = instrument.fbConn1 & 1 != 0
        let specs = OPL3RegisterPlan.rhythmOperatorSpecs(rhythmKind)
        var levelRegs: [Int] = []
        var patchBytes: [UInt8] = []
        var carrierFlags: [Bool] = []
        for spec in specs {
            let op = instrument.ops[spec.woplIndex]
            let scaled = spec.isCarrier || amScale
            let tl = ailTl(patch: Int(op.kslTl & 0x3F), midiVolume: mv, scale: scaled)
            carrierFlags.append(scaled)
            let fields: [(OPL3RegisterPlan.RegKind, UInt8)] = [
                (.character, op.avekf),
                (.level, (op.kslTl & 0xC0) | UInt8(tl)),
                (.attackDecay, op.atdec),
                (.sustainRelease, op.susrel),
                (.waveform, op.wave),
            ]
            for (regKind, value) in fields {
                let reg = OPL3RegisterPlan.register(opnum: spec.opnum, kind: regKind)
                writeReg(chip, UInt16(reg), value)
                if regKind == .level {
                    levelRegs.append(reg)
                    patchBytes.append(op.kslTl)
                }
            }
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
        let baseNote: Double =
            (state.drum || instrument.isFixedPitch) && instrument.fixedNote > 0
            ? Double(min(instrument.fixedNote, 127)) : Double(note)
        let targetNote = baseNote + Double(instrument.noteOffset1)
        let p = OPL3RegisterPlan.pitch(midiNote: targetNote + state.bendSemitones)
        for w in OPL3RegisterPlan.keyOffWrites(
            channel: alloc.slot.channel, block: p.block, fnum: p.fnum)
        {
            writeReg(chip, UInt16(w.address), w.data)
        }
        liveVoices[alloc.slot] = LiveVoice(
            block: p.block, fnum: p.fnum, levelRegisters: levelRegs,
            midiChannel: ch, baseTarget: targetNote, tlPatchBytes: patchBytes,
            effectiveVelocity: effVel, delayOffMs: instrument.delayOffMs, note: note,
            isRhythm: true,
            rhythm: rhythmKind,
            tlScaled: carrierFlags)
        rhythmTrigger(rhythmKind)
        withAllocator { allocator.setLevelHint(slot: alloc.slot, Double(velocity) / 127) }
        markActive(ch, note)
    }

    private func levelRegisters(channel: Int, fourOperator: Bool) -> [Int] {
        OPL3RegisterPlan.operatorOpnums(channel: channel, fourOperator: fourOperator)
            .map { OPL3RegisterPlan.register(opnum: $0, kind: .level) }
    }

    private func panOutputs(for pan: UInt8) -> (left: Bool, right: Bool) {
        if pan < 48 { return (true, false) }
        if pan >= 80 { return (false, true) }
        return (true, true)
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
        UInt8(min(127, max(1, Int(velocity) + Int(instrument.velocityOffset))))
    }

    private func ailMidiVolume(effectiveVelocity: UInt8, state: ChannelState) -> Int {
        var midiVolume = (Int(state.volume) * Int(state.expression) * 2) >> 8
        if midiVolume != 0 { midiVolume += 1 }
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

    /// doMod/doCar per WOPL pair from the upstream do_ops table
    /// (adlmidi_opl3.cpp touchNote): connection bit selects FM/AM.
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
        default: first = (true, true)
        }
        let second: (mod: Bool, car: Bool) = idx == 3 ? (true, true) : (false, true)
        return (first.car, first.mod, second.car, second.mod)
    }

    /// Per-WOPL-operator TL offsets (AIL absolute TL minus patch TL),
    /// indexed by WOPL operator (0 carrier1, 1 modulator1, 2 carrier2,
    /// 3 modulator2), plus the scale flags for live CC7/CC11 updates.
    private func ailTlOffsets(
        for instrument: WOPLInstrument, velocity: UInt8, state: ChannelState,
        fourOperator: Bool
    ) -> (offsets: [Int], scales: [Bool]) {
        let flags = ailScaleFlags(instrument: instrument, fourOperator: fourOperator)
        let effVel = effectiveVelocity(for: instrument, velocity: velocity)
        let mv = ailMidiVolume(effectiveVelocity: effVel, state: state)
        let scales = [flags.car1, flags.mod1, flags.car2, flags.mod2]
        let offsets = (0..<4).map { i in
            let patch = Int(instrument.ops[i].kslTl & 0x3F)
            return ailTl(patch: patch, midiVolume: mv, scale: scales[i]) - patch
        }
        return (offsets, scales)
    }

    /// Re-write TL registers of the channel's sounding voices after a
    /// CC7/CC11 change (AIL model, operators selected at note-on).
    private func applyChannelTerm(_ ch: UInt8) {
        let state = channelStates[Int(ch)]
        voiceScanScratch.removeAll(keepingCapacity: true)
        for (slot, voice) in liveVoices where voice.midiChannel == ch {
            voiceScanScratch.append(slot)
        }
        for slot in voiceScanScratch {
            guard let voice = liveVoices[slot] else { continue }
            let mv = ailMidiVolume(
                effectiveVelocity: voice.effectiveVelocity, state: state)
            let chip = chips[slot.chip]
            for (i, reg) in voice.levelRegisters.enumerated() {
                let patch = voice.tlPatchBytes[i]
                let scaled = i < voice.tlScaled.count ? voice.tlScaled[i] : true
                let tl = ailTl(patch: Int(patch & 0x3F), midiVolume: mv, scale: scaled)
                writeReg(chip, UInt16(reg), (patch & 0xC0) | UInt8(tl))
            }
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
        for slot in withAllocator({ allocator.noteOff(channel: ch, key: note) }) {
            releaseSlot(slot)
        }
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
        case 120:
            allSoundOff(port: 0)
        case 121:  // reset controllers (RP-015: RPN data values untouched;
            // drum assignment is CompatEngine's, also preserved)
            let drum = channelStates[Int(ch)].drum
            let rangeSemitones = channelStates[Int(ch)].bendRangeSemitones
            let rangeCents = channelStates[Int(ch)].bendRangeCents
            releaseHeldNotes(ch)
            channelStates[Int(ch)] = ChannelState()
            channelStates[Int(ch)].drum = drum
            channelStates[Int(ch)].bendRangeSemitones = rangeSemitones
            channelStates[Int(ch)].bendRangeCents = rangeCents
            applyBend(ch)
            writeDeepBits()
        case 123:
            for slot in withAllocator({ allocator.allNotesOff(channel: ch) }) {
                releaseSlot(slot)
            }
            for key in 0..<Self.keyCount {
                clearActive(ch, UInt8(key))
                heldNotes[Int(ch)][key] = false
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
        glidingCount = 0
        writeDeepBits()  // rhythm bits cleared by reset; deep bits restored
        withAllocator { allocator.allSoundOff() }
        liveVoices.removeAll()
        clearTracking()
        mixPeak = (0, 0)
        for ch in 0..<16 {
            for note in 0..<128 { heldNotes[ch][note] = false }
        }
        // Flush resampler history so no pre-silence samples ring out.
        resamplerL?.reset()
        resamplerR?.reset()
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
