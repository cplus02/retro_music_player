// SPDX-License-Identifier: GPL-3.0-or-later
// OPL3 "original" mode regression: YMF262Backend(original: true) must
// reproduce ymfmidi 0.6.0 (pinned commit
// 94b0ab10f901c2208ffe8c28f7373e56a782dde7) player.cpp behavior with the
// bundled DMXOPL bank, where the professional mode
// (YMF262Backend(original: false), the default) deliberately diverges:
// 12 chips / allocator stealing / CC7 default 100 / CC11 expression /
// sustain pedal / mod wheel / portamento / pressures / CC120+CC123 /
// pitch-bend fine cents / AIL volume law / rhythm mode.
//
// Reference values were measured by running the pinned upstream C++
// OPLPlayer in /tmp against GENMIDI.wopl (same DMXOPL content):
//   prog0 n69 vel127 settle RMS 0.039768; CC11=0 identical;
//   explicit CC7=100 -> 0.030655 (ratio 1.297, default volume is 127);
//   CC64+note-off late RMS identical to no-pedal;
//   CC120/CC123/CC1/poly+channel pressure/CC5+CC65 all identical;
//   pan <32 left-only, >=96 right-only;
//   bend max +2 st (439.9 -> 493.3 Hz), RPN00 range 12 -> 879.8 Hz;
//   CC0 ignored in GM mode; drum ch9 n36 RMS 0.0289;
//   prog38 is single-2op in GM bank 0, prog0 is dual-2op
//   (carrier patch TLs 9/10, modulators 22/19).
// Absolute RMS is NOT compared across implementations (different gain
// stages: upstream has no professional calibration gain); only
// within-mode ratios, register writes, chip indices, and voice
// accounting are asserted, so the tests stay robust across platforms.

import Foundation
import MidiCompat
import MidiEngineCore
import Testing

@testable import MidiBackends

private func origTimed(_ event: BackendEvent, channel: UInt8 = 0) -> TimedBackendEvent {
    TimedBackendEvent(sampleOffset: 0, port: 0, channel: channel, event: event)
}

private func origTimedAt(
    _ event: BackendEvent, offset: Int32, channel: UInt8 = 0
) -> TimedBackendEvent {
    TimedBackendEvent(sampleOffset: offset, port: 0, channel: channel, event: event)
}

private func origSend(_ backend: YMF262Backend, _ events: [TimedBackendEvent]) {
    events.withUnsafeBufferPointer { backend.send($0) }
}

private func origRender(
    _ backend: YMF262Backend, seconds: Double, rate: Int = 48_000, blockSize: Int = 512
) -> (l: [Float], r: [Float]) {
    let frames = Int(Double(rate) * seconds)
    var l = [Float](repeating: 0, count: frames)
    var r = [Float](repeating: 0, count: frames)
    var done = 0
    while done < frames {
        let n = min(blockSize, frames - done)
        l.withUnsafeMutableBufferPointer { lp in
            r.withUnsafeMutableBufferPointer { rp in
                backend.render(
                    left: lp.baseAddress! + done, right: rp.baseAddress! + done,
                    frameCount: n)
            }
        }
        done += n
    }
    return (l, r)
}

private func origRMS(_ s: ArraySlice<Float>) -> Float {
    guard !s.isEmpty else { return 0 }
    var sum: Float = 0
    for v in s { sum += v * v }
    return (sum / Float(s.count)).squareRoot()
}

private func origPeak(_ s: ArraySlice<Float>) -> Float {
    s.reduce(0) { max($0, abs($1)) }
}

private func makeOriginal() throws -> YMF262Backend {
    let backend = YMF262Backend(original: true)
    try backend.configure(sampleRate: 48_000)
    return backend
}

private func makeProfessional() throws -> YMF262Backend {
    let backend = YMF262Backend(original: false)
    try backend.configure(sampleRate: 48_000)
    return backend
}

@Test func professionalLevelTracksOriginalOnMatchedFluteChord() throws {
    func measure(_ backend: YMF262Backend) -> (rms: Float, peak: Float) {
        origSend(
            backend,
            [
                origTimed(.programChange(73)),
                origTimed(.controlChange(controller: 7, value: 100)),
                origTimed(.noteOn(note: 60, velocity: 100)),
                origTimed(.noteOn(note: 64, velocity: 100)),
                origTimed(.noteOn(note: 67, velocity: 100)),
            ])
        let audio = origRender(backend, seconds: 0.5)
        return (origRMS(audio.l[4800...]), max(origPeak(audio.l[...]), origPeak(audio.r[...])))
    }
    let original = try measure(makeOriginal())
    let professional = try measure(makeProfessional())
    let delta = 20 * log10(professional.rms / original.rms)
    print("FM flute chord: original \(original), professional \(professional), delta \(delta) dB")
    #expect(abs(delta) < 4)
    #expect(professional.peak < 1)
}

