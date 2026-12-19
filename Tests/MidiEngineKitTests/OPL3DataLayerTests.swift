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
