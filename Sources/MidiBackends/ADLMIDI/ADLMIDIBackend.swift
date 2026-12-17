// SPDX-License-Identifier: GPL-3.0-or-later
// ROM-free FM synth backend on libADLMIDI (§7.2 item 2).
//
// One ADL_MIDIPlayer (Nuked OPL3, 4 virtual chips by default) drives 16 MIDI
// channels (single port). Native path: CompatEngine passes raw CC0/CC32 +
// Program Change and the library interprets banks itself; we never resolve
// presets. Port Master Volume rides a 5 ms LinearSmoothedGain applied in
// render; output peaks are measured pre-gain and gated by channel activity
// (same pre-gain semantics as FluidSynthBackend.peak).
//
// Render goes straight to Float32 non-interleaved via adl_generateFormat —
// no conversion buffer needed (and none allocated).
//
// Threading (@unchecked Sendable): the exclusive owner alone may call at any
// moment (§7.4). Control side: configure/setNumChips/setBank/openBank*/test
// seams. RT side (SequencerEngine/MIDIPlayerEngine-RT): send/render/reset/set*/allNotesOff/allSoundOff/
// peak. Bank/chip changes re-init synth state and are never RT-safe.
import CADLMIDI
import Foundation
import MidiCompat
import MidiEngineCore

public final class ADLMIDIBackend: PeakReportingBackend, @unchecked Sendable {
    public static let defaultNumChips = 4
    public static let minNumChips = 1
    public static let maxNumChips = 6
    public static let maxBlockFrames = 4096
    private static let channelCount = 16
    private static let keyCount = 128

    public let id = "adlmidi"
    public let displayName = "ADLMIDI (OPL3)"
    public let supportedPortCount = 1
    /// Native MIDI delivery with ADLMIDI-specific parameter chase state.
    public let capabilities: BackendCapabilities = [.masterVolume, .adlParameterSemantics]

    private var device: UnsafeMutablePointer<ADL_MIDIPlayer>?
    private var currentSampleRate: Double = 48_000
    private var numChips = 4  // == defaultNumChips (Self barred from initializers)
    private var bank = 0
    private var masterVol = LinearSmoothedGain(value: 1.0, sampleRate: 48_000)
    private var f32Format = ADLMIDI_AudioFormat(
        type: ADLMIDI_SampleType_F32, containerSize: 4, sampleOffset: 4
    )
    /// Sounding-note bitset (16×128 bits) for release-respecting allNotesOff.
    private var activeBits: [UInt64]
    /// Per-channel sounding counts (saturating) gating peak reports.
    private var activeCounts: [UInt8]
    private var mixPeak: (l: Float, r: Float) = (0, 0)
    /// Fixed mode-reset SysEx handed to libADLMIDI (built once so RT reset
    /// never allocates). Bytes mirror what the upstream parser accepts:
    /// adlmidi_midiplay.cpp doUniversalSysEx 0x0901 / doRolandSysEx
    /// 0x40007F (checksum 0x41) / doYamahaSysEx XG System On.
    private let gmOnSysEx: [UInt8] = [0xF0, 0x7E, 0x7F, 0x09, 0x01, 0xF7]
    private let gsResetSysEx: [UInt8] = [
        0xF0, 0x41, 0x10, 0x42, 0x12, 0x40, 0x00, 0x7F, 0x00, 0x41, 0xF7,
    ]
    private let xgOnSysEx: [UInt8] = [0xF0, 0x43, 0x10, 0x4C, 0x00, 0x00, 0x7E, 0x00, 0xF7]

    public init() {
        activeBits = [UInt64](
            repeating: 0, count: Self.channelCount * Self.keyCount / 64
        )
        activeCounts = [UInt8](repeating: 0, count: Self.channelCount)
    }

    deinit {
        if let device {
            adl_close(device)
        }
    }

    // MARK: - Control side (configure / banks / chips; never RT)

    public var sampleRate: Double { currentSampleRate }

