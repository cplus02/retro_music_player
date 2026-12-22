// SPDX-License-Identifier: GPL-3.0-or-later

// First-order shelves adapted from spessasus/spessasynth_core (Apache-2.0),
// 4a6935c3fedc48eb47b378d462e4bd26529c7779, src/synthesizer/audio_engine/
// effects/gs/implementation/equalizer.ts. Modified for in-place SIMD stereo,
// per-part history and exact bypass rather than mixing into an output bus.

import Foundation

/// SC-88Pro pp. 48–49, 195: one pair of shelves per port, switched per part.
/// Configure before rendering. All state is inline and render-thread exclusive.
final class GSEqualizer {
    private struct Shelf {
        let b0, b1, a1: Double

        init?(frequency: Double, gain: UInt8, high: Bool, sampleRate: Double) {
            guard gain != 64 else { return nil }
            let dB = min(12, max(-12, Double(gain) - 64))
            let k = tan(.pi * min(frequency, 0.45 * sampleRate) / sampleRate)
            let g = pow(10, abs(dB) / 20)
            let scale = high ? g : 1
            let pole = high ? g * k : k / g
            var b0 = scale * (1 + k), b1 = scale * (k - 1)
            var a0 = 1 + pole, a1 = pole - 1
            // A cut is the inverse of the corresponding boost.
            if dB < 0 {
                swap(&b0, &a0)
                swap(&b1, &a1)
            }
            self.b0 = b0 / a0
            self.b1 = b1 / a0
            self.a1 = a1 / a0
        }
    }

    private struct ShelfState {
        var z = SIMD2<Double>.zero

        // Transposed direct form II. The SIMD lanes are independent L and R.
        mutating func filter(_ x: SIMD2<Double>, _ k: Shelf) -> SIMD2<Double> {
            let y = x * k.b0 + z
            z = x * k.b1 - y * k.a1
            return y
        }

        mutating func flushDenormals() {
            for lane in 0..<2 where abs(z[lane]) < 1e-25 { z[lane] = 0 }
        }
    }

    private struct PartState {
        var low = ShelfState()
        var high = ShelfState()
    }

    private var state = InlineArray<16, PartState>(repeating: PartState())
    private var sampleRate = 48_000.0
    private var parameters = SIMD4<UInt8>(0, 64, 0, 64)
    private var parts: UInt16 = .max
    private var low: Shelf?
    private var high: Shelf?

    func configure(sampleRate: Double) {
        precondition(sampleRate.isFinite && sampleRate > 0)
        self.sampleRate = sampleRate
        update(SIMD4(0, 64, 0, 64), parts: .max)
        reset()
    }

    /// Clear history without changing the current patch or part switches.
    func reset() {
        for part in 0..<16 { state[part] = PartState() }
    }

    /// Validated GS 40 02 00...03 bytes and the 40 4x 20 switches in channel order.
    func update(_ values: SIMD4<UInt8>, parts: UInt16) {
        guard values != parameters || parts != self.parts else { return }
        if values != parameters {
            // The manual labels these 200/400 Hz; upstream measured 225/425 Hz.
            low = Shelf(frequency: values[0] & 1 == 0 ? 225 : 425,
                        gain: values[1], high: false, sampleRate: sampleRate)
            high = Shelf(frequency: values[2] & 1 == 0 ? 3_000 : 6_000,
                         gain: values[3], high: true, sampleRate: sampleRate)
            parameters = values
        }
        // Bypassed filters must never resume a stale tail. Leave all other histories intact.
        for part in 0..<16 {
            if parts & (1 << part) == 0 {
                state[part] = PartState()
            } else {
                if low == nil { state[part].low = ShelfState() }
                if high == nil { state[part].high = ShelfState() }
            }
        }
        self.parts = parts
    }

    /// In-place on 16 planar stereo pairs. `first` is a channel index, not a plane index.
    func process(dry: [UnsafeMutablePointer<Float>], first: Int, count: Int) {
        let low = self.low, high = self.high
        guard low != nil || high != nil, parts != 0, count > 0 else { return }
        for part in 0..<16 where parts & (1 << part) != 0 {
            let index = (first + part) * 2
            let left = dry[index], right = dry[index + 1]
            var s = state[part]
            for frame in 0..<count {
                var x = SIMD2(Double(left[frame]), Double(right[frame]))
                if let low { x = s.low.filter(x, low) }
                if let high { x = s.high.filter(x, high) }
                left[frame] = Float(x.x)
                right[frame] = Float(x.y)
            }
            s.low.flushDenormals()
            s.high.flushDenormals()
            state[part] = s
        }
    }
}
