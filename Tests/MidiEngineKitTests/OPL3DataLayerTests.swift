// SPDX-License-Identifier: GPL-3.0-or-later
// WP2a data-layer tests: WOPL parser, register plan, voice allocator.

import Foundation
import Testing

@testable import MidiBackends

private func fatmanData() throws -> Data {
    // Old AIL fatman bank, kept as an explicit test fixture after the
    // bundled default became dmxopl.wopl (GM). Tests here pin the AIL
    // file's exact layout, so they must not read the default bank.
    let url = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .appendingPathComponent("Fixtures/fatman.wopl")
    return try Data(contentsOf: url)
}

private struct SplitMix64 {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
    mutating func below(_ bound: Int) -> Int { Int(next() % UInt64(max(1, bound))) }
}
@Test func woplFatmanParsesExactly() throws {
    let data = try fatmanData()
    #expect(data.count == 16_983)
    let set = try WOPLBankParser.parse(data)
    #expect(set.version == 3)
    #expect(set.melodicBanks.count == 1)
    #expect(set.percussionBanks.count == 1)
    #expect(set.melodicBanks[0].instruments.count == 128)
    #expect(set.percussionBanks[0].instruments.count == 128)
    #expect(set.deepTremolo)
    #expect(set.deepVibrato)
    #expect(!set.mt32Defaults)
    #expect(set.volumeModelId == 6)
    #expect(set.melodicBank(msb: 0, lsb: 0)?.instruments.count == 128)
    #expect(set.melodicBank(msb: 99, lsb: 88)?.name == set.melodicBanks[0].name)
    // Layout pin: headers for both kinds come before all instruments;
    // program 0's operator bytes must land at their file offsets.
    let inst0 = set.melodicBanks[0].instruments[0]
    #expect(
        inst0.ops[0] == WOPLOpRegs(avekf: 0x01, kslTl: 0x06, atdec: 0xF2, susrel: 0xF7, wave: 0))
    #expect(
        inst0.ops[1] == WOPLOpRegs(avekf: 0x01, kslTl: 0x8F, atdec: 0xF2, susrel: 0xF4, wave: 0))
    #expect(inst0.fbConn1 == 0x08)
}

/// Minimal v2 file builder (62-byte instruments, named banks).
private func makeV2File(melodic: Int, percussion: Int, flags: UInt8 = 0) -> Data {
    var out = Data("WOPL3-BANK".utf8)
    out.append(0)
    out.append(contentsOf: [2, 0])  // version 2 LE
    out.append(UInt8((melodic >> 8) & 0xFF))
    out.append(UInt8(melodic & 0xFF))
    out.append(UInt8((percussion >> 8) & 0xFF))
    out.append(UInt8(percussion & 0xFF))
    out.append(flags)
    out.append(1)  // volume model
    for i in 0..<(melodic + percussion) {
        var name = [UInt8](repeating: 0, count: 32)
        let label = Array("bank\(i)".utf8)
        name.replaceSubrange(0..<label.count, with: label)
        out.append(contentsOf: name)
        out.append(UInt8(i))  // lsb
        out.append(0)  // msb
    }
    for _ in 0..<((melodic + percussion) * 128) {
        out.append(contentsOf: [UInt8](repeating: 0, count: 62))
    }
    return out
}

@Test func woplV2SyntheticParses() throws {
    let set = try WOPLBankParser.parse(makeV2File(melodic: 2, percussion: 1, flags: 0x05))
    #expect(set.version == 2)
    #expect(set.melodicBanks.count == 2)
    #expect(set.percussionBanks.count == 1)
    #expect(set.deepTremolo)  // 0x05 bit0
    #expect(!set.deepVibrato)  // 0x05 bit1 clear
    #expect(set.mt32Defaults)  // 0x05 bit2
    #expect(set.melodicBanks[1].lsb == 1)
    #expect(set.melodicBanks[0].instruments.count == 128)
    #expect(set.melodicBanks[0].instruments[0].ops.count == 4)
}

@Test func woplRejectsMalformedInputs() throws {
    let fatman = try fatmanData()
    func expectError(_ data: Data, _ error: WOPLError) {
        #expect(throws: error) { _ = try WOPLBankParser.parse(data) }
    }
    // Bad magic.
    var badMagic = fatman
    badMagic[0] = 0x58
    expectError(badMagic, .badMagic)
    // Truncations: header, bank name area, instruments.
    expectError(Data(fatman.prefix(10)), .truncated)
    expectError(Data(fatman.prefix(25)), .truncated)
    expectError(Data(fatman.prefix(1000)), .truncated)
    // Newer version (u16 LE at 11..13).
    var v4 = fatman
    v4[11] = 4
    expectError(v4, .newerVersion)
    // Length mismatches: one byte too many / too few.
    var tooLong = fatman
    tooLong.append(0)
    expectError(tooLong, .malformed)
    expectError(Data(fatman.dropLast()), .truncated)
    // Bank count inflated (melodic BE count at 13..15 -> 256+).
    var inflated = fatman
    inflated[13] = 0xFF
    inflated[14] = 0xFF
    expectError(inflated, .tooLarge)
    // Zero banks.
    var zero = fatman
    zero[13] = 0
    zero[14] = 0
    zero[15] = 0
    zero[16] = 0
    expectError(zero, .empty)
    // Oversized file (> 64 MiB) rejected before any parsing.
    expectError(Data(repeating: 0, count: WOPLBankParser.maxFileBytes + 1), .tooLarge)
}

