// SPDX-License-Identifier: GPL-3.0-or-later

import Testing

@testable import MidiCompat

@Test func extraXGSFXIgnoresValidLSBOnly() {
    let programs: [UInt8] = [2, 4, 5, 38, 51, 52, 53, 56, 57, 71, 72, 91, 92, 93, 101, 116]
    for pc in UInt8(0)...127 {
        let target = GeneralUserMap.extraXG(64, 0, pc)
        #expect((target != nil) == programs.contains(pc))
        #expect(GeneralUserMap.extraXG(64, 127, pc) == target)
        if target != nil { #expect(GeneralUserMap.voice(64, 0, pc) == nil) }
    }
    #expect(GeneralUserMap.extraXG(64, 0, 72) == GeneralUserMap.Voice(0, 122))
    #expect(GeneralUserMap.extraXG(64, 0, 101) == GeneralUserMap.Voice(0, 126))
    #expect(GeneralUserMap.extraXG(64, 0, 116) == GeneralUserMap.Voice(3, 127))
    #expect(GeneralUserMap.extraXG(64, 128, 2) == nil)
}

@Test func extraXGSpecialVoicesAreSparseAndMelodic() throws {
    // MU2000: programs start at zero in each MSB 48 sub-bank.
    let counts: [UInt8: UInt8] = [
        0: 2, 8: 22, 16: 14, 24: 10, 48: 5, 56: 2, 64: 4,
        72: 19, 80: 1, 88: 9, 96: 5, 104: 7, 120: 1,
    ]
    for (lsb, count) in counts {
        for pc in 0..<count {
            let target = try #require(GeneralUserMap.extraXG(48, lsb, pc))
            #expect(target.bank < 120)
            #expect(target.program < 128)
        }
        #expect(GeneralUserMap.extraXG(48, lsb, count) == nil)
    }
    #expect(GeneralUserMap.extraXG(48, 0, 0) == GeneralUserMap.Voice(0, 7))
    #expect(GeneralUserMap.extraXG(48, 8, 21) == GeneralUserMap.Voice(11, 98))
    #expect(GeneralUserMap.extraXG(48, 96, 4) == GeneralUserMap.Voice(0, 119))
    #expect(GeneralUserMap.extraXG(48, 1, 0) == nil)
}

@Test func extraXGLeavesOtherVariationsAndKitsAlone() {
    #expect(GeneralUserMap.extraXG(0, 52, 48) == GeneralUserMap.Voice(0, 49))
    #expect(GeneralUserMap.extraXG(0, 96, 109) == GeneralUserMap.Voice(0, 20))
    #expect(GeneralUserMap.extraXG(0, 96, 114) == GeneralUserMap.Voice(0, 117))
    #expect(GeneralUserMap.extraXG(0, 0, 0) == nil)
    #expect(GeneralUserMap.extraXG(0, 96, 113) == nil)
    #expect(GeneralUserMap.extraXG(48, 0, 128) == nil)
    #expect(GeneralUserMap.extraXG(126, 0, 0) == nil)
    #expect(GeneralUserMap.extraXG(127, 0, 0) == nil)
}
