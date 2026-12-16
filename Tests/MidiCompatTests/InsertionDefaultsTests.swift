// SPDX-License-Identifier: GPL-3.0-or-later
import MidiCompat
import Testing

@Test func insertionModelDefaultsFollowTypeChangesAndPreserveAssignment() {
    var state = InsertionState()
    state.part = 4
    state.depths[3] = 83
    let presets: [(UInt8, [UInt16], Int?)] = [
        (0x49, [40, 20, 72, 53, 64, 0, 43, 74, 10, 127, 120], 0),
        (0x4A, [29, 24, 68, 45, 55, 0, 41, 72, 10, 127, 104], 0),
        (0x4C, [70, 34, 60, 10, 70, 28, 46, 0, 0, 127], nil),
        (0x4D, [28, 70, 46, 70, 0, 0, 0, 0, 0, 127, 34, 64, 10], nil),
    ]
    for (model, values, target) in presets {
        state.apply(address: 0, value: model, variation: false)
        #expect(state.supportsDSP)
        #expect(state.ac1ParameterIndex == target)
        #expect(state.part == 4 && state.depths[3] == 83)
        for index in 0..<16 {
            let expected: UInt16 = index < values.count ? values[index] : 0
            #expect(state.parameters[index] == expected)
        }
        state.parameters[0] = 100
    }
    state.apply(address: 0, value: 0x49, variation: false)
    state.apply(address: 1, value: 1, variation: false)
    #expect(!state.supportsDSP)
    #expect(state.ac1ParameterIndex == nil)
}