@Test func woplMutationSweepNeverTraps() throws {
    let base = [UInt8](try fatmanData())
    var rng = SplitMix64(state: 0xC0FFEE)
    for _ in 0..<2000 {
        var data = base
        switch rng.below(4) {
        case 0:  // bit flips
            for _ in 0..<(1 + rng.below(10)) {
                data[rng.below(data.count)] ^= UInt8(1 << rng.below(8))
            }
        case 1:  // truncate at a random point
            data = Array(data.prefix(rng.below(data.count + 1)))
        case 2:  // bank count fields to extreme values
            data[13] = UInt8(rng.below(256))
            data[14] = UInt8(rng.below(256))
            data[15] = UInt8(rng.below(256))
            data[16] = UInt8(rng.below(256))
        default:  // version field random
            let v = rng.below(6)
            data[11] = UInt8(v & 0xFF)
            data[12] = UInt8((v >> 8) & 0xFF)
        }
        // Must return a value or a WOPLError — never trap/hang.
        do {
            _ = try WOPLBankParser.parse(Data(data))
        } catch is WOPLError {
            // expected path
        }
    }
}

private func makeWOPLInstrument(
    flags: UInt8 = 0, detune: Int8 = 0, fixedNote: UInt8 = 0
) -> WOPLInstrument {
    var instrument = makePlanInstrument()
    instrument.flags = flags
    instrument.detune = detune
    instrument.fixedNote = fixedNote
    return instrument
}

@Test func woplKindFollowsLowTwoFlagBits() {
    // Upstream (adlmidi_cvt.hpp): 0x03 = pseudo, 0x01 = real 4op,
    // 0x02 alone = 2op. Higher bits (blank/fixed/rhythm) are inert.
    let table: [(UInt8, WOPLVoiceKind)] = [
        (0x00, .twoOperator), (0x01, .fourOperator),
        (0x02, .twoOperator), (0x03, .pseudoFourOperator),
        (0xFC, .twoOperator), (0xFD, .fourOperator),
        (0xFE, .twoOperator), (0xFF, .pseudoFourOperator),
        (0x04, .twoOperator), (0x43, .pseudoFourOperator),
    ]
    for (flags, expected) in table {
        #expect(makeWOPLInstrument(flags: flags).kind == expected)
    }
    for value in 0...255 {
        let flags = UInt8(value)
        let expected: WOPLVoiceKind =
            switch flags & 0x03 {
            case 0x01: .fourOperator
            case 0x03: .pseudoFourOperator
            default: .twoOperator
            }
        #expect(makeWOPLInstrument(flags: flags).kind == expected)
    }
}

@Test func woplSecondVoiceDetuneUpstreamBoundaries() {
    // (((detune + 128) >> 1) - 64) / 32 semitones. The >> 1 drops
    // the low bit, so pairs (-128,-127), (0,1), (126,127) collide.
    let table: [(Int8, Double)] = [
        (-128, -2.0), (-127, -2.0), (-126, -1.96875),
        (-1, -0.03125), (0, 0.0), (1, 0.0), (2, 0.03125),
        (126, 1.96875), (127, 1.96875),
    ]
    for (detune, expected) in table {
        #expect(makeWOPLInstrument(detune: detune).secondVoiceDetune == expected)
    }
    var previous = -2.0
    for value in -128...127 {
        let detune = makeWOPLInstrument(detune: Int8(value)).secondVoiceDetune
        #expect(detune >= previous && detune <= 1.96875)
        #expect(detune == previous || detune == previous + 1.0 / 32.0)
        previous = detune
    }
    #expect(previous == 1.96875)
}

@Test func woplResolvedFixedNoteWrapsAbove127() {
    // Upstream (adlmidi_midiplay.cpp): >= 128 subtracts 128 once.
    // Boundary: 128 -> 0 (callers must gate on raw fixedNote != 0).
    let table: [(UInt8, UInt8)] = [
        (0, 0), (1, 1), (69, 69), (127, 127),
        (128, 0), (129, 1), (200, 72), (255, 127),
    ]
    for (fixedNote, expected) in table {
        #expect(makeWOPLInstrument(fixedNote: fixedNote).resolvedFixedNote == expected)
    }
    for value in 0...255 {
        let fixedNote = UInt8(value)
        let expected = fixedNote > 127 ? fixedNote - 128 : fixedNote
        #expect(makeWOPLInstrument(fixedNote: fixedNote).resolvedFixedNote == expected)
    }
}

// MARK: - OPL3RegisterPlan

@Test func operatorAndChannelOffsetsMatchYmfmFormulas() {
    let expectedOps: [Int] = [
        0, 1, 2, 3, 4, 5, 8, 9, 10, 11, 12, 13, 16, 17, 18, 19, 20, 21,
        256, 257, 258, 259, 260, 261, 264, 265, 266, 267, 268, 269,
        272, 273, 274, 275, 276, 277,
    ]
    #expect(expectedOps.count == 36)
    for opnum in 0..<36 {
        #expect(OPL3RegisterPlan.operatorOffset(opnum) == expectedOps[opnum])
    }
    // Channel 0's four-operator chain: ymfm opnums 0/3/6/9 at register
    // offsets 0/3/8/11 (character bank).
    #expect(
        [0, 3, 6, 9].map { OPL3RegisterPlan.register(opnum: $0, kind: .character) } == [
            0x20, 0x23, 0x28, 0x2B,
        ])
    #expect(OPL3RegisterPlan.channelOffset(0) == 0)
    #expect(OPL3RegisterPlan.channelOffset(8) == 8)
    #expect(OPL3RegisterPlan.channelOffset(9) == 0x100)
    #expect(OPL3RegisterPlan.channelOffset(17) == 0x108)
    #expect(OPL3RegisterPlan.fourOperatorBit(masterChannel: 0) == 0)
    #expect(OPL3RegisterPlan.fourOperatorBit(masterChannel: 2) == 2)
    #expect(OPL3RegisterPlan.fourOperatorBit(masterChannel: 9) == 3)
    #expect(OPL3RegisterPlan.fourOperatorBit(masterChannel: 11) == 5)
}