    public func configure(sampleRate: Double) throws {
        guard sampleRate > 0, sampleRate.isFinite else {
            throw EngineError.backendInitFailed("adlmidi: bad sample rate")
        }
        if let device {
            adl_close(device)
            self.device = nil
        }
        currentSampleRate = sampleRate
        guard let device = adl_init(Int(sampleRate)) else {
            throw EngineError.backendInitFailed("adlmidi: adl_init failed")
        }
        self.device = device
        guard adl_switchEmulator(device, Int32(ADLMIDI_EMU_NUKED.rawValue)) == 0 else {
            throw EngineError.backendInitFailed(
                "adlmidi: Nuked emulator rejected (\(errorText()))"
            )
        }
        guard adl_setNumChips(device, Int32(clampedChips(numChips))) == 0 else {
            throw EngineError.backendInitFailed(
                "adlmidi: setNumChips rejected (\(errorText()))"
            )
        }
        guard adl_setBank(device, Int32(bank)) == 0 else {
            throw EngineError.backendInitFailed(
                "adlmidi: setBank rejected (\(errorText()))"
            )
        }
        adl_reset(device)
        masterVol = LinearSmoothedGain(value: 1.0, sampleRate: sampleRate)
        clearTracking()
        mixPeak = (0, 0)
    }

    /// Chip count (clamped to 1...6; applied live when configured).
    /// Control-side only: chip re-init is not RT-safe (use §7.4 handoff).
    public func setNumChips(_ count: Int) {
        numChips = clampedChips(count)
        if let device {
            _ = adl_setNumChips(device, Int32(numChips))
        }
    }

    /// Embedded bank switch (0..<bankCount; negative ignored).
    /// Resets the device so timbre changes deterministically (control-side).
    public func setBank(_ bank: Int) {
        guard bank >= 0 else { return }
        self.bank = bank
        if let device {
            if adl_setBank(device, Int32(bank)) == 0 {
                adl_reset(device)
            }
        }
    }

    /// Custom .wopl bank from disk (control-side; resets like setBank).
    public func openBankFile(_ path: String) throws {
        guard let device else {
            throw EngineError.backendInitFailed("adlmidi: configure() first")
        }
        let rc = path.withCString { adl_openBankFile(device, $0) }
        guard rc == 0 else {
            throw EngineError.backendInitFailed(
                "adlmidi: openBankFile rejected (\(errorText()))"
            )
        }
        adl_reset(device)
    }

    /// Custom .wopl bank from memory (control-side; resets like setBank).
    public func openBankData(_ data: Data) throws {
        guard let device else {
            throw EngineError.backendInitFailed("adlmidi: configure() first")
        }
        guard !data.isEmpty else {
            throw EngineError.backendInitFailed("adlmidi: empty bank data")
        }
        let rc: Int32 = data.withUnsafeBytes { buf in
            guard let base = buf.baseAddress else { return -1 }
            return adl_openBankData(device, base, UInt(buf.count))
        }
        guard rc == 0 else {
            throw EngineError.backendInitFailed(
                "adlmidi: openBankData rejected (\(errorText()))"
            )
        }
        adl_reset(device)
    }

    /// Test seams (control-side; strings allocate — never call on RT).
    func emulatorNameForTesting() -> String {
        guard let device, let name = adl_chipEmulatorName(device) else { return "" }
        return String(cString: name)
    }

    func numChipsForTesting() -> Int {
        guard let device else { return 0 }
        return Int(adl_getNumChipsObtained(device))
    }

    func bankCountForTesting() -> Int {
        Int(adl_getBanksCount())
    }

    func bankNamesForTesting() -> [String] {
        guard let names = adl_getBankNames() else { return [] }
        let count = Int(adl_getBanksCount())
        var out: [String] = []
        out.reserveCapacity(count)
        for i in 0..<count {
            if let bytes = names[i] {
                out.append(String(cString: bytes))
            }
        }
        return out
    }

