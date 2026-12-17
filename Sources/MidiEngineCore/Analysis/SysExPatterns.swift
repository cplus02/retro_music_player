// SPDX-License-Identifier: GPL-3.0-or-later
// canonical SysEx reset/feature matchers, shared by PreScanner
// and SysExDecoder. Single definition on purpose: the two must never
// disagree on what a reset is. All matchers take zero-copy arena slices
// (audio-thread safe: no allocation) and assume MIDI core model-framed messages
// (leading F0; trailing F7 real or boundary-supplied).

/// Reset markers recognized for standard detection (Rule 1 shapes).
public enum ResetMarker: Sendable, Equatable {
    case gm1
    case gm2
    case gs
    case gsExit
    case sc88Mode
    case xg
    case mt32

    public var standard: MIDIStandard {
        switch self {
        case .gm1, .gsExit: return .gm1
        case .gm2: return .gm2
        case .gs, .sc88Mode: return .gs
        case .xg: return .xg
        case .mt32: return .mt32
        }
    }

    /// Classify a complete framed message. Nil when not a marker.
    /// Device IDs are never filtered (any accepted); Roland checksums are
    /// TempoMap's job (validate + fix), not detection's.
    public static func classify(_ message: ArraySlice<UInt8>) -> ResetMarker? {
        let n = message.count
        guard n >= 2, byte(message, 0) == 0xF0 else { return nil }
        // GM1/GM2 System On: F0 7E dev 09 01/03 F7.
        if n == 6, byte(message, 1) == 0x7E, byte(message, 3) == 0x09 {
            if byte(message, 4) == 0x01 { return .gm1 }
            if byte(message, 4) == 0x03 { return .gm2 }
            return nil
        }
        // GS Reset / Exit GS: F0 41 dev 42 12 40 00 7F 00/7F sum F7.
        if n == 11, byte(message, 1) == 0x41, byte(message, 3) == 0x42,
            byte(message, 4) == 0x12, byte(message, 5) == 0x40,
            byte(message, 6) == 0x00, byte(message, 7) == 0x7F,
            byte(message, 10) == 0xF7
        {
            if byte(message, 8) == 0x00 { return .gs }
            if byte(message, 8) == 0x7F { return .gsExit }
        }
        // SC-88 System Mode Set: F0 41 dev 42 12 00 00 7F data+ sum F7.
        if n >= 11, byte(message, 1) == 0x41, byte(message, 3) == 0x42,
            byte(message, 4) == 0x12, byte(message, 5) == 0x00,
            byte(message, 6) == 0x00, byte(message, 7) == 0x7F
        {
            return .sc88Mode
        }
        // XG System On: F0 43 1n 4C 00 00 7E 00 F7.
        if n == 9, byte(message, 1) == 0x43, byte(message, 2) & 0xF0 == 0x10,
            byte(message, 3) == 0x4C, byte(message, 4) == 0x00,
            byte(message, 5) == 0x00, byte(message, 6) == 0x7E,
            byte(message, 7) == 0x00
        {
            return .xg
        }
        // MT-32 data: F0 41 dev 16 12 <valid address> ... (DT1; positionally a
        // reset marker). Unmapped addresses (e.g. a GS file's mistyped Model
        // ID) are not MT-32 evidence.
        if isMT32Data(message) {
            return .mt32
        }
        return nil
    }

    /// Any Roland GS DT1 (41 dev 42 12), resets included (callers route).
    public static func isGSSysEx(_ message: ArraySlice<UInt8>) -> Bool {
        message.count >= 6 && byte(message, 0) == 0xF0 && byte(message, 1) == 0x41
            && byte(message, 3) == 0x42 && byte(message, 4) == 0x12
    }

    /// Any Yamaha XG message (43 1n 4C), resets included (callers route).
    public static func isXGSysEx(_ message: ArraySlice<UInt8>) -> Bool {
        message.count >= 6 && byte(message, 0) == 0xF0 && byte(message, 1) == 0x43
            && byte(message, 2) & 0xF0 == 0x10 && byte(message, 3) == 0x4C
    }

    /// A Roland MT-32 DT1 (`F0 41 dev 16 12 aa bb cc data...`) whose address
    /// is one the hardware (and Munt) actually maps.
    ///
    /// `00/01/02 xx xx` (patch/timbre-temp style regions) exist only for the
    /// single-part form `dev < 0x10`; for global devices (`dev >= 0x10`,
    /// including 0x10 and 0x7F) the map starts at `03 00 00`, so
    /// `F0 41 10 16 12 00 ...` is an empty address that a real unit discards.
    /// Old game files sometimes carry such a mistyped GS message (Model ID
    /// `42` written as `16`); it must not count as MT-32 evidence.
    public static func isMT32Data(_ message: ArraySlice<UInt8>) -> Bool {
        guard message.count >= 9, byte(message, 0) == 0xF0, byte(message, 1) == 0x41,
            byte(message, 3) == 0x16, byte(message, 4) == 0x12
        else { return false }
        let device = byte(message, 2)
        let high = byte(message, 5)
        switch high {
        case 0x03, 0x04, 0x05, 0x08, 0x10, 0x20, 0x7F:
            return true
        case 0x00, 0x01, 0x02:
            return device < 0x10
        default:
            return false
        }
    }

    private static func byte(_ message: ArraySlice<UInt8>, _ index: Int) -> UInt8 {
        message[message.startIndex + index]
    }
}
