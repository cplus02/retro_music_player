// SPDX-License-Identifier: GPL-3.0-or-later

/// One XG slot. State is inline so copying a chase snapshot never shares mutable storage.
public struct InsertionState: Sendable, Equatable {
    public var part: UInt8 = 127
    public var enabled = true
    public var type: UInt16
    public var parameters: InlineArray<16, UInt16>
    public var depths = InlineArray<5, UInt8>(repeating: 64)
    public var supportsDSP: Bool { Self.model(type)?.supportsDSP == true }

    public init(variation: Bool = false) {
        type = variation ? 0x0500 : 0x4900
        parameters = Self.defaults(type)
    }

    private struct Model: Sendable {
        let id: UInt16
        let supportsDSP: Bool
        let defaults: InlineArray<16, UInt16>
    }

    private static let models: InlineArray<3, Model> = [
        Model(id: 0x4900, supportsDSP: false,
              defaults: [40, 20, 72, 53, 64, 0, 43, 74, 10, 127, 120, 0, 0, 0, 0, 0]),
        Model(id: 0x0500, supportsDSP: false,
              defaults: [3333, 1667, 5000, 5000, 74, 100, 10, 0, 0, 32, 0, 60, 28, 64, 46, 64]),
        // Neutral shelves until explicit parameter writes.
        Model(id: 0x4D00, supportsDSP: true,
              defaults: [16, 64, 46, 64, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0]),
    ]

    private static func model(_ type: UInt16) -> Model? {
        for index in models.indices where models[index].id == type { return models[index] }
        return nil
    }

    private static func defaults(_ type: UInt16) -> InlineArray<16, UInt16> {
        model(type)?.defaults ?? .init(repeating: 0)
    }

    /// Resolve parameter banks at playback time, including type changes inside a single batch.
    public mutating func apply(address: UInt8, value: UInt8, variation: Bool) {
        guard value < 128 else { return }
        let a = Int(address)
        let v = UInt16(value)
        let model = variation ? 0x40 : 0
        let assignment = variation ? 0x5B : 0x0C
        let extended = variation ? 0x70 : 0x20
        let wide = variation ? 0x42 : 0x30
        let delay = (5...8).contains(type >> 8)
        if a == model || a == model + 1 {
            let next = a == model ? v << 8 : (type & 0xFF00) | v
            if next != type {
                type = next
                parameters = Self.defaults(next)
            }
        } else if a == assignment {
            part = value < 16 ? value : 127
        } else if (1...5).contains(a - assignment) {
            depths[a - assignment - 1] = value
        } else if (0..<6).contains(a - extended) {
            parameters[10 + a - extended] = v
        } else if !variation && !delay && (2...11).contains(a) {
            parameters[a - 2] = v
        } else if (variation || delay) && (0..<20).contains(a - wide) {
            let i = (a - wide) / 2
            let old = parameters[i]
            parameters[i] = a.isMultiple(of: 2) ? (v << 7) | (old & 127) : (old & 0x3F80) | v
        }
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        guard lhs.part == rhs.part, lhs.type == rhs.type, lhs.enabled == rhs.enabled else { return false }
        for i in 0..<16 where lhs.parameters[i] != rhs.parameters[i] { return false }
        for i in 0..<5 where lhs.depths[i] != rhs.depths[i] { return false }
        return true
    }
}