/// Key-on B-register addresses (any chip bank) in recording order.
private func origKeyOnAddresses(_ backend: YMF262Backend) -> [UInt16] {
    backend.recordedRegisterWrites().compactMap {
        (0xB0...0xB8).contains($0.address & 0xFF) && $0.data & 0x20 != 0 ? $0.address : nil
    }
}

/// (carrierTLs, modulatorTLs) low-6-bit values for the voices keyed in
/// the whole recording, last write per operator (mirrors the proven
/// builtinVoiceTLs logic in YMF262BackendTests).
private func origVoiceTLs(
    _ backend: YMF262Backend
) -> (carriers: Set<UInt8>, modulators: Set<UInt8>) {
    let all = backend.recordedRegisterWrites()
    var carriers: Set<UInt8> = []
    var modulators: Set<UInt8> = []
    for keyAddr in Set(origKeyOnAddresses(backend)) {
        let offset = Int(keyAddr & 0xFF) - 0xB0
        guard
            let channel = (0..<18).first(where: {
                OPL3RegisterPlan.channelOffset($0) == offset
            })
        else { continue }
        let ops = OPL3RegisterPlan.operatorOpnums(channel: channel, fourOperator: false)
        if ops.count >= 2 {
            let bankBit = keyAddr & 0x100
            func lastLevel(_ opnum: Int) -> UInt8? {
                let reg = UInt16(OPL3RegisterPlan.register(opnum: opnum, kind: .level))
                return (all.last { $0.address == reg || $0.address == bankBit | reg }?.data)
                    .map { $0 & 0x3F }
            }
            if let mod = lastLevel(ops[0]) { modulators.insert(mod) }
            if let car = lastLevel(ops[1]) { carriers.insert(car) }
        }
    }
    return (carriers, modulators)
}

/// Single-frequency amplitude (Goertzel) at 48 kHz.
private func origToneAmplitude(_ s: ArraySlice<Float>, hz: Double) -> Double {
    let w = 2 * Double.pi * hz / 48_000
    let cw = 2 * cos(w)
    var s0 = 0.0
    var s1 = 0.0
    var s2 = 0.0
    for v in s {
        s0 = Double(v) + cw * s1 - s2
        s2 = s1
        s1 = s0
    }
    let power = s1 * s1 + s2 * s2 - cw * s1 * s2
    return (max(power, 0)).squareRoot() / Double(max(s.count, 1))
}

private func origPeakHz(_ s: ArraySlice<Float>) -> Double {
    var bestHz = 0.0
    var bestAmp = -1.0
    var hz = 200.0
    while hz < 1200 {
        let amp = origToneAmplitude(s, hz: hz)
        if amp > bestAmp {
            bestAmp = amp
            bestHz = hz
        }
        hz *= 1.003
    }
    return bestHz
}

/// RMS of a settled window (0.2 s in, 0.8 s span) of a 1 s render.
private func origSettledRMS(_ audio: (l: [Float], r: [Float])) -> Float {
    origRMS(audio.l[9600..<48_000])
}

@Test func originalForcedOneChipAndSetNumChipsIsNoOp() throws {
    let backend = YMF262Backend(original: true)
    #expect(backend.numChipsForTesting() == 1)
    backend.setNumChips(12)
    #expect(backend.numChipsForTesting() == 1, "original mode is one chip (upstream default)")
    backend.setNumChips(0)
    #expect(backend.numChipsForTesting() == 1)
    try backend.configure(sampleRate: 48_000)
    #expect(backend.numChipsForTesting() == 1)
    backend.setNumChips(6)
    #expect(backend.numChipsForTesting() == 1)
    // Professional contrast: default constructor is the 12-chip mode.
    let pro = YMF262Backend(original: false)
    #expect(pro.numChipsForTesting() == 12)
}

@Test func originalWritesOnlyChipZeroAndNeverBDRegister() throws {
    // Upstream has no rhythm mode and no deep-bits writes: 0xBD is
    // never written at all, and every write lands on chip 0.
    let backend = try makeOriginal()
    backend.setRegisterRecordingEnabled(true)
    origSend(
        backend,
        [
            origTimed(.programChange(0)),
            origTimed(.noteOn(note: 60, velocity: 127)),
            origTimed(.noteOn(note: 36, velocity: 127), channel: 9),
        ])
    _ = origRender(backend, seconds: 0.2)
    let withChip = backend.recordedRegisterWritesWithChipForTesting()
    #expect(!withChip.isEmpty)
    #expect(withChip.allSatisfy { $0.chip == 0 }, "original mode: single chip")
    #expect(
        !withChip.contains { ($0.address & 0xFF) == 0xBD },
        "original mode must never write the BD rhythm/deep register")
}

