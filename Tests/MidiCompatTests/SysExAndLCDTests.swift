// SPDX-License-Identifier: GPL-3.0-or-later
// E08: SysEx decode + LCD/dot-matrix acceptance (ENGINE_SPEC §5.2, §5.3).

import MidiCompat
import Testing

private let decoder = SysExDecoder()
private let mapper = EffectMacroMapper()

private func dt1(_ device: UInt8, _ model: UInt8, _ addr: [UInt8], _ data: [UInt8]) -> ArraySlice<
    UInt8
> {
    var msg: [UInt8] = [0xF0, 0x41, device, model, 0x12] + addr + data
    var sum = 0
    for b in addr + data { sum += Int(b) }
    msg.append(UInt8((128 - sum & 0x7F) & 0x7F))
    msg.append(0xF7)
    return msg[...]
}

private func xg(_ addr: [UInt8], _ data: [UInt8], device: UInt8 = 0) -> ArraySlice<UInt8> {
    ([0xF0, 0x43, 0x10 | device, 0x4C] + addr + data + [0xF7])[...]
}

private func universal(_ deviceControl: [UInt8]) -> ArraySlice<UInt8> {
    ([0xF0, 0x7F, 0x7F] + deviceControl + [0xF7])[...]
}

private func effectParams() -> EffectParameters {
    EffectParameters(
        reverbType: .hall, reverbLevel: 0.5, reverbTime: 0.5,
        chorusLevel: 0.5, chorusRateHz: 1, chorusDepthMs: 2,
        delayLevel: 0.5, delayTimeMs: 300, delayFeedback: 0.3
    )
}

// MARK: - Resets + checksum

@Test func universalResetsDecode() {
    #expect(decoder.decode([0xF0, 0x7E, 0x7F, 0x09, 0x01, 0xF7][...]).events == [.reset(.gm1)])
    #expect(decoder.decode([0xF0, 0x7E, 0x7F, 0x09, 0x03, 0xF7][...]).events == [.reset(.gm2)])
    #expect(decoder.decode(xg([0, 0, 0x7F], [0])).events == [.reset(.xg)])
    #expect(decoder.decode(xg([0, 0, 0x7F], [1])).events.isEmpty)
    #expect(decoder.decode(xg([0x00, 0x00, 0x7E], [0x00])).events == [.reset(.xg)])
}

@Test func rolandResetsDecodeWithChecksum() {
    let gs = decoder.decode(dt1(0x10, 0x42, [0x40, 0x00, 0x7F], [0x00]))
    #expect(gs.events == [.reset(.gs)])
    #expect(gs.rolandChecksumFixed == false)
    let sc88 = decoder.decode(dt1(0x10, 0x42, [0x00, 0x00, 0x7F], [0x01]))
    #expect(sc88.events == [.reset(.sc88Mode)])
    // Any Device ID accepted, never filtered.
    for device: UInt8 in [0x00, 0x10, 0x7F] {
        let r = decoder.decode(dt1(device, 0x42, [0x40, 0x00, 0x7F], [0x00]))
        #expect(r.events == [.reset(.gs)])
    }
}

@Test func gsExitDecodesAsGM1EvenWithBadChecksum() {
    let message = dt1(0x10, 0x42, [0x40, 0x00, 0x7F], [0x7F])
    let valid = decoder.decode(message)
    #expect(valid.events == [.reset(.gsExit)])
    #expect(!valid.rolandChecksumFixed)
    var invalid = Array(message)
    invalid[9] ^= 1
    let repaired = decoder.decode(invalid[...])
    #expect(repaired.events == [.reset(.gsExit)])
    #expect(repaired.rolandChecksumFixed)
}

@Test func corruptChecksumStillParsesAndFlags() {
    var msg = Array(dt1(0x10, 0x42, [0x40, 0x00, 0x7F], [0x00]))
    msg[msg.count - 2] ^= 0x01  // Corrupt the checksum byte.
    let result = decoder.decode(msg[...])
    #expect(result.events == [.reset(.gs)])
    #expect(result.rolandChecksumFixed == true)
    // Known vector: GS reset payload sums to checksum 0x41.
    #expect(SysExDecoder.rolandChecksum(of: [0x40, 0x00, 0x7F, 0x00][...]) == 0x41)
}

// MARK: - Multi-drum assignment