@Test func pitchConversionIsMonotonicAndClamped() {
    var previous = -1
    for note in stride(from: -12.0, through: 140.0, by: 0.5) {
        let p = OPL3RegisterPlan.pitch(midiNote: note)
        let encoded = (p.block << 10) | p.fnum
        #expect(encoded >= previous)
        #expect((0...7).contains(p.block))
        #expect((0...1023).contains(p.fnum))
        previous = encoded
    }
    #expect(OPL3RegisterPlan.pitch(midiNote: 0) == (block: 0, fnum: 172))
    #expect(OPL3RegisterPlan.pitch(midiNote: 24) == (block: 0, fnum: 690))
    #expect(OPL3RegisterPlan.pitch(midiNote: 60) == (block: 3, fnum: 690))
    #expect(OPL3RegisterPlan.pitch(midiNote: 69) == (block: 4, fnum: 580))
    #expect(OPL3RegisterPlan.pitch(midiNote: 108) == (block: 7, fnum: 690))
    #expect(OPL3RegisterPlan.pitch(midiNote: -10) == OPL3RegisterPlan.pitch(midiNote: 0))
    #expect(OPL3RegisterPlan.pitch(midiNote: 200) == OPL3RegisterPlan.pitch(midiNote: 127))
    #expect(OPL3RegisterPlan.pitch(midiNote: 127).block == 7)
    #expect(OPL3RegisterPlan.pitch(midiNote: 127).fnum == 1023)
    #expect(OPL3RegisterPlan.pitch(midiNote: .nan) == (block: 0, fnum: 0))
    #expect(OPL3RegisterPlan.pitch(midiNote: .infinity) == (block: 0, fnum: 0))
}

private func makePlanInstrument(
    fb1: UInt8 = 0x2C, fb2: UInt8 = 0x12
) -> WOPLInstrument {
    let ops: [WOPLOpRegs] = [
        WOPLOpRegs(avekf: 0x10, kslTl: 0xC1, atdec: 0xA0, susrel: 0x50, wave: 0),
        WOPLOpRegs(avekf: 0x11, kslTl: 0xC2, atdec: 0xA1, susrel: 0x51, wave: 1),
        WOPLOpRegs(avekf: 0x12, kslTl: 0xC3, atdec: 0xA2, susrel: 0x52, wave: 2),
        WOPLOpRegs(avekf: 0x13, kslTl: 0xC4, atdec: 0xA3, susrel: 0x53, wave: 3),
    ]
    return WOPLInstrument(
        name: "t", noteOffset1: 0, noteOffset2: 0, velocityOffset: 0, detune: 0,
        fixedNote: 0, flags: 0, fbConn1: fb1, fbConn2: fb2,
        ops: ops,
        delayOnMs: 0, delayOffMs: 0)
}

private func pairsMatch(
    _ lhs: [(address: Int, data: UInt8)], _ rhs: [(Int, UInt8)]
) -> Bool {
    lhs.count == rhs.count && zip(lhs, rhs).allSatisfy { $0.address == $1.0 && $0.data == $1.1 }
}

@Test func instrumentWritesTwoOperatorLayout() {
    let inst = makePlanInstrument()
    let writes = OPL3RegisterPlan.instrumentWrites(
        instrument: inst, channel: 0, fourOperator: false,
        outputLeft: true, outputRight: false, tlOffsets: [4, 0, 0, 0])
    // Modulator (WOPL op1 -> ymfm op0) first, then carrier (WOPL op0 -> ymfm op3).
    #expect(writes.count == 11)
    #expect(writes[0] == (address: 0x20, data: 0x11))  // op1 avekf at ymfm op0
    #expect(writes[1] == (address: 0x40, data: 0xC0 | 2))  // op1 TL 2 + offset 0 (tlOffsets[1]=0)
    #expect(writes[5] == (address: 0x23, data: 0x10))  // op0 avekf at ymfm op3
    #expect(writes[6] == (address: 0x43, data: 0xC0 | 5))  // op0 TL 1 + tlOffsets[0]=4
    #expect(writes[10] == (address: 0xC0, data: 0x1C))  // (0x2C & 0x0F) | CHA
    // Determinism.
    let again = OPL3RegisterPlan.instrumentWrites(
        instrument: inst, channel: 0, fourOperator: false,
        outputLeft: true, outputRight: false, tlOffsets: [4, 0, 0, 0])
    #expect(again.map { "\($0.address):\($0.data)" } == writes.map { "\($0.address):\($0.data)" })
}

@Test func instrumentWritesFourOperatorIncludesPairing() {
    let inst = makePlanInstrument()
    let writes = OPL3RegisterPlan.instrumentWrites(
        instrument: inst, channel: 0, fourOperator: true,
        outputLeft: true, outputRight: true)
    // 4 ops*5 + C0 + partner C0; the 0x104 byte is driver-owned state now.
    #expect(writes.count == 22)
    #expect(writes[writes.count - 2] == (address: 0xC0, data: 0x3C))
    #expect(writes[writes.count - 1] == (address: 0xC3, data: 0x32))
    #expect(!writes.contains { $0.address == 0x104 })
}

