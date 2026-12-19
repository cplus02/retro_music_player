// SPDX-License-Identifier: GPL-3.0-or-later
// WP2a data-layer tests: WOPL parser, register plan, voice allocator.

import Foundation
import Testing

@testable import MidiBackends

private func fatmanData() throws -> Data {
    let url = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .appendingPathComponent("Sources/MidiBackends/OPL3/fatman.wopl")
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
        let encoded = (p.block << 9) | p.fnum
        #expect(encoded >= previous)
        #expect((0...7).contains(p.block))
        #expect((0...511).contains(p.fnum))
        previous = encoded
    }
    #expect(OPL3RegisterPlan.pitch(midiNote: 69) == (block: 3, fnum: 290))
    #expect(OPL3RegisterPlan.pitch(midiNote: -10) == OPL3RegisterPlan.pitch(midiNote: 0))
    #expect(OPL3RegisterPlan.pitch(midiNote: 200) == OPL3RegisterPlan.pitch(midiNote: 127))
    #expect(OPL3RegisterPlan.pitch(midiNote: 127).block == 7)
    #expect(OPL3RegisterPlan.pitch(midiNote: 127).fnum == 511)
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
    #expect(writes.count == 23)  // 4 ops*5 + C0 + partner C0 + 0x104
    #expect(writes[writes.count - 3] == (address: 0xC0, data: 0x3C))
    #expect(writes[writes.count - 2] == (address: 0xC3, data: 0x32))
    #expect(writes[writes.count - 1] == (address: 0x104, data: 0x01))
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