@Test func gsRhythmPartMapping() {
    // GS Part 0 -> Ch 10 (index 9).
    var r = decoder.decode(dt1(0x10, 0x42, [0x40, 0x10, 0x15], [0x01]))
    #expect(r.events == [.gsRhythmPart(channel: 9, isDrum: true, map: 1)])
    // Part 1 -> Ch 1 (index 0), Drum Map 2.
    r = decoder.decode(dt1(0x10, 0x42, [0x40, 0x11, 0x15], [0x02]))
    #expect(r.events == [.gsRhythmPart(channel: 0, isDrum: true, map: 2)])
    // Part A -> Ch 11 (index 10), back to melodic.
    r = decoder.decode(dt1(0x10, 0x42, [0x40, 0x1A, 0x15], [0x00]))
    #expect(r.events == [.gsRhythmPart(channel: 10, isDrum: false, map: 0)])
    // Part F -> Ch 16 (index 15).
    r = decoder.decode(dt1(0x10, 0x42, [0x40, 0x1F, 0x15], [0x01]))
    #expect(r.events == [.gsRhythmPart(channel: 15, isDrum: true, map: 1)])
    // Out-of-range value ignored.
    r = decoder.decode(dt1(0x10, 0x42, [0x40, 0x10, 0x15], [0x03]))
    #expect(r.events.isEmpty)
}

@Test func xgAssignableControllerAddressesAndBounds() {
    let ac1 = DecodedSysEx.xgAssignableController(channel: 15, second: false, controller: 0)
    let ac2 = DecodedSysEx.xgAssignableController(channel: 15, second: true, controller: 95)
    #expect(decoder.decode(xg([8, 15, 0x59], [0])).events == [ac1])
    #expect(decoder.decode(xg([8, 15, 0x60], [95])).events == [ac2])
    #expect(decoder.decode(xg([8, 15, 0x58], [7, 0, 1, 2, 3, 4, 5, 6, 95])).events == [ac1, ac2])
    #expect(decoder.decode(xg([8, 15, 0x59], [96])).events.isEmpty)
    #expect(decoder.decode(xg([8, 16, 0x60], [17])).events.isEmpty)
}

@Test func xgAssignableControllerResetsPreserveMappingOnlyOnCC121() {
    var state = ChannelState()
    state.ac1Controller = 7
    state.ac2Controller = 20
    state.ac1Value = 96
    state.controllers[7] = 96
    state.ac2Value = 127
    state.channelPressure = 70
    state.resetControllersRP015()
    #expect(state.ac1Value == 0 && state.ac2Value == 0 && state.channelPressure == 0)
    #expect(state.ac1Controller == 7 && state.ac2Controller == 20)
    #expect(state.controllers[7] == 96)
    state.systemReset(pbRangeSemitones: 2, isDrum: false)
    #expect(state.ac1Controller == 16 && state.ac2Controller == 17)
}

@Test func xgPartMode() {
    var r = decoder.decode(xg([0x08, 0x05, 0x07], [0x01]))
    #expect(r.events == [.xgPartMode(channel: 5, mode: .drum)])
    r = decoder.decode(xg([0x08, 0x05, 0x07], [0x04]))
    #expect(r.events == [.xgPartMode(channel: 5, mode: .drums3)])
    r = decoder.decode(xg([0x08, 0x00, 0x07], [0x00]))
    #expect(r.events == [.xgPartMode(channel: 0, mode: .normal)])
    // Part numbers >= 16 and values >= 6 are not channels.
    #expect(decoder.decode(xg([0x08, 0x10, 0x07], [0x01])).events.isEmpty)
    #expect(decoder.decode(xg([0x08, 0x05, 0x07], [0x06])).events.isEmpty)
}

// MARK: - Master volume / tuning

@Test func masterVolumeSources() {
    // Universal 14-bit: 8192/16383 ~= 0.5.
    var r = decoder.decode(universal([0x04, 0x01, 0x00, 0x40]))
    if case .masterVolume(let level) = r.events.first {
        #expect(abs(level - 8192 / 16383) < 0.0001)
    } else {
        Issue.record("expected masterVolume")
    }
    r = decoder.decode(dt1(0x10, 0x42, [0x40, 0x00, 0x04], [127]))
    #expect(r.events == [.masterVolume(level: 1.0)])
    r = decoder.decode(xg([0x00, 0x00, 0x04], [64]))
    if case .masterVolume(let level) = r.events.first {
        #expect(abs(level - 64 / 127) < 0.0001)
    } else {
        Issue.record("expected masterVolume")
    }
}

