// SPDX-License-Identifier: GPL-3.0-or-later

/// MU100 pp.41–43. Raw values survive partial writes and chase. Model-specific
/// bounds apply at consumption so an intermediate MSB is never truncated.
public struct XGEffectBlock: Sendable, Equatable {
    public private(set) var type: UInt16
    public var values: SIMD16<UInt16>
    public var pan: UInt8 = 64
    public var level: UInt8 = 64

    public init(variation state: InsertionState) {
        type = state.type
        values = .zero
        for i in 0..<16 { values[i] = state.parameters[i] }
    }

    init(_ id: UInt16) {
        type = id
        values = XGEffectTable.model(id)?.defaults ?? .zero
        if id == 0x0100 { values[9] = 0 }
    }

    mutating func select(_ id: UInt16, block: Int) {
        guard id != type else { return }
        type = id
        // The reset chart says "depends on type". Assume selection restores
        // the preset, leaving mixer controls alone.
        if let model = XGEffectTable.model(id), model.blocks & block != 0 {
            values = model.defaults
            if block == 1 && id == 0x0100 { values[9] = 0 }
        } else {
            values = XGEffectTable.mu2000Defaults(id, block: block) ?? .zero
        }
    }

    public func bounded(_ index: Int, block: Int) -> Int {
        guard let p = XGEffectTable.parameter(type, index: index, block: block) else { return 0 }
        return min(p.range.upperBound, max(p.range.lowerBound, Int(values[index])))
    }

    mutating func set(_ address: Int, _ byte: UInt8) {
        switch address {
        case 2...11: values[address - 2] = UInt16(byte)
        case 12: level = byte
        case 13: pan = max(1, byte)
        case 16...21: values[address - 6] = UInt16(byte)
        default: break
        }
    }
}

public struct XGEffectState: Sendable, Equatable {
    public var active = false
    public var reverb = XGEffectBlock(0x0100)
    public var chorus = XGEffectBlock(0x4100)
    public var variation = XGEffectBlock(0x0500)
    public var system = false
    public var chorusToReverb: UInt8 = 0
    public var variationToReverb: UInt8 = 0
    public var variationToChorus: UInt8 = 0
    public var eqType: UInt8 = 0
    public var eq = XGEffectTable.eq(0)
    public init() {}

    mutating func writeEQ(_ address: UInt8, _ value: UInt8) {
        if address == 0 {
            guard value <= 4 else { return }
            eqType = value
            eq = XGEffectTable.eq(value)
            return
        }
        guard address <= 20 else { return }
        let i = Int(address) - 1
        switch i % 4 {
        case 0: eq[i] = min(76, max(52, value))
        case 1:
            switch i {
            case 1: eq[i] = min(40, max(4, value))
            case 17: eq[i] = min(58, max(28, value))
            default: eq[i] = min(54, max(14, value))
            }
        case 2: eq[i] = min(120, max(1, value))
        default: if i == 3 || i == 19 { eq[i] = min(1, value) }
        }
    }
}