    private func clampedChips(_ count: Int) -> Int {
        min(Self.maxNumChips, max(Self.minNumChips, count))
    }

    private func errorText() -> String {
        guard let device, let bytes = adl_errorInfo(device) else {
            return "unknown error"
        }
        return String(cString: bytes)
    }

    // MARK: - RT side (zero heap allocation, no locks)

    /// Full port factory reset (§5.5 defaults; programs/banks preserved like
    /// FluidSynthBackend — CompatEngine never re-sends them). Panic first so stuck voices die.
    ///
    /// GM/GM2/GS/XG: the matching mode-reset SysEx goes to libADLMIDI so its
    /// synth mode (which gates the XG-only vibrato NRPNs) follows the
    /// standard we decided, and its own realTime_ResetState does the rest
    /// (volume 100, expression 127, pan 64, brightness 127, bend/sensitivity,
    /// mod/aftertouch, vibrato speed/depth/delay, portamento, soft/sustain
    /// pedal, GS drum assignments). The old per-channel CC burst duplicated
    /// that, so only the RPN-null tail is kept (upstream leaves the RPN
    /// pointer at 0/0, where a stray CC6 would rewrite pitch-bend range).
    /// MT-32 is unchanged: CC burst with PBS ±12, upstream mode untouched.
    public func reset(port: UInt8, standard: MIDIStandard) {
        guard let device, port == 0 else { return }
        adl_panic(device)
        let modeReset: [UInt8]? =
            switch standard {
            case .gm1, .gm2: gmOnSysEx  // upstream has no GM2 On (0x0903)
            case .gs: gsResetSysEx
            case .xg: xgOnSysEx
            case .mt32: nil
            }
        if let modeReset {
            sendSysEx(device, modeReset)
            for channel: UInt8 in 0..<16 {
                cc(channel, 101, 127)
                cc(channel, 100, 127)
            }
        } else {
            for channel: UInt8 in 0..<16 {
                cc(channel, 7, 100)
                cc(channel, 11, 127)
                cc(channel, 10, 64)
                cc(channel, 1, 0)
                cc(channel, 64, 0)
                cc(channel, 66, 0)
                cc(channel, 67, 0)
                cc(channel, 69, 0)
                cc(channel, 5, 0)
                cc(channel, 65, 0)
                cc(channel, 91, 40)
                cc(channel, 93, 0)
                cc(channel, 94, 0)
                adl_rt_pitchBendML(device, channel, 64, 0)
                cc(channel, 101, 0)
                cc(channel, 100, 0)
                cc(channel, 6, 12)
                cc(channel, 38, 0)
                cc(channel, 101, 127)
                cc(channel, 100, 127)
            }
        }
        clearTracking()
        masterVol.snapTo(1.0)
    }

    public func send(_ events: UnsafeBufferPointer<TimedBackendEvent>) {
        guard let device else { return }
        for timed in events {
            // Single port; SequencerEngine routes here only for destPort 0.
            guard timed.port == 0, timed.channel < 16 else { continue }
            let ch = timed.channel
            switch timed.event {
            case .noteOn(let note, let velocity):
                if velocity == 0 {
                    noteOff(ch, note)
                } else {
                    _ = adl_rt_noteOn(device, ch, note, velocity)
                    markActive(ch, note)
                }
            case .noteOff(let note, _):
                noteOff(ch, note)
            case .controlChange(let controller, let value):
                // Native path: every CC (banks, RPN/NRPN, pedals, modes)
                // passes through raw for the library to interpret.
                adl_rt_controllerChange(device, ch, controller, value)
            case .programChange(let program):
                adl_rt_patchChange(device, ch, program)
            case .pitchBend(let value):
                adl_rt_pitchBendML(
                    device, ch, UInt8((value >> 7) & 0x7F), UInt8(value & 0x7F)
                )
            case .channelPressure(let pressure):
                adl_rt_channelAfterTouch(device, ch, pressure)
            case .polyPressure(let note, let pressure):
                adl_rt_noteAfterTouch(device, ch, note, pressure)
            case .setDrumChannel(let isDrum):
                assignDrumPart(device, channel: ch, isDrum: isDrum)
            case .selectPreset, .pitchBendRange, .channelFineTuning,
                .channelCoarseTuning, .modDepthRange,
                .drumKeyParameter, .sysEx,
                .tuningSelect, .sf2Generator, .awe32Parameter, .nativeParametersClear:
                break  // Unreachable: caps exclude catalog/MTS/raw paths.
            }
        }
    }