@Test func masterTuningFormulas() {
    // Fine center 8192 -> 0 cents; extremes -> +/-100.
    var r = decoder.decode(universal([0x04, 0x03, 0x00, 0x40]))
    #expect(r.events == [.masterFineTuning(cents: 0)])
    r = decoder.decode(universal([0x04, 0x03, 0x7F, 0x7F]))
    if case .masterFineTuning(let cents) = r.events.first { #expect(abs(cents - 99.9878) < 0.01) }
    r = decoder.decode(universal([0x04, 0x03, 0x00, 0x00]))
    #expect(r.events == [.masterFineTuning(cents: -100)])
    // Coarse: mm - 64 semitones.
    r = decoder.decode(universal([0x04, 0x04, 0x00, 0x40]))
    #expect(r.events == [.masterCoarseTuning(semitones: 0)])
    r = decoder.decode(universal([0x04, 0x04, 0x00, 0x46]))
    #expect(r.events == [.masterCoarseTuning(semitones: 6)])
}

// MARK: - MTS + scale tuning

@Test func mtsDeviceIDRewritten() {
    let msg: [UInt8] = [0xF0, 0x7E, 0x10, 0x08, 0x02, 0x00, 0x40, 0x40, 0x40, 0xF7]
    let r = decoder.decode(msg[...])
    if case .mtsPassthrough(let data) = r.events.first {
        #expect(data[2] == 0x7F)
        #expect(data.count == msg.count)
        #expect(Array(data[3...]) == Array(msg[3...]))
    } else {
        Issue.record("expected mtsPassthrough")
    }
}

@Test func scaleTuningDecodes() {
    let bytes: [UInt8] = [64, 65, 0, 127, 64, 64, 64, 64, 64, 64, 64, 64]
    var r = decoder.decode(dt1(0x10, 0x42, [0x40, 0x12, 0x40], bytes))
    if case .scaleTuning(let channel, let tuning) = r.events.first {
        #expect(channel == 1)  // GS part 2 -> Ch 2 (index 1).
        #expect(tuning[0] == 0 && tuning[1] == 1 && tuning[2] == -64 && tuning[3] == 63)
    } else {
        Issue.record("expected scaleTuning")
    }
    r = decoder.decode(xg([0x08, 0x03, 0x41], bytes))
    if case .scaleTuning(let channel, let tuning) = r.events.first {
        #expect(channel == 3)
        #expect(tuning[1] == 1 && tuning[2] == -64)
    } else {
        Issue.record("expected scaleTuning")
    }
    // Truncated / out-of-range part blocks are dropped.
    #expect(decoder.decode(xg([0x08, 0x03, 0x41], Array(bytes.prefix(11)))).events.isEmpty)
    #expect(decoder.decode(xg([0x08, 0x10, 0x41], bytes)).events.isEmpty)
}

// MARK: - Effect macro decode

@Test func gsEffectBlockWalk() {
    // 30 macro, 31 character, 32 skipped, 33 level, 34 time.
    let r = decoder.decode(dt1(0x10, 0x42, [0x40, 0x01, 0x30], [3, 3, 0, 64, 100]))
    #expect(
        r.events == [
            .effect(.gsReverbMacro(3)), .effect(.gsReverbCharacter(3)),
            .effect(.gsReverbLevel(64)), .effect(.gsReverbTime(100)),
        ])
    let c = decoder.decode(dt1(0x10, 0x42, [0x40, 0x01, 0x38], [2, 0, 96]))
    #expect(c.events == [.effect(.gsChorusMacro(2)), .effect(.gsChorusLevel(96))])
}

