// SPDX-License-Identifier: GPL-3.0-or-later
// E09: MT-32 no-ROM degraded mapping (ENGINE_SPEC §5.6).

/// Maps MT-32 timbres, rhythm keys, and part assignment onto the GM catalog
/// path (FluidSynth) when no ROM is available (`.automatic` only).
public struct MT32FallbackMapper: Sendable {
    public init() {}

    /// MT-32 timbre (program) to GM program. Adapted from ScummVM's
    /// `MidiDriver::_mt32ToGm` (GPL-3.0-or-later; game-tested across hundreds
    /// of MT-32 soundtracks); rows are 0x00-0x0F, 0x10-0x1F, ....
    public static let timbreToGM: InlineArray<128, UInt8> = [
        0, 1, 0, 2, 4, 4, 5, 3, 16, 17, 18, 16, 16, 19, 20, 21,
        6, 6, 6, 7, 7, 7, 8, 112, 62, 62, 63, 63, 38, 38, 39, 39,
        88, 95, 52, 98, 97, 99, 14, 54, 102, 96, 53, 102, 81, 100, 14, 80,
        48, 48, 49, 45, 41, 40, 42, 42, 43, 46, 45, 24, 25, 28, 27, 104,
        32, 32, 34, 33, 36, 37, 35, 35, 79, 73, 72, 72, 74, 75, 64, 65,
        66, 67, 71, 71, 68, 69, 70, 22, 56, 59, 57, 57, 60, 60, 58, 61,
        61, 11, 11, 98, 14, 9, 14, 13, 12, 107, 107, 77, 78, 78, 76, 76,
        47, 117, 127, 118, 118, 116, 115, 119, 115, 112, 55, 124, 123, 0, 14, 117,
    ]

    public func gmProgram(mt32Program: UInt8) -> UInt8 {
        Self.timbreToGM[Int(mt32Program & 0x7F)]
    }

    /// Per-key rhythm overrides (empty: no verified divergences yet).
    /// ScummVM passes MT-32 rhythm keys through unmapped (GM drums derive
    /// from the same Roland lineage); add rows here only with hardware proof.
    private static let rhythmOverrides: [(key: UInt8, gm: UInt8)] = []

    /// MT-32 rhythm key to GM drum note (identity unless overridden).
    public func gmDrumNote(mt32Key: UInt8) -> UInt8 {
        for (key, gm) in Self.rhythmOverrides where key == mt32Key {
            return gm
        }
        return mt32Key
    }

    /// Factory channel assignment: parts 1-8 on channels 2-9 (values 1-8),
    /// rhythm on channel 10 (value 9); channel 1 unassigned (§5.6).
    public static let factoryAssignment = MT32ChannelAssignment([1, 2, 3, 4, 5, 6, 7, 8, 9])

    /// Inverts an assignment to channel -> part (0-8), -1 = unassigned.
    /// Values above 16 are invalid and treated as OFF. The rhythm part (8)
    /// wins ties (drum-ness matters more than melodic sharing).
    public func partMap(assignment: MT32ChannelAssignment) -> InlineArray<16, Int8> {
        var map: InlineArray<16, Int8> = InlineArray(repeating: -1)
        for part in 0..<8 {
            let value = assignment.channels[part]
            if value < 16 {
                map[Int(value)] = Int8(part)
            }
        }
        let rhythm = assignment.channels[8]
        if rhythm < 16 {
            map[Int(rhythm)] = 8
        }
        return map
    }
}