    public func setMasterVolume(port: UInt8, _ linearGain: Float) {
        guard port == 0 else { return }
        masterVol.setTarget(linearGain)
    }

    public func setMasterTuning(port: UInt8, coarseSemitones: Int8, fineCents: Float) {
        // Unreachable (no .masterTuning cap): silent no-op.
    }

    public func setEffectParameters(port: UInt8, _ params: EffectParameters) {
        // Unreachable (no effect caps): silent no-op.
    }

    public func setOctaveTuning(port: UInt8, channel: UInt8, _ tuning: OctaveTuning) {
        // Unreachable (no .octaveTuning cap): silent no-op.
    }

    /// Release-respecting note-offs for tracked sounding notes (tails ring).
    public func allNotesOff(port: UInt8?) {
        guard let device, port == nil || port == 0 else { return }
        for channel: UInt8 in 0..<16 {
            for key in 0..<Self.keyCount where isActive(channel, UInt8(key)) {
                adl_rt_noteOff(device, channel, UInt8(key))
            }
        }
        clearTracking()
    }

    /// Forced key-off on every channel/note (libADLMIDI's panic: release
    /// tails ring briefly — the library has no sample-instant mute).
    public func allSoundOff(port: UInt8?) {
        guard let device, port == nil || port == 0 else { return }
        adl_panic(device)
        clearTracking()
    }

    /// Stereo Float32 render: direct into caller buffers, then per-port
    /// master gain + pre-gain mix peaks. Zero heap allocation.
    public func render(
        left: UnsafeMutablePointer<Float>, right: UnsafeMutablePointer<Float>,
        frameCount: Int
    ) {
        guard frameCount > 0 else { return }
        precondition(
            frameCount <= Self.maxBlockFrames, "block exceeds 4096 (E17 contract)"
        )
        guard let device else {
            left.initialize(repeating: 0, count: frameCount)
            right.initialize(repeating: 0, count: frameCount)
            return
        }
        let byteCount = frameCount * MemoryLayout<Float>.size
        let got: Int32 = withUnsafePointer(to: &f32Format) { format in
            left.withMemoryRebound(to: UInt8.self, capacity: byteCount) { l in
                right.withMemoryRebound(to: UInt8.self, capacity: byteCount) { r in
                    adl_generateFormat(
                        device, Int32(frameCount * 2), l, r, format
                    )
                }
            }
        }
        // got counts samples (both channels); short/failed renders zero-fill.
        let haveFrames = got > 0 ? min(frameCount, Int(got) / 2) : 0
        if haveFrames < frameCount {
            (left + haveFrames).initialize(
                repeating: 0, count: frameCount - haveFrames
            )
            (right + haveFrames).initialize(
                repeating: 0, count: frameCount - haveFrames
            )
        }
        var peakL: Float = 0
        var peakR: Float = 0
        for i in 0..<frameCount {
            peakL = max(peakL, abs(left[i]))
            peakR = max(peakR, abs(right[i]))
            let gain = masterVol.next()
            left[i] *= gain
            right[i] *= gain
        }
        mixPeak = (peakL, peakR)
    }

    /// Pre-gain mix peak, gated by channel activity (an idle channel reports
    /// silence rather than the mix — the honest single-output approximation
    /// of FluidSynthBackend's per-channel dry peaks).
    public func peak(port: UInt8, channel: UInt8) -> (l: Float, r: Float) {
        guard port == 0, channel < Self.channelCount else { return (0, 0) }
        return activeCounts[Int(channel)] > 0 ? mixPeak : (0, 0)
    }