@Test func xgEffectPairsAndReturns() {
    var r = decoder.decode(xg([0x02, 0x01, 0x00], [0x01, 0x01]))
    #expect(r.events == [.effect(.xgReverbType(msb: 1, lsb: 1))])
    r = decoder.decode(xg([0x02, 0x01, 0x00], [0x01]))
    #expect(r.events == [.effect(.xgReverbType(msb: 1, lsb: nil))])
    // A separate LSB write resolves against the active per-port MSB.
    #expect(decoder.decode(xg([2, 1, 1], [2])).events == [.effect(.xgWrite(address: 1, value: 2))])
    r = decoder.decode(xg([0x02, 0x01, 0x0C], [80]))
    #expect(r.events == [.effect(.xgReverbReturn(80))])
    r = decoder.decode(xg([0x02, 0x01, 0x40], [0x05, 0x00]))
    #expect(r.events == [.effect(.xgVariationType(msb: 5, lsb: 0))])
    // Variation connection (strict 0/1).
    r = decoder.decode(xg([0x02, 0x01, 0x5A], [0x01]))
    #expect(r.events == [.xgVariationConnection(system: true)])
    r = decoder.decode(xg([0x02, 0x01, 0x5A], [0x00]))
    #expect(r.events == [.xgVariationConnection(system: false)])
    #expect(decoder.decode(xg([0x02, 0x01, 0x5A], [0x02])).events.isEmpty)
}

// MARK: - Effect macro mapping

@Test func gsMacroMapping() {
    let base = effectParams()
    var (next, diag) = mapper.apply(.gsReverbMacro(3), onto: base)
    #expect(next.reverbType == .hall && next.reverbTime == 0.7 && diag == nil)
    // Character changes type only, keeps time.
    (next, _) = mapper.apply(.gsReverbCharacter(5), onto: base)
    #expect(next.reverbType == .plate && next.reverbTime == 0.5)
    // Invalid macro: silent no-op.
    (next, diag) = mapper.apply(.gsReverbMacro(9), onto: base)
    #expect(next == base && diag == nil)
    // Chorus delay macros move the return to the delay line.
    (next, _) = mapper.apply(.gsChorusMacro(7), onto: base)
    #expect(next.delayTimeMs == 150 && next.delayFeedback == 0.45)
    #expect(next.delayLevel == 0.5 && next.chorusLevel == 0)
    // Return formula: unity at 64, clamps above.
    (next, _) = mapper.apply(.gsReverbLevel(64), onto: base)
    #expect(next.reverbLevel == 1.0)
    (next, _) = mapper.apply(.gsReverbLevel(127), onto: base)
    #expect(next.reverbLevel == 1.0)
    (next, _) = mapper.apply(.gsChorusLevel(32), onto: base)
    #expect(next.chorusLevel == 0.5)
}

@Test func xgTypeMappingAndDegrade() {
    let base = effectParams()
    var (next, diag) = mapper.apply(.xgReverbType(msb: 1, lsb: nil), onto: base)
    #expect(next.reverbType == .hall && diag == nil)
    // Spec NO EFFECT range: silent off.
    (next, diag) = mapper.apply(.xgReverbType(msb: 5, lsb: nil), onto: base)
    #expect(next.reverbType == .off && diag == nil)
    (next, _) = mapper.apply(.xgChorusType(msb: 65, lsb: 0), onto: base)
    #expect(next.chorusRateHz == 0.9 && next.chorusDepthMs == 1.8)
    // Phaser 1 has a dedicated XG processor.
    (next, diag) = mapper.apply(.xgChorusType(msb: 72, lsb: 0), onto: base)
    #expect(next.xg.chorus.type == 0x4800 && diag == nil)
    // Variation System Delay family.
    (next, diag) = mapper.apply(.xgVariationType(msb: 5, lsb: 0), onto: base)
    #expect(next.delayTimeMs == 300 && diag == nil)
    (next, diag) = mapper.apply(.xgVariationType(msb: 17, lsb: 0), onto: base)
    #expect(next.delayLevel == 0 && diag == nil)
    (next, diag) = mapper.apply(.xgVariationType(msb: 69, lsb: 0), onto: base)
    #expect(next.delayLevel == 0 && diag == .xgVariationNotImplemented)
    // Variation off / thru: silent bypass.
    (next, diag) = mapper.apply(.xgVariationType(msb: 0, lsb: 0), onto: base)
    #expect(next.delayLevel == 0 && diag == nil)
    (next, diag) = mapper.apply(.xgVariationType(msb: 13, lsb: 0), onto: base)
    #expect(next.delayLevel == 0 && diag == nil)
    // System distortion has its own processor.
    (next, diag) = mapper.apply(.xgVariationType(msb: 73, lsb: 0), onto: base)
    #expect(next.delayLevel == 0 && diag == nil)
    // Returns.
    (next, _) = mapper.apply(.xgVariationReturn(64), onto: base)
    #expect(next.delayLevel == 1.0)
}

