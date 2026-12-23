// SPDX-License-Identifier: GPL-3.0-or-later

/// Yamaha MU1000/2000 Data List pp. 99–101: Effect 1, 02 01 xx.
/// Keep the two bytes of a type distinct from a 14-bit parameter. 0xFF
/// means untouched, not zero. Inline storage keeps seek and RT edits allocation-free.
public struct XGEffectParameters: Sendable, Equatable {
    private var lower = SIMD64<UInt8>(repeating: 0xFF)
    private var upper = SIMD64<UInt8>(repeating: 0xFF)
    public internal(set) var dry = SIMD16<UInt8>(repeating: 127)

    public init() {}

    public subscript(_ address: Int) -> UInt8 {
        get { address < 64 ? lower[address] : upper[address - 64] }
        set {
            if address < 64 { lower[address] = newValue }
            else { upper[address - 64] = newValue }
        }
    }

    mutating func write(address: UInt8, value: UInt8, low: UInt8?) {
        let a = Int(address)
        // A program loads its parameter defaults, not a new mixer configuration.
        if a == 0 || a == 0x20 || a == 0x40 {
            let extra = a == 0x40 ? 0x70 : a + 0x10
            for i in (a + 2)..<(a == 0x40 ? 0x56 : a + 12) { self[i] = 0xFF }
            for i in extra..<(extra + 6) { self[i] = 0xFF }
        }
        self[a] = value
        if let low { self[a + 1] = low }
    }
}