@Test func instrumentWritesChannelOperatorMappingBeyondChannel2() {
    let inst = makePlanInstrument()
    func chars(_ writes: [(address: Int, data: UInt8)]) -> [Int] {
        writes.map(\.address).filter { (0x20...0x35).contains($0) || (0x120...0x135).contains($0) }
    }
    // ymfm operator_map: channel 3 -> opnums [6,9] (offsets 8,11);
    // channel 6 -> [12,15] (offsets 16,19); channel 9 -> [18,21] (0x100-base).
    let ch3 = OPL3RegisterPlan.instrumentWrites(
        instrument: inst, channel: 3, fourOperator: false,
        outputLeft: true, outputRight: true)
    #expect(chars(ch3) == [0x28, 0x2B])
    let ch6 = OPL3RegisterPlan.instrumentWrites(
        instrument: inst, channel: 6, fourOperator: false,
        outputLeft: true, outputRight: true)
    #expect(chars(ch6) == [0x30, 0x33])
    let ch9 = OPL3RegisterPlan.instrumentWrites(
        instrument: inst, channel: 9, fourOperator: false,
        outputLeft: true, outputRight: true)
    #expect(chars(ch9) == [0x120, 0x123])
    // Bank-1 four-operator master 9 chains [18,21,24,27].
    let ch9Four = OPL3RegisterPlan.instrumentWrites(
        instrument: inst, channel: 9, fourOperator: true,
        outputLeft: true, outputRight: true)
    #expect(chars(ch9Four) == [0x120, 0x123, 0x128, 0x12B])
}

@Test func fourOperatorBytePreservesOtherBits() {
    #expect(
        OPL3RegisterPlan.fourOperatorByte(current: 0x00, masterChannel: 0, enabled: true) == 0x01)
    #expect(
        OPL3RegisterPlan.fourOperatorByte(current: 0xFF, masterChannel: 9, enabled: false) == 0xF7)
    #expect(
        OPL3RegisterPlan.fourOperatorByte(current: 0x3C, masterChannel: 2, enabled: true) == 0x3C)
    #expect(
        OPL3RegisterPlan.fourOperatorByte(current: 0x3C, masterChannel: 11, enabled: false) == 0x1C)
}

@Test func keyAndRhythmWriteBits() {
    #expect(
        pairsMatch(
            OPL3RegisterPlan.keyOnWrites(channel: 0, block: 4, fnum: 0x1AB),
            [(0xA0, 0xAB), (0xB0, 0x31)]))
    #expect(
        pairsMatch(
            OPL3RegisterPlan.keyOffWrites(channel: 0, block: 4, fnum: 0x1AB),
            [(0xA0, 0xAB), (0xB0, 0x11)]))
    #expect(
        pairsMatch(
            OPL3RegisterPlan.keyOnWrites(channel: 9, block: 0, fnum: 0),
            [(0x1A0, 0x00), (0x1B0, 0x20)]))
    #expect(
        pairsMatch(
            OPL3RegisterPlan.rhythmWrites(
                rhythmEnabled: true, deepTremolo: true, deepVibrato: false,
                triggers: [.bassDrum, .hiHat]),
            [(0xBD, 0xB1)]))
    #expect(
        pairsMatch(
            OPL3RegisterPlan.rhythmWrites(
                rhythmEnabled: false, deepTremolo: false, deepVibrato: true, triggers: [.snare]),
            [(0xBD, 0x40)]))
    #expect(OPL3RhythmKind(woplFlags: 0x08) == .bassDrum)
    #expect(OPL3RhythmKind(woplFlags: 0x28) == .hiHat)
    #expect(OPL3RhythmKind(woplFlags: 0x00) == nil)
}

// MARK: - OPL3VoiceAllocator

@Test func allocatorSlotCounts() {
    #expect(OPL3VoiceAllocator(chipCount: 4).melodicSlotCount == 72)
    #expect(OPL3VoiceAllocator(chipCount: 4, rhythmReserved: true).melodicSlotCount == 69)
    #expect(OPL3VoiceAllocator(chipCount: 1, rhythmReserved: true).melodicSlotCount == 15)
    #expect(OPL3VoiceAllocator(chipCount: 1).melodicSlotCount == 18)
}

@Test func allocatorFourOperatorPairOccupancyAndRelease() {
    var a = OPL3VoiceAllocator(chipCount: 1)
    let first = a.noteOn(channel: 0, key: 60, kind: .fourOperator)!
    #expect(first.outcome == [])
    #expect(first.partner?.channel == first.slot.channel + 3)
    #expect(a.isOccupied(first.slot))
    #expect(a.isOccupied(first.partner!))
    let freed = a.noteOff(channel: 0, key: 60)
    #expect(freed.contains(first.slot))
    #expect(freed.contains(first.partner!))
}

@Test func allocatorPairHalfOccupiedReleasesPartner() {
    var a = OPL3VoiceAllocator(chipCount: 1)
    let single = a.noteOn(channel: 0, key: 60, kind: .twoOperator)!
    // Occupy the master channel of pair (0,3): first free channel is 0.
    #expect(single.slot.channel == 0)
    _ = a.noteOff(channel: 0, key: 60)  // master now releasing
    // Fill every other pair with sounding 4-op notes: pair (0,3) is the
    // only category-eligible pair left (releasing, one half occupied).
    for i in 0..<5 {
        _ = a.noteOn(channel: 0, key: UInt8(61 + i), kind: .fourOperator)
    }
    let four = a.noteOn(channel: 0, key: 66, kind: .fourOperator)!
    #expect(four.outcome == [.pairPartnerReleased])
    #expect(four.evicted == [single.slot])
    #expect(four.slot.channel == 0)
    #expect(four.partner?.channel == 3)
}