@Test func originalDefaultVolumeIs127RegisterExact() throws {
    // Upstream MIDIChannel.volume defaults to 127: vel127 -> index
    // (127*127)>>9 = 31 -> attenuation 0 -> patch carrier TLs exact.
    // Professional defaults CC7 to 100 -> attenuation 3.
    func carriers(cc7: UInt8?, original: Bool) throws -> Set<UInt8> {
        let backend = try (original ? makeOriginal() : makeProfessional())
        backend.setRegisterRecordingEnabled(true)
        var events: [TimedBackendEvent] = []
        if let cc7 { events.append(origTimed(.controlChange(controller: 7, value: cc7))) }
        events.append(origTimed(.noteOn(note: 60, velocity: 127)))
        origSend(backend, events)
        _ = origRender(backend, seconds: 0.05)
        return origVoiceTLs(backend).carriers
    }
    #expect(try carriers(cc7: nil, original: true) == [9, 10], "original default CC7=127")
    #expect(try carriers(cc7: 127, original: true) == [9, 10])
    #expect(try carriers(cc7: 100, original: true) == [12, 13])
    #expect(try carriers(cc7: nil, original: false) == [12, 13], "professional default CC7=100")
    #expect(try origVoiceTLs(try makeOriginal()).carriers.isEmpty)  // no notes keyed yet
}

@Test func originalDefaultVolumeIs127AudioRatio() throws {
    // Upstream C++ measured default/explicit-100 RMS ratio 1.297.
    func settledRMS(cc7: UInt8?) throws -> Float {
        let backend = try makeOriginal()
        var events: [TimedBackendEvent] = []
        if let cc7 { events.append(origTimed(.controlChange(controller: 7, value: cc7))) }
        events.append(origTimed(.noteOn(note: 69, velocity: 127)))
        origSend(backend, events)
        return origSettledRMS(origRender(backend, seconds: 1.0))
    }
    let dflt = try settledRMS(cc7: nil)
    let explicit = try settledRMS(cc7: 100)
    #expect(dflt > 0 && explicit > 0)
    let ratio = dflt / explicit
    #expect(ratio > 1.12 && ratio < 1.60, "default(127)/CC7=100 RMS ratio \(ratio), upstream 1.297")
}

@Test func originalExpressionCC11Ignored() throws {
    // Upstream midiControlChange has no CC11 case. Professional mode
    // applies CC11 (CC11=0 -> attenuation 80 -> carriers silent).
    func settledRMS(cc11Before: UInt8?, cc11Live: UInt8?, original: Bool) throws -> Float {
        let backend = try (original ? makeOriginal() : makeProfessional())
        var events: [TimedBackendEvent] = [origTimed(.controlChange(controller: 7, value: 127))]
        if let cc11Before {
            events.append(origTimed(.controlChange(controller: 11, value: cc11Before)))
        }
        events.append(origTimed(.noteOn(note: 69, velocity: 127)))
        origSend(backend, events)
        _ = origRender(backend, seconds: 0.1)
        if let cc11Live {
            origSend(backend, [origTimed(.controlChange(controller: 11, value: cc11Live))])
        }
        return origSettledRMS(origRender(backend, seconds: 1.0))
    }
    let control = try settledRMS(cc11Before: nil, cc11Live: nil, original: true)
    let preZero = try settledRMS(cc11Before: 0, cc11Live: nil, original: true)
    let liveZero = try settledRMS(cc11Before: nil, cc11Live: 0, original: true)
    #expect(control > 0)
    #expect(
        preZero / control > 0.8 && preZero / control < 1.25,
        "CC11=0 before note-on: \(preZero / control)")
    #expect(
        liveZero / control > 0.8 && liveZero / control < 1.25, "live CC11=0: \(liveZero / control)")
    // TL registers also unmoved by CC11 in original mode.
    let backend = try makeOriginal()
    backend.setRegisterRecordingEnabled(true)
    origSend(
        backend,
        [
            origTimed(.controlChange(controller: 7, value: 127)),
            origTimed(.controlChange(controller: 11, value: 0)),
            origTimed(.noteOn(note: 60, velocity: 127)),
        ])
    _ = origRender(backend, seconds: 0.05)
    #expect(origVoiceTLs(backend).carriers == [9, 10])
    // Professional contrast: CC11=0 nearly silences the same note.
    let proControl = try settledRMS(cc11Before: nil, cc11Live: nil, original: false)
    let proZero = try settledRMS(cc11Before: 0, cc11Live: nil, original: false)
    #expect(
        proControl > 0 && proZero / proControl < 0.1,
        "professional CC11=0 ratio \(proZero / proControl)")
}