// MARK: - GS/XG master & part tuning

@Test func gsMasterTuneAndKeyShiftDecode() {
    // Master Tune nibbles 0x0400 = 0; 0x0428 = +4.0 cents; 0x0018 = -100.0; below clamps.
    #expect(
        decoder.decode(dt1(0x10, 0x42, [0x40, 0x00, 0x00], [0, 4, 0, 0])).events
            == [.masterFineTuning(cents: 0)])
    #expect(
        decoder.decode(dt1(0x10, 0x42, [0x40, 0x00, 0x00], [0, 4, 2, 8])).events
            == [.masterFineTuning(cents: 4)])
    #expect(
        decoder.decode(dt1(0x10, 0x42, [0x40, 0x00, 0x00], [0, 0, 1, 8])).events
            == [.masterFineTuning(cents: -100)])
    #expect(
        decoder.decode(dt1(0x10, 0x42, [0x40, 0x00, 0x00], [0, 0, 0, 0])).events
            == [.masterFineTuning(cents: -100)])  // clamped at the GS floor
    // Master Key Shift (0x40 = 0, clamped ±24).
    #expect(
        decoder.decode(dt1(0x10, 0x42, [0x40, 0x00, 0x05], [0x42])).events
            == [.masterCoarseTuning(semitones: 2)])
    #expect(
        decoder.decode(dt1(0x10, 0x42, [0x40, 0x00, 0x05], [0x00])).events
            == [.masterCoarseTuning(semitones: -24)])
    // Part Key Shift: part 1 = Ch 1 (channel 0); part 0 = Ch 10 (channel 9).
    #expect(
        decoder.decode(dt1(0x10, 0x42, [0x40, 0x11, 0x16], [0x4C])).events
            == [.partCoarseTuning(channel: 0, semitones: 12)])
    #expect(
        decoder.decode(dt1(0x10, 0x42, [0x40, 0x10, 0x16], [0x3C])).events
            == [.partCoarseTuning(channel: 9, semitones: -4)])
    // Part Pitch Offset Fine (40 1p 17, Hz): ignored.
    #expect(decoder.decode(dt1(0x10, 0x42, [0x40, 0x11, 0x17], [0x08])).events.isEmpty)
}

@Test func xgMasterTuneTransposeAndPartNoteShiftDecode() {
    #expect(
        decoder.decode(xg([0x00, 0x00, 0x00], [0, 4, 3, 2])).events
            == [.masterFineTuning(cents: 5.0)])  // 0x0432 = 1074 → +5.0 cents
    #expect(
        decoder.decode(xg([0x00, 0x00, 0x06], [0x46])).events
            == [.masterCoarseTuning(semitones: 6)])
    #expect(
        decoder.decode(xg([0x08, 0x03, 0x08], [0x3A])).events
            == [.partCoarseTuning(channel: 3, semitones: -6)])
    // Detune (08 pp 09–0A, Hz) ignored.
    #expect(decoder.decode(xg([0x08, 0x03, 0x09], [0x08, 0x00])).events.isEmpty)
}

@Test func xgPanNeverTransposesParts() {
    for part: UInt8 in [10, 11, 5, 3, 7, 6] {
        #expect(decoder.decode(xg([0x08, part, 0x0E], [0])).events.isEmpty)
    }
    for (part, value): (UInt8, UInt8) in [(4, 0x20), (14, 0x60)] {
        #expect(decoder.decode(xg([0x08, part, 0x0E], [value])).events
            == [.xgPartPan(channel: part, value: value)])
    }
}

// MARK: - GM2 Global Parameter Control