@Test func allocatorDegradesWhenNoPairAvailable() {
    var a = OPL3VoiceAllocator(chipCount: 1)
    // Occupy all six pairs with sounding 4-op notes (12 channels).
    for i in 0..<6 {
        let r = a.noteOn(channel: 0, key: UInt8(60 + i), kind: .fourOperator)
        #expect(r != nil && r!.outcome == [])
    }
    // Fill the remaining six melodic channels with 2-op notes.
    for i in 0..<6 {
        _ = a.noteOn(channel: 0, key: UInt8(70 + i), kind: .twoOperator)
    }
    let degraded = a.noteOn(channel: 0, key: 80, kind: .fourOperator)
    #expect(degraded?.outcome == [.degradedToTwoOperator, .stolen])
    #expect(degraded?.partner == nil)
    #expect((degraded?.evicted.count ?? 0) == 2)  // both halves of the broken pair
}

@Test func allocatorReusesKoffProtectedPairInsteadOfDegrading() {
    var a = OPL3VoiceAllocator(chipCount: 1)
    var released: [(key: UInt8, slots: [OPL3VoiceAllocator.Slot])] = []
    for i in 0..<6 {
        let key = UInt8(60 + i)
        let allocated = a.noteOn(channel: 0, key: key, kind: .fourOperator)!
        #expect(allocated.partner != nil)
        var slots = [allocated.slot]
        if let partner = allocated.partner { slots.append(partner) }
        released.append((key, slots))
    }
    for item in released {
        _ = a.noteOff(channel: 0, key: item.key)
        for slot in item.slots {
            a.setKoff(slot: slot, samples: 80_000)
        }
    }
    let next = a.noteOn(channel: 1, key: 90, kind: .fourOperator)
    #expect(next?.partner != nil)
    #expect(!(next?.outcome.contains(.degradedToTwoOperator) ?? true))
}

@Test func allocatorPrefersFreePairOverKoffProtected() {
    var a = OPL3VoiceAllocator(chipCount: 2)
    let locked = a.noteOn(channel: 0, key: 60, kind: .fourOperator)!
    _ = a.noteOff(channel: 0, key: 60)
    a.setKoff(slot: locked.slot, samples: 80_000)
    if let partner = locked.partner { a.setKoff(slot: partner, samples: 80_000) }
    let next = a.noteOn(channel: 1, key: 61, kind: .fourOperator)!
    #expect(next.partner != nil)
    #expect(!next.outcome.contains(.degradedToTwoOperator))
    #expect(next.slot != locked.slot)
}

@Test func allocatorRetriggerSameKey() {
    var a = OPL3VoiceAllocator(chipCount: 2)
    let first = a.noteOn(channel: 3, key: 64, kind: .twoOperator)!
    let again = a.noteOn(channel: 3, key: 64, kind: .twoOperator)!
    #expect(again.outcome == [.retrigger])
    #expect(again.slot == first.slot)
}

@Test func allocatorStealOrderFinishedBeforeReleasing() {
    var a = OPL3VoiceAllocator(chipCount: 1)
    // Fill all 18 channels with sounding notes.
    var slots: [OPL3VoiceAllocator.Slot] = []
    for key in 0..<18 {
        let r = a.noteOn(channel: 0, key: UInt8(key), kind: .twoOperator)!
        slots.append(r.slot)
    }
    // Release slot0 (still releasing) and slot1 (then finish its release).
    // WP-timbre v2 order (upstream OffDelay scoring): finished releases
    // are picked before still-releasing ones.
    _ = a.noteOff(channel: 0, key: 0)
    _ = a.noteOff(channel: 0, key: 1)
    a.markReleaseFinished(slot: slots[1])
    let stolen = a.noteOn(channel: 0, key: 100, kind: .twoOperator)!
    #expect(stolen.outcome == [])
    #expect(stolen.slot == slots[1])  // finished beats still-releasing
}

@Test func allocatorQuietestThenOldestSteal() {
    var a = OPL3VoiceAllocator(chipCount: 1)
    var slots: [OPL3VoiceAllocator.Slot] = []
    for key in 0..<18 {
        slots.append(a.noteOn(channel: 0, key: UInt8(key), kind: .twoOperator)!.slot)
    }
    a.setLevelHint(slot: slots[5], 0.1)
    let quiet = a.noteOn(channel: 0, key: 100, kind: .twoOperator)!
    #expect(quiet.outcome == [.stolen])
    #expect(quiet.slot == slots[5])
    // Oldest sounding (slot 0, still sounding) is next when hints are equal.
    let oldest = a.noteOn(channel: 0, key: 101, kind: .twoOperator)!
    #expect(oldest.slot == slots[0])
}

@Test func allocatorChipAffinityAndSpill() {
    var a = OPL3VoiceAllocator(chipCount: 3)
    let first = a.noteOn(channel: 5, key: 60, kind: .twoOperator)!
    #expect(first.slot.chip == 0)
    _ = a.noteOff(channel: 5, key: 60)
    // Release finished; retrigger affinity still prefers chip 0's free slot.
    let again = a.noteOn(channel: 5, key: 62, kind: .twoOperator)!
    #expect(again.slot.chip == 0)
}