@Test func originalSustainPedalIgnored() throws {
    // Compare identical timing: the release tail depends on the exact
    // key-off frame. A held-key control must differ from both releases.
    func samples(pedal: Bool, release: Bool) throws -> [Float] {
        let backend = try makeOriginal()
        origSend(
            backend, [origTimed(.programChange(38)), origTimed(.noteOn(note: 69, velocity: 127))])
        _ = origRender(backend, seconds: 0.25)
        if pedal {
            origSend(backend, [origTimed(.controlChange(controller: 64, value: 127))])
        }
        _ = origRender(backend, seconds: 0.02)
        if release { origSend(backend, [origTimed(.noteOff(note: 69, velocity: 0))]) }
        return origRender(backend, seconds: 0.5).l
    }
    let released = try samples(pedal: false, release: true)
    let pedalled = try samples(pedal: true, release: true)
    let held = try samples(pedal: true, release: false)
    #expect(pedalled.elementsEqual(released))
    #expect(!pedalled.elementsEqual(held))
}

@Test func originalAllSoundOffControllersIgnoredViaSend() throws {
    // Upstream midiControlChange has no CC120/CC123 case. (The
    // backend allSoundOff() API is a transport obligation and still
    // silences; this pins only the CC path.) Decisive pin: the CC
    // produces zero register writes — no key-off, no SR=0xFF
    // silenceVoice — so the note keeps sounding for as long as it
    // would without the CC (an allNotesOff-style release tail would
    // still pass a short-window RMS check, hence the register pin).
    func settledRMS(cc: UInt8?) throws -> Float {
        let backend = try makeOriginal()
        origSend(backend, [origTimed(.noteOn(note: 69, velocity: 127))])
        _ = origRender(backend, seconds: 0.1)
        if let cc {
            origSend(backend, [origTimed(.controlChange(controller: cc, value: 0))])
            _ = origRender(backend, seconds: 0.05)
        }
        return origSettledRMS(origRender(backend, seconds: 1.0))
    }
    func segmentWritesAfterCC(_ cc: UInt8) throws -> Int {
        let backend = try makeOriginal()
        backend.setRegisterRecordingEnabled(true)
        origSend(backend, [origTimed(.noteOn(note: 69, velocity: 127))])
        _ = origRender(backend, seconds: 0.1)
        let mark = backend.recordedRegisterWrites().count
        origSend(backend, [origTimed(.controlChange(controller: cc, value: 0))])
        _ = origRender(backend, seconds: 0.02)
        return backend.recordedRegisterWrites().count - mark
    }
    let control = try settledRMS(cc: nil)
    #expect(control > 0)
    for cc in [UInt8(120), 123] {
        let after = try settledRMS(cc: cc)
        let ratio = after / control
        #expect(ratio > 0.7 && ratio < 1.45, "CC\(cc) must be ignored: ratio \(ratio)")
        #expect(
            try segmentWritesAfterCC(cc) == 0,
            "CC\(cc) must produce zero register writes (still sounding)")
    }
}

@Test func originalModWheelAndPressuresIgnored() throws {
    // Upstream ignores CC1, channel pressure, and poly pressure:
    // none of them reaches a register write (no BD depth bits, no
    // detune). The zero-write segment pin is decisive where an RMS
    // ratio alone could pass a subtle vibrato/detune implementation.
    func variantEvent(_ variant: Int) -> BackendEvent {
        switch variant {
        case 1: return .controlChange(controller: 1, value: 127)
        case 2: return .channelPressure(127)
        default: return .polyPressure(note: 69, pressure: 127)
        }
    }
    func settledRMS(variant: Int) throws -> Float {
        let backend = try makeOriginal()
        origSend(
            backend, [origTimed(.programChange(38)), origTimed(.noteOn(note: 69, velocity: 127))])
        _ = origRender(backend, seconds: 0.1)
        origSend(backend, [origTimed(variantEvent(variant))])
        return origSettledRMS(origRender(backend, seconds: 1.0))
    }
    func segmentWritesAfterVariant(_ variant: Int) throws -> Int {
        let backend = try makeOriginal()
        backend.setRegisterRecordingEnabled(true)
        origSend(
            backend, [origTimed(.programChange(38)), origTimed(.noteOn(note: 69, velocity: 127))])
        _ = origRender(backend, seconds: 0.1)
        let mark = backend.recordedRegisterWrites().count
        origSend(backend, [origTimed(variantEvent(variant))])
        _ = origRender(backend, seconds: 0.02)
        return backend.recordedRegisterWrites().count - mark
    }
    let control = try settledRMS(variant: 0)
    #expect(control > 0)
    for variant in 0...2 {
        let got = try settledRMS(variant: variant)
        let ratio = got / control
        #expect(ratio > 0.8 && ratio < 1.25, "variant \(variant) must be ignored: ratio \(ratio)")
        #expect(
            try segmentWritesAfterVariant(variant) == 0,
            "variant \(variant) must produce zero register writes")
    }
}

