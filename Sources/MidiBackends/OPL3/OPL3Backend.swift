// SPDX-License-Identifier: MIT
// In-house OPL3 backend. The engine is MIT and contains no third-party code.
// The bundled Fat Man bank is the same bank already inside libADLMIDI.
//
// One engine, 4 virtual chips by default, 16 MIDI channels, one port.
// Port master volume is a 5 ms LinearSmoothedGain applied in render, matching
// ADLMIDIBackend. A fixed level-match multiply sits on the same sample, before
// that smoother: output = engine * levelMatchGain * master. The smoother still
// ramps only when master volume changes, so the trim itself cannot click.
// Peaks are measured after the level match and before the smoother.
//
// Threading (@unchecked Sendable): the exclusive owner alone calls in.
// Control side (may allocate): configure, setNumChips, load of the bank.
// Render thread: send / render / reset / the live trims / smart clarity /
// allNotesOff / allSoundOff / peak. Those do not allocate.

import COPL3
import Foundation
import MidiCompat
import MidiEngineCore

public final class OPL3Backend: PeakReportingBackend, BackendParameterConfigurable,
    RuntimeFailureReportingBackend, @unchecked Sendable
{
    public static let defaultNumChips = 4
    public static let minNumChips = 1
    public static let maxNumChips = 6
    public static let maxBlockFrames = 4096
    /// Shown when the engine cannot be built and the player uses libADLMIDI.
    public static let fallbackNotice = "自製 OPL3 載入失敗，已改用 libADLMIDI。"
    /// Shown when a panic stays inside the engine and render has gone silent.
    public static let panicNotice = "自製 OPL3 發生錯誤，已改回 libADLMIDI。"
    /// Fixed trim so a song's overall level sits next to libADLMIDI. Not a setting.
    ///
    /// Measured on A-Train IV FNK.MID, Fat Man bank, 4 chips, 48 kHz, the first
    /// 12 seconds, after the mix stopped soft-clipping and the bank's Apogee
    /// volume law was used. The engine was 7.85 dB louder than libADLMIDI.
    /// −7.9 dB leaves that song a hair under the reference.
    /// `levelMatchGain` is the Float32 of 10^(−7.9/20).
    public static let levelMatchDB: Float = -7.9
    public static let levelMatchGain: Float = 0.4027170358
    /// `setBackendParameter` keys for the live trims (0/1 values for switches).
    public static let smartClarityParameterKey: UInt8 = 0
    public static let honkyTrimParameterKey: UInt8 = 1
    public static let modTremoloTrimParameterKey: UInt8 = 2
    private static let channelCount = 16
    private static let keyCount = 128

    public let id = "opl3"
    public let displayName = "自製 OPL3"
    public let supportedPortCount = 1
    public let capabilities: BackendCapabilities = [.masterVolume]

    private var device: OpaquePointer?
    private var currentSampleRate: Double = 48_000
    private var numChips = 4
    private var smart: Float = 0
    private var honky = true
    private var modTrem = true
    private var masterVol = LinearSmoothedGain(value: 1.0, sampleRate: 48_000)
    private var activeBits: [UInt64]
    private var activeCounts: [UInt8]
    private var mixPeak: (l: Float, r: Float) = (0, 0)
    /// Set on the render thread. consumeRuntimeFailure reports it once.
    private var failureLatched = false

    public init() {
        activeBits = [UInt64](
            repeating: 0, count: Self.channelCount * Self.keyCount / 64
        )
        activeCounts = [UInt8](repeating: 0, count: Self.channelCount)
    }

    deinit {
        if let device {
            opl_free(device)
        }
    }

    public var sampleRate: Double { currentSampleRate }

    /// Builds the in-house engine. A missing bank or a failed `opl_new`
    /// returns a configured libADLMIDI instead (4 chips, its own bank).
    public static func make(
        sampleRate: Double = 48_000,
        chips: Int = 4,
        smart: Float = 0,
        honky: Bool = true,
        modTremolo: Bool = true,
        bank: Data? = nil
    ) -> (backend: any AudioSynthBackend, fellBack: Bool) {
        let opl = OPL3Backend()
        opl.numChips = opl.clampedChips(chips)
        opl.smart = min(1, max(0, smart))
        opl.honky = honky
        opl.modTrem = modTremolo
        let bytes: Data
        if let bank {
            bytes = bank
        } else {
            bytes = (try? bundledBank()) ?? Data()
        }
        do {
            try opl.configure(sampleRate: sampleRate, bank: bytes)
            return (opl, false)
        } catch {
            let adl = ADLMIDIBackend()
            try? adl.configure(sampleRate: sampleRate)
            return (adl, true)
        }
    }

    public func configure(sampleRate: Double) throws {
        try configure(sampleRate: sampleRate, bank: try Self.bundledBank())
    }

    func configure(sampleRate: Double, bank: Data) throws {
        guard sampleRate > 0, sampleRate.isFinite else {
            throw EngineError.backendInitFailed("opl3: bad sample rate")
        }
        if let device {
            opl_free(device)
            self.device = nil
        }
        failureLatched = false
        currentSampleRate = sampleRate
        guard let device = opl_new(Float(sampleRate)) else {
            throw EngineError.backendInitFailed("opl3: opl_new failed")
        }
        self.device = device
        let rc: Int32 = bank.withUnsafeBytes { raw in
            guard let base = raw.baseAddress, raw.count > 0 else { return -1 }
            return opl_load_wopl(device, base.assumingMemoryBound(to: UInt8.self), raw.count)
        }
        guard rc == 0 else {
            throw EngineError.backendInitFailed("opl3: bank rejected")
        }
        guard opl_select_bank(device, 0) == 1 else {
            throw EngineError.backendInitFailed("opl3: bank 0 missing")
        }
        opl_set_chips(device, Int32(clampedChips(numChips)))
        opl_set_smart_clarity(device, smart)
        opl_set_honky_trim(device, honky ? 1 : 0)
        opl_set_mod_tremolo_trim(device, modTrem ? 1 : 0)
        opl_reset(device, 2)
        masterVol = LinearSmoothedGain(value: 1.0, sampleRate: sampleRate)
        clearTracking()
        mixPeak = (0, 0)
    }

    /// Control thread only. Chip changes rebuild the live backend; do not
    /// call this from the render thread.
    public func setNumChips(_ count: Int) {
        numChips = clampedChips(count)
        if let device {
            opl_set_chips(device, Int32(numChips))
        }
    }

    public func setSmartClarity(_ amount: Float) {
        smart = min(1, max(0, amount))
        if let device {
            opl_set_smart_clarity(device, smart)
        }
    }

    public func setHonkyTrim(_ enabled: Bool) {
        honky = enabled
        if let device {
            opl_set_honky_trim(device, enabled ? 1 : 0)
        }
    }

    public func setModTremoloTrim(_ enabled: Bool) {
        modTrem = enabled
        if let device {
            opl_set_mod_tremolo_trim(device, enabled ? 1 : 0)
        }
    }

    public func setBackendParameter(key: UInt8, value: Float) {
        switch key {
        case Self.smartClarityParameterKey:
            setSmartClarity(value)
        case Self.honkyTrimParameterKey:
            setHonkyTrim(value != 0)
        case Self.modTremoloTrimParameterKey:
            setModTremoloTrim(value != 0)
        default:
            break
        }
    }

    /// Render thread. True only the first time the engine has failed.
    public func consumeRuntimeFailure() -> Bool {
        guard let device, !failureLatched else { return false }
        if opl_failed(device) != 0 {
            failureLatched = true
            return true
        }
        return false
    }

    public func numChipsForTesting() -> Int { numChips }

    public func reset(port: UInt8, standard: MIDIStandard) {
        guard let device, port == 0 else { return }
        let pbs: UInt8 = standard == .mt32 ? 12 : 2
        opl_reset(device, pbs)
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
            opl_pitch_bend(device, channel, 8192)
            cc(channel, 101, 0)
            cc(channel, 100, 0)
            cc(channel, 6, pbs)
            cc(channel, 38, 0)
            cc(channel, 101, 127)
            cc(channel, 100, 127)
        }
        clearTracking()
        masterVol.snapTo(1.0)
    }

    public func send(_ events: UnsafeBufferPointer<TimedBackendEvent>) {
        guard let device else { return }
        for timed in events {
            guard timed.port == 0, timed.channel < 16 else { continue }
            let ch = timed.channel
            switch timed.event {
            case .noteOn(let note, let velocity):
                if velocity == 0 {
                    noteOff(ch, note)
                } else {
                    opl_note_on(device, ch, note, velocity)
                    markActive(ch, note)
                }
            case .noteOff(let note, _):
                noteOff(ch, note)
            case .controlChange(let controller, let value):
                opl_cc(device, ch, controller, value)
            case .programChange(let program):
                opl_program(device, ch, program)
            case .pitchBend(let value):
                opl_pitch_bend(device, ch, value)
            case .channelPressure(let pressure):
                opl_channel_pressure(device, ch, pressure)
            case .polyPressure(let note, let pressure):
                opl_key_pressure(device, ch, note, pressure)
            case .setDrumChannel, .selectPreset, .pitchBendRange,
                .channelFineTuning, .channelCoarseTuning, .modDepthRange,
                .voiceShaping, .drumKeyParameter, .sysEx,
                .tuningSelect, .sf2Generator, .awe32Parameter, .nativeParametersClear:
                break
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
        guard device != nil, port == nil || port == 0 else { return }
        for channel: UInt8 in 0..<16 {
            for key in 0..<Self.keyCount where isActive(channel, UInt8(key)) {
                noteOff(channel, UInt8(key))
            }
        }
        clearTracking()
    }

    public func allSoundOff(port: UInt8?) {
        guard let device, port == nil || port == 0 else { return }
        opl_panic(device)
        clearTracking()
    }

    public func render(
        left: UnsafeMutablePointer<Float>, right: UnsafeMutablePointer<Float>,
        frameCount: Int
    ) {
        guard frameCount > 0 else { return }
        precondition(frameCount <= Self.maxBlockFrames, "block exceeds 4096 (E17 contract)")
        guard let device else {
            left.initialize(repeating: 0, count: frameCount)
            right.initialize(repeating: 0, count: frameCount)
            return
        }
        opl_render(device, left, right, frameCount)
        // Constant multiply. No allocation, no lock. Master still steps the
        // 5 ms ramp one sample at a time; the level match does not ramp.
        let match = Self.levelMatchGain
        var peakL: Float = 0
        var peakR: Float = 0
        for i in 0..<frameCount {
            let matchedL = left[i] * match
            let matchedR = right[i] * match
            peakL = max(peakL, abs(matchedL))
            peakR = max(peakR, abs(matchedR))
            let master = masterVol.next()
            left[i] = matchedL * master
            right[i] = matchedR * master
        }
        mixPeak = (peakL, peakR)
    }

    public func peak(port: UInt8, channel: UInt8) -> (l: Float, r: Float) {
        guard port == 0, channel < Self.channelCount else { return (0, 0) }
        return activeCounts[Int(channel)] > 0 ? mixPeak : (0, 0)
    }

    /// Fat Man bank bytes, for tests that compare against a raw `opl_render`.
    public static func fatManBankForTesting() throws -> Data {
        try bundledBank()
    }

    private static func bundledBank() throws -> Data {
        // SwiftPM copies the file to the resource-bundle root, not OPL3/.
        guard
            let url = Bundle.module.url(forResource: "fatman", withExtension: "wopl")
                ?? Bundle.module.url(
                    forResource: "fatman", withExtension: "wopl", subdirectory: "OPL3")
        else {
            throw EngineError.backendInitFailed("opl3: fatman.wopl missing")
        }
        return try Data(contentsOf: url)
    }

    private func clampedChips(_ count: Int) -> Int {
        min(Self.maxNumChips, max(Self.minNumChips, count))
    }

    private func cc(_ channel: UInt8, _ controller: UInt8, _ value: UInt8) {
        guard let device else { return }
        opl_cc(device, channel, controller, value)
    }

    private func noteOff(_ channel: UInt8, _ note: UInt8) {
        guard let device, note < Self.keyCount else { return }
        opl_note_off(device, channel, note)
        clearActive(channel, note)
    }

    private func bitIndex(_ channel: UInt8, _ note: UInt8) -> (word: Int, mask: UInt64) {
        let bit = Int(channel) * Self.keyCount + Int(note)
        return (bit / 64, UInt64(1) << UInt64(bit % 64))
    }

    private func markActive(_ channel: UInt8, _ note: UInt8) {
        guard note < Self.keyCount else { return }
        let (word, mask) = bitIndex(channel, note)
        if activeBits[word] & mask == 0 {
            activeBits[word] |= mask
            let count = Int(activeCounts[Int(channel)])
            activeCounts[Int(channel)] = UInt8(min(255, count + 1))
        }
    }

    private func clearActive(_ channel: UInt8, _ note: UInt8) {
        guard note < Self.keyCount else { return }
        let (word, mask) = bitIndex(channel, note)
        if activeBits[word] & mask != 0 {
            activeBits[word] &= ~mask
            let count = Int(activeCounts[Int(channel)])
            activeCounts[Int(channel)] = UInt8(max(0, count - 1))
        }
    }

    private func isActive(_ channel: UInt8, _ note: UInt8) -> Bool {
        guard note < Self.keyCount else { return false }
        let (word, mask) = bitIndex(channel, note)
        return activeBits[word] & mask != 0
    }

    private func clearTracking() {
        for i in activeBits.indices { activeBits[i] = 0 }
        for i in activeCounts.indices { activeCounts[i] = 0 }
    }
}
