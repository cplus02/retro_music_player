// SPDX-License-Identifier: GPL-3.0-or-later
// Song-aware MT-32 instrument names.
//
// A real MT-32 maps program change N through its *patch memory* to a timbre
// (group A/B ROM, group M = timbre memory, group R = rhythm). Songs routinely
// rewrite patch memory (DT1 05 xx xx) and upload their own timbres (DT1 08 xx
// xx), so the ROM-default name of program N is often not what is sounding.
// This type replays those DT1 writes and answers "what is program N called
// right now?". It never touches audio; it only affects labels.

public struct MT32PatchNaming: Sendable, Equatable {
    private static let patchBase: UInt32 = 0x05 << 14  // linear of padded 05 00 00
    private static let patchSize = 128 * 8
    private static let timbreBase: UInt32 = 0x08 << 14  // linear of padded 08 00 00
    private static let timbreStride = 256  // padded 08 (2n) 00
    private static let timbreCount = 64

    private var patchBytes = [UInt8](repeating: 0, count: MT32PatchNaming.patchSize)
    private var patchWritten = [Bool](repeating: false, count: MT32PatchNaming.patchSize)
    private var timbreBytes = [UInt8](
        repeating: 0, count: MT32PatchNaming.timbreCount * MT32PatchNaming.timbreStride)
    private var timbreWritten = [Bool](
        repeating: false, count: MT32PatchNaming.timbreCount * MT32PatchNaming.timbreStride)

    public init() {}

    /// Back to ROM defaults (MT-32 reset, DT1 7F 00 00).
    public mutating func reset() { self = MT32PatchNaming() }

    /// Applies one DT1 write (`address` is the 7-bit-padded 24-bit form as it
    /// appears on the wire; `data` the content bytes).
    public mutating func apply(address padded: UInt32, data: [UInt8]) {
        if (padded >> 16) == 0x7F {
            reset()
            return
        }
        // Wire address bytes are 7-bit; linear = b0<<14 | b1<<7 | b2.
        let linear = ((padded >> 16) & 0x7F) << 14 | ((padded >> 8) & 0x7F) << 7 | (padded & 0x7F)
        for (i, byte) in data.enumerated() {
            let at = linear &+ UInt32(i)
            if at >= Self.patchBase, at < Self.patchBase + UInt32(Self.patchSize) {
                let k = Int(at - Self.patchBase)
                patchBytes[k] = byte
                patchWritten[k] = true
            } else if at >= Self.timbreBase,
                at < Self.timbreBase + UInt32(Self.timbreCount * Self.timbreStride)
            {
                let k = Int(at - Self.timbreBase)
                timbreBytes[k] = byte
                timbreWritten[k] = true
            }
        }
    }

    /// Name of the timbre that program `program` currently selects.
    public func name(program: UInt8) -> String {
        let p = Int(program & 0x7F)
        // Unwritten patch memory = ROM default (0-63 → group A, 64-127 → group B).
        let groupByte: Int
        let numberByte: Int
        if patchWritten[p * 8] {
            groupByte = Int(patchBytes[p * 8])
        } else {
            groupByte = p < 64 ? 0 : 1
        }
        if patchWritten[p * 8 + 1] {
            numberByte = Int(patchBytes[p * 8 + 1])
        } else {
            numberByte = p & 63
        }
        let number = numberByte & 63
        switch groupByte & 3 {
        case 0: return PresetTables.mt32Name(program: UInt8(number))
        case 1: return PresetTables.mt32Name(program: UInt8(64 + number))
        case 2:
            let base = number * Self.timbreStride
            guard (0..<10).allSatisfy({ timbreWritten[base + $0] }) else {
                return "Memory \(number + 1)"
            }
            let chars = timbreBytes[base..<(base + 10)].map { b -> Character in
                (32...126).contains(b) ? Character(UnicodeScalar(b)) : "?"
            }
            let text = String(chars).trimmingTrailingSpaces()
            return text.isEmpty ? "Memory \(number + 1)" : text
        default:
            return "Rhythm \(number + 1)"
        }
    }
}

extension String {
    fileprivate func trimmingTrailingSpaces() -> String {
        var s = self
        while s.last == " " { s.removeLast() }
        return s
    }
}