@Test func originalPortamentoIgnored() throws {
    // Upstream has no CC5/CC65 case: a legato second note lands
    // immediately at its own pitch, identical with/without the CCs.
    func lateTone(withPortamento: Bool) throws -> (rms: Float, hz: Double) {
        let backend = try makeOriginal()
        var pre: [TimedBackendEvent] = [origTimed(.programChange(38))]
        if withPortamento {
            pre.append(origTimed(.controlChange(controller: 5, value: 127)))
            pre.append(origTimed(.controlChange(controller: 65, value: 127)))
        }
        pre.append(origTimed(.noteOn(note: 60, velocity: 127)))
        origSend(backend, pre)
        _ = origRender(backend, seconds: 0.25)
        origSend(backend, [origTimed(.noteOff(note: 60, velocity: 0))])
        _ = origRender(backend, seconds: 0.02)
        origSend(backend, [origTimed(.noteOn(note: 72, velocity: 127))])
        let audio = origRender(backend, seconds: 0.5)
        let window = audio.l[12_000..<24_000]
        return (origRMS(window), origPeakHz(window))
    }
    let control = try lateTone(withPortamento: false)
    let porta = try lateTone(withPortamento: true)
    #expect(control.rms > 0)
    #expect(porta.rms / control.rms > 0.8 && porta.rms / control.rms < 1.25)
    // C5 = 523.25 Hz; a glide would still be travelling / smeared.
    #expect(abs(porta.hz - 523.25) / 523.25 < 0.04, "legato note must land at C5, got \(porta.hz)")
}

@Test func originalPanThresholdsAre32And96() throws {
    // Upstream updatePanning: <32 left only, >=96 right only.
    func panRMS(pan: UInt8) throws -> (l: Float, r: Float) {
        let backend = try makeOriginal()
        origSend(
            backend,
            [
                origTimed(.controlChange(controller: 10, value: pan)),
                origTimed(.noteOn(note: 69, velocity: 127)),
            ])
        let audio = origRender(backend, seconds: 1.0)
        return (origSettledRMS(audio), origRMS(audio.r[9600..<48_000]))
    }
    let left = try panRMS(pan: 31)
    #expect(left.l > 0 && left.r / left.l < 0.01, "pan 31 left only: \(left)")
    let centerLow = try panRMS(pan: 32)
    #expect(centerLow.l > 0 && centerLow.r > 0, "pan 32 both: \(centerLow)")
    let right = try panRMS(pan: 96)
    #expect(right.r > 0 && right.l / right.r < 0.01, "pan 96 right only: \(right)")
}

@Test func originalBendRangeCoarseOnlyCentsIgnored() throws {
    // Upstream: bendRange default 2, RPN00+CC6 sets coarse only;
    // fine (CC38 / cents) is never read. Measured upstream:
    // 439.9 Hz plain, 493.3 Hz at full bend, 879.8 Hz with range 12.
    func bentHz(rangeSemitones: UInt8, rangeCents: UInt8, bend: UInt16) throws -> Double {
        let backend = try makeOriginal()
        origSend(
            backend,
            [
                origTimed(.programChange(38)),
                origTimed(.pitchBendRange(semitones: rangeSemitones, cents: rangeCents)),
                origTimed(.noteOn(note: 69, velocity: 127)),
            ])
        _ = origRender(backend, seconds: 0.25)
        origSend(backend, [origTimed(.pitchBend(value: bend))])
        _ = origRender(backend, seconds: 0.05)
        let audio = origRender(backend, seconds: 0.5)
        return origPeakHz(audio.l[6000..<24_000])
    }
    let plain = try bentHz(rangeSemitones: 2, rangeCents: 0, bend: 8192)
    #expect(abs(plain - 440) / 440 < 0.035, "A4 plain: \(plain)")
    let bent = try bentHz(rangeSemitones: 2, rangeCents: 0, bend: 16_383)
    #expect(abs(bent - 493.88) / 493.88 < 0.04, "full bend +2st: \(bent)")
    let octave = try bentHz(rangeSemitones: 12, rangeCents: 0, bend: 16_383)
    #expect(abs(octave - 880) / 880 < 0.04, "range 12 full bend: \(octave)")
    // Cents ignored: 50 cents would put full bend at ~507.5 Hz.
    let withCents = try bentHz(rangeSemitones: 2, rangeCents: 50, bend: 16_383)
    #expect(abs(withCents - 493.88) / 493.88 < 0.03, "fine cents must be ignored: \(withCents)")
}