@Test func allocatorAllNotesOffAndAllSoundOff() {
    var a = OPL3VoiceAllocator(chipCount: 2)
    _ = a.noteOn(channel: 1, key: 60, kind: .twoOperator)
    _ = a.noteOn(channel: 2, key: 61, kind: .twoOperator)
    _ = a.noteOn(channel: 1, key: 62, kind: .fourOperator)
    let freed = a.allNotesOff(channel: 1)
    #expect(freed.count == 3)  // two singles on ch1 + 4-op pair on ch1
    #expect(a.noteOff(channel: 2, key: 61).count == 1)
    _ = a.noteOn(channel: 0, key: 50, kind: .twoOperator)
    a.allSoundOff()
    let fresh = a.noteOn(channel: 0, key: 50, kind: .twoOperator)!
    #expect(fresh.outcome == [])
}

@Test func allocatorRhythmReservedExcludesChannelsAndAllocatesRhythm() {
    var a = OPL3VoiceAllocator(chipCount: 1, rhythmReserved: true)
    var melodicChannels = Set<Int>()
    for key in 0..<15 {
        let r = a.noteOn(channel: 0, key: UInt8(40 + key), kind: .twoOperator)!
        melodicChannels.insert(r.slot.channel)
    }
    #expect(
        !melodicChannels.contains(6) && !melodicChannels.contains(7) && !melodicChannels.contains(8)
    )
    let snare = a.noteOn(channel: 9, key: 38, kind: .rhythm(.snare))!
    #expect(snare.slot.chip == 0 && snare.slot.channel == 7)
    #expect(a.noteOff(channel: 9, key: 38) == [snare.slot])
    // Unreserved: rhythm kind allocates a melodic slot.
    var b = OPL3VoiceAllocator(chipCount: 1, rhythmReserved: false)
    let melodic = b.noteOn(channel: 9, key: 38, kind: .rhythm(.snare))!
    #expect(melodic.slot.chip == 0)
}

@Test func allocatorChipCountChangePreservesState() {
    var a = OPL3VoiceAllocator(chipCount: 1)
    let first = a.noteOn(channel: 0, key: 60, kind: .twoOperator)!
    a.setChipCount(3)
    #expect(a.isOccupied(first.slot))
    let spill = a.noteOn(channel: 0, key: 61, kind: .twoOperator)!
    #expect(a.isOccupied(spill.slot))
    a.setChipCount(1)
    #expect(a.isOccupied(first.slot))
    #expect(a.melodicSlotCount == 18)
}

@Test func allocatorReusableOnlyHitsDirectly() {
    var a = OPL3VoiceAllocator(chipCount: 1)
    var slots: [OPL3VoiceAllocator.Slot] = []
    for key in 0..<18 {
        slots.append(a.noteOn(channel: 0, key: UInt8(key), kind: .twoOperator)!.slot)
    }
    _ = a.noteOff(channel: 0, key: 0)
    a.markReleaseFinished(slot: slots[0])
    let hit = a.noteOn(channel: 0, key: 100, kind: .twoOperator)!
    #expect(hit.slot == slots[0])
    #expect(hit.outcome == [])
    #expect(hit.evicted == [slots[0]])
}

@Test func allocatorChipAffinityPrefersLastChip() {
    var a = OPL3VoiceAllocator(chipCount: 2)
    // Fill chip 0, then a ch5 note spills to chip 1 (its affinity).
    for key in 0..<18 {
        _ = a.noteOn(channel: 0, key: UInt8(key), kind: .twoOperator)
    }
    let spill = a.noteOn(channel: 5, key: 60, kind: .twoOperator)!
    #expect(spill.slot.chip == 1)
    // Fill chip 1's remaining channels.
    for key in 0..<17 {
        _ = a.noteOn(channel: 0, key: UInt8(20 + key), kind: .twoOperator)
    }
    // Both chips now have exactly one reusable slot; ch5 affinity wins.
    _ = a.noteOff(channel: 5, key: 60)
    a.markReleaseFinished(slot: spill.slot)
    let chip0Slot = a.noteOn(channel: 0, key: 100, kind: .twoOperator)!.slot
    _ = a.noteOff(channel: 0, key: 100)
    a.markReleaseFinished(slot: chip0Slot)
    let hit = a.noteOn(channel: 5, key: 61, kind: .twoOperator)!
    #expect(hit.slot == spill.slot)
}

@Test func allocatorFourOperatorRetriggerAndTwoOperatorConversion() {
    var a = OPL3VoiceAllocator(chipCount: 1)
    let four = a.noteOn(channel: 0, key: 60, kind: .fourOperator)!
    let again = a.noteOn(channel: 0, key: 60, kind: .fourOperator)!
    #expect(again.outcome == [.retrigger])
    #expect(again.slot == four.slot)
    #expect(again.partner == four.partner)
    #expect(again.evicted.isEmpty)
    // A 2-op retrigger of the master converts the pair to a single voice.
    let converted = a.noteOn(channel: 0, key: 60, kind: .twoOperator)!
    #expect(converted.outcome == [.retrigger])
    #expect(converted.slot == four.slot)
    #expect(converted.partner == nil)
    #expect(converted.evicted == [four.partner!])
    #expect(!a.isOccupied(four.partner!))
}

@Test func allocatorPairSearchCategoryOrder() {
    var a = OPL3VoiceAllocator(chipCount: 1)
    // Pair (0,3) both halves releasing.
    let p0 = a.noteOn(channel: 0, key: 60, kind: .fourOperator)!
    _ = a.noteOff(channel: 0, key: 60)
    // Pair (1,4): master occupied by a finished-release single.
    let single = a.noteOn(channel: 0, key: 61, kind: .twoOperator)!
    _ = a.noteOff(channel: 0, key: 61)
    a.markReleaseFinished(slot: single.slot)
    // Free pairs still win over both releasing and reusable pairs.
    let free = a.noteOn(channel: 0, key: 62, kind: .fourOperator)!
    #expect(free.slot.channel == 2)
    #expect(free.outcome == [])
    _ = a.noteOn(channel: 0, key: 63, kind: .fourOperator)  // takes (9,12)
    _ = a.noteOn(channel: 0, key: 64, kind: .fourOperator)  // takes (10,13)
    _ = a.noteOn(channel: 0, key: 65, kind: .fourOperator)  // takes (11,14)
    // No free pairs left: releasing (0,3) beats reusable-containing (1,4).
    let rel = a.noteOn(channel: 0, key: 66, kind: .fourOperator)!
    #expect(rel.slot == p0.slot)
    #expect(rel.outcome == [])
    #expect(rel.evicted.count == 2)
}