@Test func gm2GlobalParameterDecodesReverbAndChorus() {
    // Reverb type 4 (Large Hall) and time, one message each + a paired message.
    #expect(
        decoder.decode(universal([0x04, 0x05, 0x01, 0x01, 0x01, 0x01, 0x01, 0x00, 0x04])).events
            == [.effect(.gm2ReverbType(4))])
    #expect(
        decoder.decode(universal([0x04, 0x05, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x50])).events
            == [.effect(.gm2ReverbTime(0x50))])
    #expect(
        decoder.decode(
            universal([
                0x04, 0x05, 0x01, 0x01, 0x01, 0x01, 0x02, 0x00, 0x03, 0x01, 0x20, 0x02, 0x10,
            ])
        ).events == [
            .effect(.gm2ChorusType(3)), .effect(.gm2ChorusModRate(0x20)),
            .effect(.gm2ChorusModDepth(0x10)),
        ])
    // Feedback (03) / send-to-reverb (04) / unknown slot / wide widths: ignored.
    #expect(
        decoder.decode(universal([0x04, 0x05, 0x01, 0x01, 0x01, 0x01, 0x02, 0x03, 0x10])).events
            .isEmpty)
    #expect(
        decoder.decode(universal([0x04, 0x05, 0x01, 0x01, 0x01, 0x01, 0x03, 0x00, 0x01])).events
            .isEmpty)
    #expect(
        decoder.decode(universal([0x04, 0x05, 0x01, 0x02, 0x01, 0x01, 0x01, 0x00, 0x04])).events
            .isEmpty)
    // Non-realtime (7E) never carries it.
    #expect(
        decoder.decode(
            [0xF0, 0x7E, 0x7F, 0x04, 0x05, 1, 1, 1, 1, 1, 0, 4, 0xF7][...]
        ).events.isEmpty)
}

@Test func gm2EffectEventsMapOntoEffectParameters() {
    let base = effectParams()
    var (next, _) = mapper.apply(.gm2ReverbType(1), onto: base)
    #expect(next.reverbType == .room && next.reverbTime == 0.45)
    (next, _) = mapper.apply(.gm2ReverbType(8), onto: base)
    #expect(next.reverbType == .plate)
    (next, _) = mapper.apply(.gm2ReverbType(7), onto: base)  // undefined
    #expect(next == base)
    (next, _) = mapper.apply(.gm2ReverbTime(127), onto: base)
    #expect(next.reverbTime == 1.0)
    (next, _) = mapper.apply(.gm2ChorusType(5), onto: base)  // Flanger
    #expect(next.chorusRateHz == 0.5 && next.chorusDepthMs == 1.0)
    (next, _) = mapper.apply(.gm2ChorusModRate(10), onto: base)
    #expect(abs(next.chorusRateHz - 1.22) < 1e-4)
    (next, _) = mapper.apply(.gm2ChorusModDepth(31), onto: base)
    #expect(abs(next.chorusDepthMs - 10) < 1e-4)
}

// MARK: - LCD text

@Test func lcdTextDecodes() {
    var hello = Array("HELLO".utf8) + [UInt8](repeating: 0, count: 15)
    var r = decoder.decode(dt1(0x10, 0x16, [0x20, 0x00, 0x00], hello))
    #expect(r.events == [.hardwareDisplay(.lcdText(source: .mt32, text: "HELLO"))])
    // Non-printables become '?'.
    hello[0] = 0x01
    r = decoder.decode(dt1(0x10, 0x16, [0x20, 0x00, 0x00], hello))
    if case .hardwareDisplay(.lcdText(_, let text)) = r.events.first {
        #expect(text.first == "?")
    } else {
        Issue.record("expected lcdText")
    }
    let long = [UInt8](repeating: 0x41, count: 40)  // Clamped to 32.
    r = decoder.decode(dt1(0x10, 0x45, [0x10, 0x00, 0x00], long))
    if case .hardwareDisplay(.lcdText(let source, let text)) = r.events.first {
        #expect(source == .sc && text.count == 32)
    } else {
        Issue.record("expected lcdText")
    }
    r = decoder.decode(xg([0x06, 0x00, 0x00], Array("MU-SONG".utf8)))
    #expect(r.events == [.hardwareDisplay(.lcdText(source: .mu, text: "MU-SONG"))])
}

// MARK: - Dot matrix

