// SPDX-License-Identifier: GPL-3.0-or-later

/// One XG slot. State is inline so copying a chase snapshot never shares mutable storage.
public struct InsertionState: Sendable, Equatable {
    public var part: UInt8 = 127
    public var enabled = true
    public var type: UInt16
    public var parameters: InlineArray<16, UInt16>
    public var depths = InlineArray<5, UInt8>(repeating: 64)
    public var supportsDSP: Bool { Self.model(type)?.supportsDSP == true }

    // Derived on delivery only. Never feed a modulated value back into the preset.
    public var modulatedDrive: Double?
    public var snapDrive = false

    /// MU100 pp.16–17: the Control marker applies to all five sources.
    public var ac1ParameterIndex: Int? { controlledParameterIndex }
    public var controlledParameterIndex: Int? { Self.model(type)?.controlledParameterIndex }

    public init(variation: Bool = false) {
        type = variation ? 0x0500 : 0x4900
        parameters = Self.defaults(type)
    }

    private struct Model: Sendable {
        let id: UInt16
        let supportsDSP: Bool
        var controlledParameterIndex: Int? = nil
        let defaults: InlineArray<16, UInt16>
    }

    private static let models: InlineArray<5, Model> = [
        // MU100 Data List, Insertion Effect 1/2 reset: P5 is 0x40, not generic XG's 48.
        Model(id: 0x4900, supportsDSP: true, controlledParameterIndex: 0,
              defaults: [40, 20, 72, 53, 64, 0, 43, 74, 10, 127, 120, 0, 0, 0, 0, 0]),
        Model(id: 0x0500, supportsDSP: false,
              defaults: [3333, 1667, 5000, 5000, 74, 100, 10, 0, 0, 32, 0, 60, 28, 64, 46, 64]),
        // XG Effect Default Data, Distortion/Variation blocks. Preserve reserved
        // bytes for chase, but only process parameters defined by the MU100.
        Model(id: 0x4A00, supportsDSP: true, controlledParameterIndex: 0,
              defaults: [29, 24, 68, 45, 55, 0, 41, 72, 10, 127, 104, 0, 0, 0, 0, 0]),
        Model(id: 0x4C00, supportsDSP: true,
              defaults: [70, 34, 60, 10, 70, 28, 46, 0, 0, 127, 0, 0, 0, 0, 0, 0]),
        Model(id: 0x4D00, supportsDSP: true,
              defaults: [28, 70, 46, 70, 0, 0, 0, 0, 0, 127, 34, 64, 10, 0, 0, 0]),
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
        let delay = !variation && XGEffectTable.mu2000WideInsertion(type)
        if a == model || a == model + 1 {
            let next = a == model ? v << 8 : (type & 0xFF00) | v
            if next != type {
                type = next
                parameters = Self.defaults(next)
                if variation, let model = XGEffectTable.model(next) {
                    for i in 0..<16 { parameters[i] = model.defaults[i] }
                } else if Self.model(next) == nil,
                    let values = XGEffectTable.mu2000Defaults(next, block: variation ? 4 : 8)
                {
                    for i in 0..<16 { parameters[i] = values[i] }
                }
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
        guard lhs.modulatedDrive == rhs.modulatedDrive, lhs.snapDrive == rhs.snapDrive,
            lhs.part == rhs.part, lhs.type == rhs.type, lhs.enabled == rhs.enabled else { return false }
        for i in 0..<16 where lhs.parameters[i] != rhs.parameters[i] { return false }
        for i in 0..<5 where lhs.depths[i] != rhs.depths[i] { return false }
        return true
    }
}

extension PortState {
    /// Approximation: Yamaha documents depth and polarity, not the transfer law.
    /// Normalize each signed half independently, sum in P1 units and clamp once.
    public func insertionForDelivery(_ slot: Int, chase: Bool = false) -> InsertionState {
        var result = insertions[slot]
        guard slot < 2, result.part < 16, let index = result.controlledParameterIndex else {
            return result
        }
        let c = Int(result.part)
        result.snapDrive = chase
        var delta = 0.0
        var active = false
        for source in 0..<5 {
            let depth = Double(result.depths[source]) - 64
            if depth == 0 { continue }
            active = true
            let value: Double
            switch source {
            case 0: value = Double(channels[c].controllers[1])
            case 1:
                let bend = Double(channels[c].pitchBend) - 8192
                value = 127 * bend / (bend < 0 ? 8192 : 8191)
            case 2: value = Double(channels[c].channelPressure)
            case 3: value = Double(channels[c].ac1Value)
            default: value = Double(channels[c].ac2Value)
            }
            delta += value * depth / (depth < 0 ? 64 : 63)
        }
        if active {
            result.modulatedDrive = min(127, max(0, Double(result.parameters[index]) + delta))
        }
        return result
    }
}