@Test func originalCapacity18StealsOldest() throws {
    // One chip = 18 voices. Program 38 is single-2op in GM bank 0,
    // so 18 notes fill the chip; the 19th steals the oldest voice
    // (upstream findVoice third pass) and counts as stolen.
    let backend = try makeOriginal()
    backend.setRegisterRecordingEnabled(true)
    origSend(backend, [origTimed(.programChange(38))])
    _ = backend.consumeDroppedVoiceCount()
    var firstKeyAddr: UInt16?
    for key in 36..<54 {
        origSend(backend, [origTimed(.noteOn(note: UInt8(key), velocity: 127))])
        _ = origRender(backend, seconds: 0.01)  // tick voice durations
        if firstKeyAddr == nil {
            firstKeyAddr = origKeyOnAddresses(backend).first
        }
    }
    let filled = origKeyOnAddresses(backend)
    #expect(filled.count == 18, "18 single voices keyed: \(filled.count)")
    #expect(Set(filled).count == 18, "18 distinct physical channels")
    #expect(backend.consumeDroppedVoiceCount() == 0)
    origSend(backend, [origTimed(.noteOn(note: 60, velocity: 127))])
    _ = origRender(backend, seconds: 0.01)
    #expect(backend.consumeDroppedVoiceCount() == 1, "19th note must steal")
    #expect(backend.droppedVoiceDiagnostic == .ymf262VoiceStolen)
    let after = origKeyOnAddresses(backend)
    #expect(after.count == 19)
    #expect(Set(after).count == 18, "steal reuses a slot, still 18 physical channels")
    #expect(after.last == firstKeyAddr, "oldest voice (first note) must be the victim")
    // Professional contrast: 19 notes fit easily in 12 chips.
    let pro = try makeProfessional()
    origSend(pro, [origTimed(.programChange(38))])
    _ = pro.consumeDroppedVoiceCount()
    for key in 36..<54 {
        origSend(pro, [origTimed(.noteOn(note: UInt8(key), velocity: 127))])
    }
    origSend(pro, [origTimed(.noteOn(note: 60, velocity: 127))])
    #expect(pro.consumeDroppedVoiceCount() == 0, "professional mode must not steal at 19 notes")
}

@Test func originalReleasedVoiceReusedWithoutSteal() throws {
    // Upstream findVoice first pass prefers a released voice over
    // stealing a sounding one.
    let backend = try makeOriginal()
    backend.setRegisterRecordingEnabled(true)
    origSend(backend, [origTimed(.programChange(38))])
    for key in 36..<54 {
        origSend(backend, [origTimed(.noteOn(note: UInt8(key), velocity: 127))])
        _ = origRender(backend, seconds: 0.01)
    }
    let firstKeyAddr = origKeyOnAddresses(backend).first
    _ = backend.consumeDroppedVoiceCount()
    origSend(backend, [origTimed(.noteOff(note: 36, velocity: 0))])
    _ = origRender(backend, seconds: 0.05)
    origSend(backend, [origTimed(.noteOn(note: 60, velocity: 127))])
    _ = origRender(backend, seconds: 0.01)
    #expect(backend.consumeDroppedVoiceCount() == 0, "released voice reuse is not a steal")
    #expect(
        origKeyOnAddresses(backend).last == firstKeyAddr, "new note must reuse the released slot")
    let audio = origRender(backend, seconds: 0.1)
    #expect(origPeak(audio.l[...]) > 0)
}

@Test func originalVelocityZeroNoteOnIsNoteOff() throws {
    // Upstream midiNoteOn with velocity 0 forwards to midiNoteOff:
    // the keyed B register is written with the key bit cleared.
    let backend = try makeOriginal()
    backend.setRegisterRecordingEnabled(true)
    origSend(backend, [origTimed(.noteOn(note: 69, velocity: 127))])
    _ = origRender(backend, seconds: 0.05)
    let keyed = origKeyOnAddresses(backend)
    #expect(keyed.count == 2, "prog0 dual-2op keys two voices: \(keyed)")
    let mark = backend.recordedRegisterWrites().count
    origSend(backend, [origTimed(.noteOn(note: 69, velocity: 0))])
    _ = origRender(backend, seconds: 0.05)
    let segment = Array(backend.recordedRegisterWrites().dropFirst(mark))
    for addr in keyed {
        #expect(
            segment.contains { $0.address == addr && $0.data & 0x20 == 0 },
            "velocity-0 note-on must key off \(String(addr, radix: 16))")
    }
}