@Test func muBitmapPoints() {
    func decode(_ bytes: [UInt8]) -> DotMatrix16 {
        let r = decoder.decode(xg([0x07, 0x00, 0x00], bytes))
        guard case .hardwareDisplay(.dotMatrix(_, let page, let matrix)) = r.events.first else {
            Issue.record("expected dotMatrix")
            return DotMatrix16()
        }
        #expect(page == 0)
        return matrix
    }
    var bytes = [UInt8](repeating: 0, count: 48)
    bytes[0] = 0x40  // Row 0, bit 6 -> (0, 0).
    bytes[16] = 0x40  // Row 0 second byte -> (7, 0).
    bytes[32] = 0x40 | 0x20  // (14, 0) and (15, 0).
    var m = decode(bytes)
    #expect(m.isSet(x: 0, y: 0) && m.isSet(x: 7, y: 0))
    #expect(m.isSet(x: 14, y: 0) && m.isSet(x: 15, y: 0))
    #expect(!m.isSet(x: 1, y: 0) && !m.isSet(x: 6, y: 0))
    // Bit 0 of byte 0 is the last pixel of the first group (6, 0).
    bytes = [UInt8](repeating: 0, count: 48)
    bytes[0] = 0x01
    #expect(decode(bytes).isSet(x: 6, y: 0))
    // Low 5 bits of the third byte are unused.
    bytes = [UInt8](repeating: 0, count: 48)
    bytes[32] = 0x1F
    m = decode(bytes)
    #expect(!m.isSet(x: 14, y: 0) && !m.isSet(x: 15, y: 0))
    // Last row maps to the last bytes of each group.
    bytes = [UInt8](repeating: 0, count: 48)
    bytes[15] = 0x40
    bytes[47] = 0x40
    m = decode(bytes)
    #expect(m.isSet(x: 0, y: 15) && m.isSet(x: 14, y: 15))
    // Short frames and vh expansions are dropped.
    #expect(
        decoder.decode(xg([0x07, 0x00, 0x00], [UInt8](repeating: 0, count: 47))).events.isEmpty)
    #expect(
        decoder.decode(xg([0x07, 0x01, 0x00], [UInt8](repeating: 0, count: 48))).events.isEmpty)
}

@Test func scBitmapPoints() {
    func decode(_ bytes: [UInt8], addr: [UInt8] = [0x10, 0x01, 0x00]) -> (UInt8, DotMatrix16) {
        let r = decoder.decode(dt1(0x10, 0x45, addr, bytes))
        guard case .hardwareDisplay(.dotMatrix(_, let page, let matrix)) = r.events.first else {
            Issue.record("expected dotMatrix")
            return (0, DotMatrix16())
        }
        return (page, matrix)
    }
    let empty = [UInt8](repeating: 0, count: 64)
    var (page, m) = decode(empty)
    #expect(page == 1)
    #expect(!m.isSet(x: 0, y: 0) && !m.isSet(x: 15, y: 15))
    // Byte 0 bit 4 -> (0, 0); bit 0 -> (4, 0).
    var bytes = empty
    bytes[0] = 0x10
    #expect(decode(bytes).1.isSet(x: 0, y: 0))
    bytes[0] = 0x01
    m = decode(bytes).1
    #expect(m.isSet(x: 4, y: 0) && !m.isSet(x: 0, y: 0) && !m.isSet(x: 5, y: 0))
    // Byte 8 bit 4 -> (5, 0); byte 24 bit 4 -> (15, 0).
    bytes = empty
    bytes[8] = 0x10
    #expect(decode(bytes).1.isSet(x: 5, y: 0))
    bytes = empty
    bytes[24] = 0x10
    m = decode(bytes).1
    #expect(m.isSet(x: 15, y: 0) && !m.isSet(x: 14, y: 0))
    // Lower half: byte 32 bit 4 -> (0, 8); byte 63 bit 4 -> (15, 15).
    bytes = empty
    bytes[32] = 0x10
    #expect(decode(bytes).1.isSet(x: 0, y: 8))
    bytes = empty
    bytes[63] = 0x10
    #expect(decode(bytes).1.isSet(x: 15, y: 15))
    // Pages 2-15 decode with their page number; short frames drop.
    (page, _) = decode(empty, addr: [0x10, 0x02, 0x00])
    #expect(page == 2)
    let short = decoder.decode(
        dt1(0x10, 0x45, [0x10, 0x01, 0x00], [UInt8](repeating: 0, count: 63)))
    #expect(short.events.isEmpty)
}

// MARK: - MT-32 channels + unrecognized