    // MARK: - Private RT helpers (all zero-alloc)

    private func cc(_ channel: UInt8, _ controller: UInt8, _ value: UInt8) {
        guard let device else { return }
        adl_rt_controllerChange(device, channel, controller, value)
    }

    private func sendSysEx(
        _ device: UnsafeMutablePointer<ADL_MIDIPlayer>, _ bytes: [UInt8]
    ) {
        _ = bytes.withUnsafeBufferPointer {
            adl_rt_systemExclusive(device, $0.baseAddress, $0.count)
        }
    }

    /// GS "40 1p 15 vv" rhythm-part assignment, the only drum switch the
    /// upstream library honours (doRolandSysEx 0x401015: vv 1/2 = drums,
    /// anything else melodic; the flag is cleared only by a GS-mode reset, so
    /// CompatEngine re-sends it after every reset). Part address p:
    /// ch1..9 -> 1..9, ch10 -> 0, ch11..16 -> A..F. Ch10 is skipped:
    /// upstream hard-wires channel 10 as percussion either way.
    private func assignDrumPart(
        _ device: UnsafeMutablePointer<ADL_MIDIPlayer>, channel: UInt8, isDrum: Bool
    ) {
        guard channel < 16, channel != 9 else { return }
        let part: UInt8 = channel < 9 ? channel + 1 : channel
        let addr1: UInt8 = 0x10 | part
        let value: UInt8 = isDrum ? 1 : 0
        let sum = (0x40 + Int(addr1) + 0x15 + Int(value)) & 0x7F
        let checksum = UInt8((128 - sum) & 0x7F)
        withUnsafeTemporaryAllocation(of: UInt8.self, capacity: 11) { buf in
            buf[0] = 0xF0
            buf[1] = 0x41
            buf[2] = 0x10
            buf[3] = 0x42
            buf[4] = 0x12
            buf[5] = 0x40
            buf[6] = addr1
            buf[7] = 0x15
            buf[8] = value
            buf[9] = checksum
            buf[10] = 0xF7
            _ = adl_rt_systemExclusive(device, buf.baseAddress, 11)
        }
    }

    private func noteOff(_ channel: UInt8, _ note: UInt8) {
        guard let device, note < Self.keyCount else { return }
        adl_rt_noteOff(device, channel, note)
        clearActive(channel, note)
    }

    private func bitIndex(_ channel: UInt8, _ note: UInt8) -> (word: Int, mask: UInt64) {
        let bit = Int(channel) * Self.keyCount + Int(note)
        return (bit / 64, UInt64(1) << UInt64(bit % 64))
    }

    private func markActive(_ channel: UInt8, _ note: UInt8) {
        guard note < Self.keyCount else { return }
        let (word, mask) = bitIndex(channel, note)
        activeBits[word] |= mask
        let count = Int(activeCounts[Int(channel)])
        activeCounts[Int(channel)] = UInt8(min(255, count + 1))
    }

    private func clearActive(_ channel: UInt8, _ note: UInt8) {
        guard note < Self.keyCount else { return }
        let (word, mask) = bitIndex(channel, note)
        activeBits[word] &= ~mask
        let count = Int(activeCounts[Int(channel)])
        activeCounts[Int(channel)] = UInt8(max(0, count - 1))
    }

    private func isActive(_ channel: UInt8, _ note: UInt8) -> Bool {
        guard note < Self.keyCount else { return false }
        let (word, mask) = bitIndex(channel, note)
        return activeBits[word] & mask != 0
    }

    /// In-place tracking clear (reassigning the arrays would allocate).
    private func clearTracking() {
        for i in activeBits.indices {
            activeBits[i] = 0
        }
        for i in activeCounts.indices {
            activeCounts[i] = 0
        }
    }
}