@Test func allocatorPairMixedFinishedAndReleasingHalfIsUsable() {
    var a = OPL3VoiceAllocator(chipCount: 1)
    let first = a.noteOn(channel: 0, key: 60, kind: .fourOperator)!
    _ = a.noteOff(channel: 0, key: 60)
    a.markReleaseFinished(slot: first.slot)
    for i in 0..<5 {
        _ = a.noteOn(channel: 0, key: UInt8(61 + i), kind: .fourOperator)
    }
    let mixed = a.noteOn(channel: 0, key: 66, kind: .fourOperator)!
    #expect(mixed.outcome == [])
    #expect(!mixed.outcome.contains(.degradedToTwoOperator))
    #expect(mixed.slot == first.slot)
    #expect(mixed.partner == first.partner)
    #expect(mixed.evicted.count == 2)
}

@Test func allocatorPairHalfFinishedOtherEmptyReleasesPartner() {
    var a = OPL3VoiceAllocator(chipCount: 1)
    let single = a.noteOn(channel: 0, key: 60, kind: .twoOperator)!
    _ = a.noteOff(channel: 0, key: 60)
    a.markReleaseFinished(slot: single.slot)
    for i in 0..<5 {
        _ = a.noteOn(channel: 0, key: UInt8(61 + i), kind: .fourOperator)
    }
    let four = a.noteOn(channel: 0, key: 66, kind: .fourOperator)!
    #expect(four.outcome == [.pairPartnerReleased])
    #expect(four.evicted == [single.slot])
    #expect(four.slot == single.slot)
    #expect(four.partner?.channel == 3)
}

@Test func koffCountdownExpiresIntoReusableFinishedSlot() {
    var a = OPL3VoiceAllocator(chipCount: 1)
    let first = a.noteOn(channel: 0, key: 60, kind: .twoOperator, instrumentKey: 7)!
    a.setInstrumentKey(slot: first.slot, 7)
    var slot61: OPL3VoiceAllocator.Slot?
    for key in 61...77 {
        let alloc = a.noteOn(channel: 0, key: UInt8(key), kind: .twoOperator)!
        if key == 61 { slot61 = alloc.slot }
    }
    _ = a.noteOff(channel: 0, key: 60)
    a.setKoff(slot: first.slot, samples: 1000)  // protected: still releasing
    _ = a.noteOff(channel: 0, key: 61)
    a.setKoff(slot: slot61!, samples: 0)  // finished immediately
    // Finished slot wins over the still-protected same-instrument one.
    let next = a.noteOn(channel: 0, key: 80, kind: .twoOperator, instrumentKey: 7)!
    #expect(next.slot == slot61!)
    // After advance past the countdown, the protected slot is finished
    // and (same instrument) is reused without stealing.
    a.advance(byNativeSamples: 1000)
    let next2 = a.noteOn(channel: 0, key: 81, kind: .twoOperator, instrumentKey: 7)!
    #expect(next2.slot == first.slot)
    #expect(!next2.outcome.contains(.stolen))
}

@Test func setKoffAndFinishedIgnoredForSoundingStolenReuse() {
    var a = OPL3VoiceAllocator(chipCount: 1)
    var slots: [OPL3VoiceAllocator.Slot] = []
    for key in 40...57 {
        slots.append(a.noteOn(channel: 0, key: UInt8(key), kind: .twoOperator)!.slot)
    }
    // Steal the oldest voice (key 40, slots[0]) for key 72.
    let stolen = a.noteOn(channel: 0, key: 72, kind: .twoOperator)!
    #expect(stolen.slot == slots[0])
    #expect(stolen.outcome == [.stolen])
    // Backend evicted handling arms koff on the stolen slot after the
    // allocator already handed it to the new sounding voice; neither
    // that countdown nor a finished report may pollute key 72.
    a.setKoff(slot: stolen.slot, samples: 0)
    a.setKoff(slot: stolen.slot, samples: 100_000)
    a.markReleaseFinished(slot: stolen.slot)
    a.advance(byNativeSamples: 200_000)
    // Release every other voice (none finished); the next allocation
    // must take the oldest still-releasing slot, not key 72's slot.
    for key in 41...57 {
        _ = a.noteOff(channel: 0, key: UInt8(key))
    }
    let next = a.noteOn(channel: 0, key: 73, kind: .twoOperator)!
    #expect(next.slot == slots[1])
    #expect(!next.outcome.contains(.stolen))
    #expect(a.isOccupied(stolen.slot))
    #expect(a.noteOff(channel: 0, key: 72) == [stolen.slot])
}