@Test func mt32ChannelAssignment() {
    // Parts 1-8 + rhythm; values are 0-based channels, 16 = OFF.
    let assign: [UInt8] = [1, 2, 3, 4, 5, 6, 7, 8, 9]
    let r = decoder.decode(dt1(0x10, 0x16, [0x10, 0x00, 0x0D], assign))
    if case .mt32ChannelAssignment(let channels) = r.events.first {
        #expect(channels == MT32ChannelAssignment([1, 2, 3, 4, 5, 6, 7, 8, 9]))
    } else {
        Issue.record("expected mt32ChannelAssignment")
    }
    // A full system-area write covering 0D..15 extracts the same bytes.
    var sys = [UInt8](repeating: 0x40, count: 0x17)
    for k in 0..<9 { sys[0x0D + k] = assign[k] }
    let full = decoder.decode(dt1(0x10, 0x16, [0x10, 0x00, 0x00], sys))
    #expect(full.events == r.events)
    // Truncated coverage is dropped.
    let cut = decoder.decode(dt1(0x10, 0x16, [0x10, 0x00, 0x0D], Array(assign.prefix(8))))
    #expect(cut.events.isEmpty)
}

@Test func unrecognizedMessagesIgnored() {
    #expect(decoder.decode([0xF0, 0x00, 0x01, 0x02, 0xF7][...]).events.isEmpty)
    #expect(decoder.decode([0xF0, 0xF7][...]).events.isEmpty)
    #expect(decoder.decode([0xF0, 0x7E, 0x7F, 0x09, 0x01][...]).events.isEmpty)  // Missing F7.
    // Roland RQ1 (requests are never parsed).
    let rq1: [UInt8] = [
        0xF0, 0x41, 0x10, 0x42, 0x11, 0x40, 0x00, 0x00, 0x00, 0x00, 0x01, 0x00, 0xF7,
    ]
    let r = decoder.decode(rq1[...])
    #expect(r.events.isEmpty && r.rolandChecksumFixed == false)
    // XG bulk dumps and unknown models.
    #expect(decoder.decode([0xF0, 0x43, 0x30, 0x4C, 0x00, 0x00, 0x00, 0xF7][...]).events.isEmpty)
    #expect(decoder.decode(dt1(0x10, 0x46, [0x10, 0x00, 0x00], [0x00])).events.isEmpty)
    // GS/XG messages decode to structured events, never raw (except MTS).
    let gs = decoder.decode(dt1(0x10, 0x42, [0x40, 0x01, 0x30], [0x03]))
    #expect(gs.events.count == 1)
    if case .mtsPassthrough = gs.events.first { Issue.record("GS must not pass raw") }
}

@Test func xgInsertionBatchAndExclusiveBanks() {
    var state = InsertionState()
    func write(_ address: UInt8, _ data: [UInt8]) {
        for event in decoder.decode(xg([3, 1, address], data)).events {
            guard case .insertion(let slot, let sub, let value) = event else {
                Issue.record("Unexpected insertion event")
                continue
            }
            #expect(slot == 1)
            state.apply(address: sub, value: value, variation: false)
        }
    }
    write(0, [0x4D, 0, 18, 76, 46, 52, 0, 0, 0, 0, 0, 0, 15, 0, 1, 2, 3, 4])
    write(0x30, [1, 2])
    #expect(state.parameters[0] == 18)
    #expect(state.part == 15)
    #expect(state.depths[4] == 4)
    write(0, [5, 0])
    write(0x30, [2, 3])
    write(2, [77])
    #expect(state.parameters[0] == 259)
    write(0x42, [127, 127])
    #expect(state.parameters[9] == 16383)
    write(0x25, [86])
    #expect(state.parameters[15] == 86)
    write(12, [16])
    #expect(state.part == 127)
    write(12, [0])
    #expect(state.part == 0)
    write(12, [127])
    #expect(state.part == 127)
    #expect(decoder.decode(xg([3, 2, 0], [77, 0])).events.isEmpty)
}

@Test func xgVariationInsertionBytes() {
    var state = InsertionState(variation: true)
    for (address, data): (UInt8, [UInt8]) in [
        (0x42, [1, 5]), (0x54, [2, 6]), (0x5B, [3, 1, 2, 3, 4, 5]), (0x75, [72]),
    ] {
        for event in decoder.decode(xg([2, 1, address], data)).events {
            guard case .insertion(2, let sub, let value) = event else {
                Issue.record("Unexpected variation event")
                continue
            }
            state.apply(address: sub, value: value, variation: true)
        }
    }
    #expect(state.parameters[0] == 133)
    #expect(state.parameters[9] == 262)
    #expect(state.part == 3)
    #expect(state.depths[4] == 5)
    #expect(state.parameters[15] == 72)
}
