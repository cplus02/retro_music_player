// SPDX-License-Identifier: GPL-3.0-or-later

extension GeneralUserMap {
    // GS CM-64 PCM (CC0=126): program numbers are NOT GM numbers.
    private static let pcm: InlineArray<64, UInt8> = [
        1, 1, 1, 3, 0, 1, 1, 4, 4, 5, 25, 25, 25, 28, 28, 36,
        36, 36, 36, 37, 37, 37, 37, 33, 33, 34, 34, 35, 32, 52, 52, 52,
        52, 49, 48, 50, 50, 16, 16, 16, 17, 16, 16, 17, 17, 17, 56, 56,
        57, 57, 57, 57, 57, 57, 65, 66, 67, 65, 61, 61, 61, 61, 61, 55,
    ]

    static func cm(_ msb: UInt8, _ pc: UInt8) -> Voice {
        if msb == 126 {
            guard pc < 64 else { return Voice(0, pc) }
            switch pc {
            case 8, 12, 13, 35, 36, 60, 61: return Voice(8, pcm[Int(pc)])
            default: return Voice(0, pcm[Int(pc)])
            }
        }
        // CM-64 LA shares the MT-32 factory order, not its user patch memory.
        switch pc {
        case 12...14: return Voice(pc == 13 ? 8 : 0, 19)  // Pipe Organ
        case 17: return Voice(8, 6)
        case 23: return Voice(0, 8)
        case 26: return Voice(8, 62)
        case 27: return Voice(8, 63)
        case 35: return Voice(0, 92)
        case 38, 46, 126: return Voice(11, 98)
        case 39: return Voice(0, 85)
        case 40: return Voice(0, 5)
        case 42: return Voice(0, 68)  // Oboe 2001
        case 43: return Voice(2, 102)
        case 44: return Voice(8, 81)
        case 52, 53: return Voice(0, 40)
        case 58: return Voice(0, 46)
        case 72: return Voice(0, 73)
        case 89: return Voice(1, 56)
        case 91: return Voice(1, 57)
        case 96: return Voice(8, 61)
        case 99: return Voice(1, 98)
        case 106: return Voice(0, 21)  // Sho
        case 114: return Voice(0, 118)  // Deep Snare, not GM Gunshot
        case 119: return Voice(11, 119)
        case 120: return Voice(8, 115)
        case 125: return Voice(11, 81)  // One Note Jam
        case 127: return Voice(0, 90)  // Jungle Tune
        default: return Voice(0, MT32FallbackMapper.timbreToGM[Int(pc)])
        }
    }

    // Only after an exact GS miss. Effect variations in a single PC may
    // represent unrelated sounds (e.g. scratches vs telephone rings).
    static func gsFamily(_ msb: UInt8, _ pc: UInt8) -> Voice? {
        switch (msb, pc) {
        case (3...4, 120), (6, 120): return Voice(1, 120) // guitar cuts
        case (10, 120): return Voice(2, 120) // string slap
        case (6, 122): return Voice(3, 122) // wind
        case (16...17, 122): return Voice(12, 122) // broadband noise
        case (5, 123): return Voice(1, 123) // growl
        case (7...9, 124): return Voice(4, 124) // scratches / tape
        case (10, 124): return Voice(11, 127) // interference
        case (11, 125): return Voice(3, 127) // percussive bang
        case (6...8, 126): return Voice(0, 126) // applause
        case (16...20, 126): return Voice(0, 54) // vocal samples
        case (4...5, 127): return Voice(3, 127) // explosions
        default: return nil
        }
    }

    // GM2 numbers variations by LSB; GU stores the corresponding GS variants.
    static func gm2Bank(_ lsb: UInt8, _ pc: UInt8) -> UInt8? {
        switch (lsb, pc) {
        case (1, 4), (1, 5), (1, 6), (1, 14), (1, 16), (1, 17), (1, 19), (1, 21),
            (1, 24), (1, 25), (1, 26), (1, 27), (2, 28), (1, 30), (1, 31),
            (2, 38), (1, 39), (1, 50), (1, 61), (1, 62), (1, 63),
            (2, 80), (2, 81), (1, 107), (1, 115...118): return 8
        case (2, 14): return 9
        case (2, 25): return 16
        default: return nil
        }
    }
}
