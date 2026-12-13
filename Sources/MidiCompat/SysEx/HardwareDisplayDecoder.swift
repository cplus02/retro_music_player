// SPDX-License-Identifier: GPL-3.0-or-later
// E08: hardware LCD text + 16x16 dot-matrix decoding (ENGINE_SPEC §5.3).

/// Which hardware family produced a display event.
public enum DisplaySource: String, Sendable, Equatable {
    case mt32
    case sc
    case mu
}

/// 16x16 dot-matrix frame: 16 columns (x 0-15, left to right), each a 16-bit
/// mask with bit 15 = top row (y 0) and bit 0 = bottom row (y 15).
public struct DotMatrix16: Sendable, Equatable {
    public var columns: InlineArray<16, UInt16>

    public init(
        columns: InlineArray<16, UInt16> = [0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0]
    ) {
        self.columns = columns
    }

    /// True when pixel (x, y) is lit. x and y are 0-15, origin top-left.
    public func isSet(x: Int, y: Int) -> Bool {
        precondition(x >= 0 && x < 16 && y >= 0 && y < 16, "dot matrix bounds")
        return columns[x] & (1 << (15 - y)) != 0
    }

    public mutating func set(x: Int, y: Int) {
        precondition(x >= 0 && x < 16 && y >= 0 && y < 16, "dot matrix bounds")
        columns[x] |= 1 << (15 - y)
    }

    public static func == (lhs: DotMatrix16, rhs: DotMatrix16) -> Bool {
        for i in 0..<16 {
            if lhs.columns[i] != rhs.columns[i] {
                return false
            }
        }
        return true
    }
}

public enum HardwareDisplayEvent: Sendable, Equatable {
    case lcdText(source: DisplaySource, text: String)
    /// SC pages are 1-15 (`10 0p 00`); MU has no pages (always 0).
    case dotMatrix(source: DisplaySource, page: UInt8, matrix: DotMatrix16)
}

extension HardwareDisplayEvent {
    public var source: DisplaySource {
        switch self {
        case .lcdText(let source, _): source
        case .dotMatrix(let source, _, _): source
        }
    }
}

/// Decodes Roland/Yamaha display payloads (checksum already validated).
public struct HardwareDisplayDecoder: Sendable {
    public init() {}

    /// LCD text: drops trailing NUL padding, takes up to `max` bytes, maps
    /// printable ASCII as-is and everything else to `?`.
    public func lcdText(_ bytes: ArraySlice<UInt8>, max: Int) -> String {
        var end = bytes.endIndex
        while end > bytes.startIndex, bytes[bytes.index(before: end)] == 0 {
            end = bytes.index(before: end)
        }
        var text = ""
        text.reserveCapacity(min(bytes[bytes.startIndex..<end].count, max))
        var count = 0
        for byte in bytes[bytes.startIndex..<end] {
            if count >= max { break }
            text.append(byte >= 0x20 && byte <= 0x7E ? Character(UnicodeScalar(byte)) : "?")
            count += 1
        }
        return text
    }

    /// SC bitmap page (64 bytes) to 16x16.
    ///
    /// Derived from the RCM2024T/HD44780 hardware (superctr/sound-carcass
    /// `docs/lcd.md`): a page is a CGRAM image (8 chars x 8 rows, one row per
    /// byte, bits 4..0 left to right), shown in the 16 level-bar cells, where
    /// column x of cell (20+k) is bar 5k+x and pattern row y is segment y
    /// (upper half) or 8+y (lower half), counted from the top. Assumes an
    /// identity page-to-CGRAM copy with in-order cell mapping (the minimal
    /// firmware implementation); awaits hardware confirmation.
    public func scBitmap(_ bytes: ArraySlice<UInt8>) -> DotMatrix16 {
        precondition(bytes.count >= 64, "SC bitmap needs 64 bytes")
        var matrix = DotMatrix16()
        for y in 0..<16 {
            for x in 0..<16 {
                let charIndex = (y / 8) * 4 + x / 5
                let byteIndex = bytes.startIndex + charIndex * 8 + y % 8
                let bit = 4 - x % 5
                if bytes[byteIndex] & (1 << bit) != 0 {
                    matrix.set(x: x, y: y)
                }
            }
        }
        return matrix
    }

    /// MU bitmap screen (48 bytes) to 16x16 (MU100 Sound List & MIDI Data,
    /// Table 1-7 figure: row y = Data(1+y), Data(17+y), Data(33+y); within a
    /// byte bit 6 is leftmost; the third byte uses bits 6-5 only).
    public func muBitmap(_ bytes: ArraySlice<UInt8>) -> DotMatrix16 {
        precondition(bytes.count >= 48, "MU bitmap needs 48 bytes")
        var matrix = DotMatrix16()
        for y in 0..<16 {
            let b0 = bytes[bytes.startIndex + y]
            let b1 = bytes[bytes.startIndex + 16 + y]
            let b2 = bytes[bytes.startIndex + 32 + y]
            for x in 0..<7 {
                if b0 & (1 << (6 - x)) != 0 { matrix.set(x: x, y: y) }
            }
            for x in 7..<14 {
                if b1 & (1 << (6 - (x - 7))) != 0 { matrix.set(x: x, y: y) }
            }
            if b2 & 0x40 != 0 { matrix.set(x: 14, y: y) }
            if b2 & 0x20 != 0 { matrix.set(x: 15, y: y) }
        }
        return matrix
    }
}