@Test func originalBankSelectIgnoredInGMMode() throws {
    // Upstream: CC0 selects the bank only in GS mode, CC32 only in
    // XG/GM2 mode. Default GM mode ignores both, so CC0=8 (the GS
    // bank whose prog0 is true-4op) must not produce a 0x104 four-op
    // enable, and the audio matches the no-CC0 control.
    func scenario(cc0: UInt8?) throws -> (rms: Float, fourOpLite: Bool) {
        let backend = try makeOriginal()
        backend.setRegisterRecordingEnabled(true)
        var events: [TimedBackendEvent] = []
        if let cc0 { events.append(origTimed(.controlChange(controller: 0, value: cc0))) }
        events.append(origTimed(.noteOn(note: 69, velocity: 127)))
        origSend(backend, events)
        let audio = origRender(backend, seconds: 1.0)
        let lite = backend.recordedRegisterWrites().contains {
            $0.address == 0x104 && $0.data & 0x01 != 0
        }
        return (origSettledRMS(audio), lite)
    }
    let control = try scenario(cc0: nil)
    let withCC0 = try scenario(cc0: 8)
    #expect(control.rms > 0 && !control.fourOpLite)
    #expect(!withCC0.fourOpLite, "CC0 must be ignored in GM mode")
    let ratio = withCC0.rms / control.rms
    #expect(ratio > 0.8 && ratio < 1.25, "CC0=8 must not change GM prog0 audio: \(ratio)")
}

@Test func originalDrumChannelSoundsByFixedNote() throws {
    // Upstream: channel 9 is percussion from reset; findPatch uses
    // the note-keyed drum patch at its fixed pitch through ordinary
    // melodic voices (no BD rhythm triggers — see the 0xBD test).
    let backend = try makeOriginal()
    origSend(backend, [origTimed(.noteOn(note: 36, velocity: 127), channel: 9)])
    let audio = origRender(backend, seconds: 0.5)
    #expect(origRMS(audio.l[...]) > 0.002, "drum hit must sound: \(origRMS(audio.l[...]))")
    #expect(origPeak(audio.l[...]) > 0.01, "drum hit must attack: \(origPeak(audio.l[...]))")
    // A melodic channel playing the same key/program also sounds
    // (fixed-note drum patch vs melodic patch are both audible);
    // the drum channel must not be silent or special-cased away.
    let melodic = try makeOriginal()
    origSend(melodic, [origTimed(.noteOn(note: 60, velocity: 127))])
    _ = origRender(melodic, seconds: 0.1)
    #expect(origPeak(origRender(melodic, seconds: 0.1).l[...]) > 0)
}

// MARK: - Master volume smoothing / hard mute / shortest-note regressions
//
// Pins from the FMRT/FMParity review of the original-mode render
// path: gain must advance per output frame (not per render block),
// allSoundOff must discard already-queued FIFO audio (not just key
// off), and justChanged/duration must tick at MIDI event-batch
// boundaries (sampleOffset groups / send-buffer ends), not render
// boundaries, so sub-frame notes still release.

@Test func originalMasterVolumeFadesPerFrameNotPerBlock() throws {
    // LinearSmoothedGain ramps over 5 ms (240 frames at 48 kHz) when
    // stepped per frame. Stepping once per 512-frame block stretched
    // the fade to ~2.56 s and made it block-size dependent. The 5 Hz
    // highpass tail keeps decaying after the gain reaches zero, so
    // the decisive windows are 20-60 ms (mid) and 150-300 ms (late)
    // against the pre-mute loudness, at two block sizes.
    func scenario(blockSize: Int) throws -> (loud: Float, mid: Float, late: Float, restored: Float)
    {
        let backend = try makeOriginal()
        origSend(backend, [origTimed(.noteOn(note: 69, velocity: 127))])
        let loudAudio = origRender(backend, seconds: 0.3, blockSize: blockSize)
        let loud = origRMS(loudAudio.l[9600..<14_400])
        backend.setMasterVolume(port: 0, 0)
        let muted = origRender(backend, seconds: 0.3, blockSize: blockSize)
        let mid = origRMS(muted.l[960..<2880])
        let late = origRMS(muted.l[7200..<14_400])
        backend.setMasterVolume(port: 0, 1)
        let back = origRender(backend, seconds: 0.3, blockSize: blockSize)
        let restored = origRMS(back.l[7200..<14_400])
        return (loud, mid, late, restored)
    }
    for blockSize in [512, 64] {
        let s = try scenario(blockSize: blockSize)
        #expect(s.loud > 0)
        #expect(
            s.late < s.loud / 10,
            "block \(blockSize): gain must reach zero within 150 ms, late/loud \(s.late / s.loud)")
        #expect(
            s.mid < s.loud * 0.85,
            "block \(blockSize): 20-60 ms window must already be fading, mid/loud \(s.mid / s.loud)"
        )
        #expect(
            s.restored > s.loud / 2,
            "block \(blockSize): volume must restore after ramp-back, \(s.restored / s.loud)")
    }
}

