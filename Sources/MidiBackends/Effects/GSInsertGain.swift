// SPDX-License-Identifier: Apache-2.0
// Copyright © 2026 Spessasus
// Adapted for Swift from spessasus/spessasynth_core 4a6935c3, gs/implementation/dsp/glue.ts.
// Fixed-size tables shared across the native GS insertion processors.

enum GSInsertGain {
    static let stageGain = (127.0 / 128) * (127.0 / 128) * (127.0 / 128)
    static func levelGain(_ value: Int) -> Double { Double(levels[value]) / 128 }
    static func panLeft(_ value: Int) -> Double { Double(pans[value]) / 128 }
    static func panRight(_ value: Int) -> Double { Double(pans[127 - value]) / 128 }
    static func balanceDry(_ value: Int) -> Double { balance(114 - value) }
    static func balanceWet(_ value: Int) -> Double { balance(value - 14) }

    private static func balance(_ step: Int) -> Double {
        Double(min(50, max(0, step)) * 127 / 50) / 128
    }

    // Measured 7-bit curves (not linear volume or constant-power pan).
    private static let levels: InlineArray<128, UInt8> = [
        0, 1, 1, 2, 3, 4, 4, 5, 6, 6, 7, 8, 9, 9, 10, 11,
        12, 12, 13, 14, 15, 15, 16, 17, 18, 19, 19, 20, 21, 22, 23, 23,
        24, 25, 26, 27, 28, 28, 29, 30, 31, 32, 33, 34, 34, 35, 36, 37,
        38, 39, 40, 41, 42, 43, 44, 44, 45, 46, 47, 48, 49, 50, 51, 52,
        53, 54, 55, 56, 57, 58, 59, 60, 61, 62, 63, 64, 65, 66, 67, 68,
        70, 71, 72, 73, 74, 75, 76, 77, 78, 79, 81, 82, 83, 84, 85, 86,
        87, 89, 90, 91, 92, 93, 95, 96, 97, 98, 99, 101, 102, 103, 104, 106,
        107, 108, 110, 111, 112, 114, 115, 116, 117, 119, 120, 122, 123, 124, 126, 127,
    ]
    private static let pans: InlineArray<128, UInt8> = [
        127, 127, 126, 126, 125, 125, 125, 124, 124, 123, 123, 123, 122, 122, 121, 121,
        120, 120, 119, 119, 119, 118, 118, 117, 117, 116, 116, 115, 115, 114, 114, 113,
        113, 112, 112, 111, 111, 110, 110, 109, 109, 108, 108, 107, 106, 106, 105, 105,
        104, 103, 103, 102, 102, 101, 100, 100, 99, 98, 98, 97, 96, 96, 95, 94,
        94, 93, 92, 91, 91, 90, 89, 88, 88, 87, 86, 85, 84, 83, 83, 82,
        81, 80, 79, 78, 77, 76, 75, 74, 73, 72, 71, 70, 69, 68, 66, 65,
        64, 63, 62, 60, 59, 58, 56, 55, 53, 52, 50, 49, 47, 45, 44, 42,
        40, 38, 36, 34, 32, 30, 27, 25, 22, 20, 17, 14, 11, 7, 4, 0,
    ]

}
