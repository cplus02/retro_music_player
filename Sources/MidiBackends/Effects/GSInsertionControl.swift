// SPDX-License-Identifier: GPL-3.0-or-later
// EFX destinations and factory values verified against SpessaSynth Core
// 4a6935c3, gs/implementation/dsp/effects (see THIRD_PARTY_LICENSES.md).

/// The two parameters marked in the Sound Canvas effect descriptions.
/// Expand only their unwritten bytes to the factory values. The caller keeps
/// the authored patch intact, so controller moves never accumulate or step
/// through an intermediate unmodulated value on a live edit.
enum GSInsertionControl {
    static func apply(_ type: UInt16, _ offsets: SIMD2<Int8>, to bytes: inout SIMD32<UInt8>) {
        let x = Int(offsets.x), y = Int(offsets.y)
        func move(_ index: Int, _ initial: Int, _ offset: Int, min low: Int = 0, max high: Int = 127) {
            let address = index + 3
            let base = bytes[address] == 0xFF ? initial : Int(bytes[address])
            bytes[address] = UInt8(max(low, min(high, base + offset)))
        }
        // Zero-based parameter index and default for source 1, then source 2.
        func pair(_ first: Int, _ a: Int, _ second: Int, _ b: Int) {
            move(first, a, x)
            move(second, b, y)
        }
        switch type {
        case 0x0100: move(19, 127, x) // Stereo EQ has only one target.
        case 0x0101, 0x0131: pair(18, 64, 19, 127)
        case 0x0102: pair(0, 64, 1, 127)
        case 0x0103: // Humanizer: vowel in five steps.
            move(2, 0, x * 5 / 128, max: 4)
            move(19, 127, y)
        case 0x0110: pair(0, 48, 18, 64)
        case 0x0111: pair(0, 76, 18, 64)
        case 0x0120: pair(0, 36, 1, 16)
        case 0x0121: pair(2, 68, 4, 40)
        case 0x0122: pair(10, 0, 19, 127)
        case 0x0123: pair(3, 11, 5, 104)
        case 0x0124: pair(3, 79, 5, 54)
        case 0x0125, 0x0126: pair(1, 60, 2, 96)
        case 0x0130: pair(18, 64, 19, 104)
        case 0x0140, 0x0143, 0x0144: pair(1, 8, 15, 64)
        case 0x0141: pair(4, 60, 15, 127)
        case 0x0142: pair(3, 8, 15, 64)
        case 0x0150: pair(2, 88, 15, 48)
        case 0x0151: pair(4, 12, 15, 40)
        case 0x0152, 0x0157: pair(3, 80, 15, 48)
        case 0x0153: pair(8, 80, 15, 48)
        case 0x0154: pair(0, 60, 2, 80)
        case 0x0155: pair(2, 120, 15, 64)
        case 0x0156: pair(15, 42, 19, 112)
        case 0x0160, 0x0161: // Coarse pitch is restricted to -24...+12 semitones.
            move(0, 71, x, min: 40, max: 76)
            if type == 0x0160 { move(4, 59, y, min: 40, max: 76) }
            else { move(2, 84, y) }
        case 0x0170: // 3D Auto: switch turning in steps of 64.
            move(1, 25, x)
            move(3, 1, y / 64, max: 1)
        case 0x0171: pair(0, 64, 19, 127)
        case 0x0172: pair(15, 127, 18, 64)
        case 0x0173: pair(3, 0, 15, 127)
        case 0x0200, 0x0203: pair(1, 64, 9, 64)
        case 0x0201, 0x0204: pair(1, 64, 9, 32)
        case 0x0202, 0x0205: pair(1, 64, 9, 48)
        case 0x0206: pair(0, 64, 9, 64)
        case 0x0207, 0x0208: pair(0, 64, 9, 48)
        case 0x0209, 0x1101: pair(4, 64, 9, 48)
        case 0x020A: pair(3, 104, 9, 48)
        case 0x020B, 0x1102: pair(4, 64, 9, 64)
        case 0x0300: pair(0, 13, 16, 0)
        case 0x0400: pair(5, 80, 18, 15)
        case 0x0401: pair(5, 80, 18, 0)
        case 0x0402: pair(1, 60, 5, 80)
        case 0x0403: pair(13, 100, 17, 30)
        case 0x0404: pair(1, 55, 18, 80)
        case 0x0405: pair(5, 48, 18, 64)
        case 0x0406: pair(16, 60, 17, 64)
        case 0x0500: pair(0, 50, 1, 20)
        case 0x1100: pair(4, 64, 9, 40)
        case 0x1103: pair(1, 48, 6, 76)
        case 0x1104: pair(1, 48, 14, 0)
        case 0x1105: pair(1, 48, 6, 16)
        case 0x1106: pair(1, 48, 7, 68)
        case 0x1107: pair(1, 16, 14, 0)
        case 0x1108: pair(1, 16, 7, 68)
        default: break
        }
    }
}