@Test func twoToFourSameKeyReusesOwnPairMaster() {
    var a = OPL3VoiceAllocator(chipCount: 1)
    let single = a.noteOn(channel: 0, key: 60, kind: .twoOperator)!
    // First free channel is 0, the master of pair (0,3).
    let four = a.noteOn(channel: 0, key: 60, kind: .fourOperator)!
    #expect(four.slot == single.slot)
    #expect(four.partner?.channel == 3)
    #expect(four.outcome == [.retrigger])
    // The replaced same-key voice is recycled for a backend key-off,
    // not counted as a steal, and does not keep sounding alongside.
    #expect(four.evicted == [single.slot])
    #expect(a.isOccupied(four.partner!))
    let freed = a.noteOff(channel: 0, key: 60)
    #expect(Set(freed) == [four.slot, four.partner!])
}

@Test func twoToFourSameKeyReusesPairWithReleasingPartnerHalf() {
    var a = OPL3VoiceAllocator(chipCount: 1)
    let single = a.noteOn(channel: 0, key: 60, kind: .twoOperator)!
    _ = a.noteOn(channel: 0, key: 61, kind: .twoOperator)
    _ = a.noteOn(channel: 0, key: 62, kind: .twoOperator)
    let partnerHalf = a.noteOn(channel: 0, key: 63, kind: .twoOperator)!
    #expect(partnerHalf.slot.channel == 3)
    _ = a.noteOff(channel: 0, key: 63)  // partner half now releasing
    let four = a.noteOn(channel: 0, key: 60, kind: .fourOperator)!
    #expect(four.slot == single.slot)
    #expect(four.partner == partnerHalf.slot)
    #expect(four.outcome == [.retrigger, .pairPartnerReleased])
    #expect(four.evicted == [single.slot, partnerHalf.slot])
}

@Test func twoToFourSameKeyMovesToFreePairRecyclingPrior() {
    var a = OPL3VoiceAllocator(chipCount: 1)
    let single = a.noteOn(channel: 0, key: 60, kind: .twoOperator)!
    _ = a.noteOn(channel: 0, key: 61, kind: .twoOperator)
    _ = a.noteOn(channel: 0, key: 62, kind: .twoOperator)
    let blocker = a.noteOn(channel: 0, key: 63, kind: .twoOperator)!
    #expect(blocker.slot.channel == 3)  // prior's own pair is blocked
    let four = a.noteOn(channel: 0, key: 60, kind: .fourOperator)!
    #expect(four.slot.channel == 9)
    #expect(four.partner?.channel == 12)
    #expect(!four.outcome.contains(.stolen))
    #expect(!four.outcome.contains(.degradedToTwoOperator))
    // Prior recycled (backend key-off), innocent voices untouched.
    #expect(four.evicted == [single.slot])
    #expect(a.isOccupied(blocker.slot))
    #expect(a.noteOff(channel: 0, key: 63) == [blocker.slot])
    let freed = a.noteOff(channel: 0, key: 60)
    #expect(Set(freed) == [four.slot, four.partner!])
}

@Test func twoToFourSameKeyDegradesInPlaceWhenNoPairAvailable() {
    var a = OPL3VoiceAllocator(chipCount: 1)
    var firstPair: OPL3VoiceAllocator.Slot?
    for key in 61...66 {
        let r = a.noteOn(channel: 0, key: UInt8(key), kind: .fourOperator)!
        if firstPair == nil { firstPair = r.slot }
    }
    let single = a.noteOn(channel: 0, key: 60, kind: .twoOperator)!
    var innocent: OPL3VoiceAllocator.Slot?
    for key in 70...74 {
        let r = a.noteOn(channel: 0, key: UInt8(key), kind: .twoOperator)!
        if innocent == nil { innocent = r.slot }
    }
    let degraded = a.noteOn(channel: 0, key: 60, kind: .fourOperator)!
    #expect(degraded.slot == single.slot)
    #expect(degraded.partner == nil)
    #expect(degraded.outcome == [.retrigger, .degradedToTwoOperator])
    #expect(degraded.evicted == [single.slot])
    // No innocent voice was stolen for the conversion.
    #expect(a.isOccupied(firstPair!))
    #expect(a.noteOff(channel: 0, key: 70) == [innocent!])
    #expect(a.noteOff(channel: 0, key: 60) == [single.slot])
}

@Test func singleReusesFullyFinishedPairRelease() {
    var a = OPL3VoiceAllocator(chipCount: 1)
    let four = a.noteOn(channel: 0, key: 60, kind: .fourOperator)!
    for key in 61...76 {
        _ = a.noteOn(channel: 0, key: UInt8(key), kind: .twoOperator)
    }
    _ = a.noteOff(channel: 0, key: 60)
    a.markReleaseFinished(slot: four.slot)
    a.markReleaseFinished(slot: four.partner!)
    let single = a.noteOn(channel: 0, key: 80, kind: .twoOperator)!
    #expect(single.slot == four.slot)
    #expect(single.partner == nil)
    #expect(single.outcome == [])
    #expect(single.evicted == [four.slot, four.partner!])
    #expect(!a.isOccupied(four.partner!))
}

@Test func singleDoesNotBreakMixedPairRelease() {
    var a = OPL3VoiceAllocator(chipCount: 1)
    let four = a.noteOn(channel: 0, key: 60, kind: .fourOperator)!
    var fillSlots: [OPL3VoiceAllocator.Slot] = []
    for key in 61...76 {
        fillSlots.append(a.noteOn(channel: 0, key: UInt8(key), kind: .twoOperator)!.slot)
    }
    _ = a.noteOff(channel: 0, key: 60)
    a.markReleaseFinished(slot: four.slot)  // partner half still releasing
    let single = a.noteOn(channel: 0, key: 80, kind: .twoOperator)!
    #expect(single.slot == fillSlots[0])
    #expect(single.outcome == [.stolen])
    #expect(single.slot != four.slot && single.slot != four.partner!)
    #expect(a.isOccupied(four.partner!))
}
