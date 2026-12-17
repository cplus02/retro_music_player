// SPDX-License-Identifier: GPL-3.0-or-later
// triangular-PDF dither for integer WAV export (§7.3).
//
// TPDF spanning ±1 LSB (peak-to-peak 2 LSB) decorrelates quantization error
// (no harmonic distortion, no noise modulation — just steady hiss). Uses a
// seeded xorshift64* (deterministic exports by default: same input renders
// bit-identical files; MIDIPlayerEngine may reseed per export if it ever wants that).

/// Seeded TPDF dither (single-threaded export use; value semantics, no sharing).
public struct TPDFDither: Sendable {
    private var state: UInt64

    /// - Parameter seed: nonzero 64-bit seed (0 maps to a fixed nonzero key).
    public init(seed: UInt64 = 0x2545_F491_4F6C_DD1D) {
        self.state = seed == 0 ? 0x2545_F491_4F6C_DD1D : seed
    }

    private mutating func uniform() -> Double {
        var x = state
        x ^= x >> 12
        x ^= x << 25
        x ^= x >> 27
        state = x
        let product = x &* 0x2545_F491_4F6C_DD1D
        return Double(product >> 11) / Double(1 << 53)
    }

    /// Triangular noise in ±1 LSB units (call per sample, per channel).
    private mutating func tpdf() -> Double {
        uniform() + uniform() - 1.0
    }

    /// Quantizes one Float32 sample ([-1, 1]) to 16-bit (saturating, never wraps).
    public mutating func dither16(_ sample: Float) -> Int16 {
        let clamped = min(1, max(-1, Double(sample)))
        let lsb = 1.0 / 32768.0
        let quantized = (clamped + tpdf() * lsb) / lsb
        return Int16(min(32767, max(-32768, quantized.rounded())))
    }

    /// Quantizes one Float32 sample to 24-bit, returned in the low 3 bytes.
    public mutating func dither24(_ sample: Float) -> Int32 {
        let clamped = min(1, max(-1, Double(sample)))
        let lsb = 1.0 / 8388608.0
        let quantized = (clamped + tpdf() * lsb) / lsb
        return Int32(min(8_388_607, max(-8_388_608, quantized.rounded())))
    }
}