@Test func originalAllSoundOffHardMuteClearsQueuedAudio() throws {
    // Patch-changing note-ons synthesize 48 native samples into the
    // FIFO per voice before any render. allSoundOff must discard
    // that queued PCM (chip reset + FIFO/HP clear), not merely key
    // the voices off: the next render must be exactly silent, and a
    // fresh note afterwards must sound normally.
    func queuePatchChangeNotes(_ backend: YMF262Backend) {
        for program in [UInt8(0), 10, 20, 30, 40, 50] {
            origSend(
                backend,
                [
                    origTimed(.programChange(program)),
                    origTimed(.noteOn(note: 60, velocity: 127)),
                ])
        }
    }
    // Control: without the mute, the queued notes really do sound,
    // so the silence below cannot pass vacuously.
    let control = try makeOriginal()
    queuePatchChangeNotes(control)
    let controlAudio = origRender(control, seconds: 0.05)
    #expect(origPeak(controlAudio.l[...]) > 0.01, "queued notes must be audible without mute")
    // Hard mute before the first render discards the queue.
    let backend = try makeOriginal()
    queuePatchChangeNotes(backend)
    backend.allSoundOff(port: 0)
    let muted = origRender(backend, seconds: 0.1)
    #expect(
        muted.l.allSatisfy { $0 == 0 } && muted.r.allSatisfy { $0 == 0 },
        "allSoundOff must discard queued FIFO audio, not play it through")
    // A new note after the hard mute sounds normally (patch identity
    // was invalidated, so it takes the full updatePatch path).
    origSend(backend, [origTimed(.noteOn(note: 69, velocity: 127))])
    let after = origRender(backend, seconds: 0.3)
    #expect(origRMS(after.l[4800..<14_400]) > 0.001, "note after allSoundOff must sound")
}

@Test func originalShortestNoteReleasedAcrossTickBoundary() throws {
    // Upstream ticks justChanged/duration between sequence event
    // groups even when zero samples elapse. The driver mirrors this
    // at sampleOffset-group boundaries and send-buffer ends. Both
    // groupings of a sub-frame note must release: (a) note-on at
    // offset 0 and note-off at offset 1 in one send buffer, with no
    // render between; (b) the same split across two send calls.
    // (Same-offset on->off remains the upstream same-tick quirk and
    // is deliberately not pinned here.)
    func shortestNote(splitAcrossSends: Bool) throws -> (keyOffWritten: Bool, tailRMS: Float) {
        let backend = try makeOriginal()
        backend.setRegisterRecordingEnabled(true)
        origSend(backend, [origTimed(.programChange(38))])
        if splitAcrossSends {
            origSend(backend, [origTimedAt(.noteOn(note: 69, velocity: 127), offset: 0)])
            origSend(backend, [origTimedAt(.noteOff(note: 69, velocity: 0), offset: 1)])
        } else {
            origSend(
                backend,
                [
                    origTimedAt(.noteOn(note: 69, velocity: 127), offset: 0),
                    origTimedAt(.noteOff(note: 69, velocity: 0), offset: 1),
                ])
        }
        let keyed = origKeyOnAddresses(backend)
        #expect(keyed.count == 1, "prog38 single-2op must key exactly one voice: \(keyed)")
        _ = origRender(backend, seconds: 0.05)
        let writes = backend.recordedRegisterWrites()
        let keyOff = keyed.allSatisfy { addr in
            writes.last { $0.address == addr }.map { $0.data & 0x20 == 0 } == true
        }
        let tail = origRender(backend, seconds: 0.75)
        return (keyOff, origRMS(tail.l[12_000..<36_000]))
    }
    // No native sample separated KON and KOFF, so no envelope started.
    // A longer key press would start the attack and leave a release tail.
    for split in [false, true] {
        let got = try shortestNote(splitAcrossSends: split)
        #expect(got.keyOffWritten, "sub-frame note (split=\(split)) must be keyed off, not hang")
        #expect(got.tailRMS == 0, "sub-frame note must not leave a sounding voice")
    }
}
