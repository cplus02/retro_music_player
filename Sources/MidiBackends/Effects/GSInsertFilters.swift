// SPDX-License-Identifier: Apache-2.0
// Copyright © 2026 Spessasus
// Swift adaptations of SpessaSynth Core 4a6935c3 svf_section.ts, first_order_filter.ts and
// output_lag.ts. Preallocate at configure time; one independent state per path.

import Foundation

/// State-variable section. Keep the integrators running on bypass and preserve
/// the damped band-pass state when the cabinet's resonance changes.
struct GSSection {
    private var a1 = 1.0, a2 = 0.0, a3 = 0.0
    private var m0 = 1.0, m1 = 0.0, m2 = 0.0
    private var s1 = 0.0, s2 = 0.0, damping = 0.0

    mutating func clear() { s1 = 0; s2 = 0 }
    mutating func bypass() { m0 = 1; m1 = 0; m2 = 0 }

    mutating func poleZero(_ wp: Double, _ qp: Double, _ wz: Double, _ qz: Double) {
        design(wp, qp, 1, wz / qz, wz * wz)
    }

    // Map a Chamberlin prototype from the 32 kHz hardware rate to the host rate.
    mutating func chamberlin(_ hz: Double, _ q: Double, high: Bool, warp: (Double) -> Double) {
        let k = 2 * sin(.pi * hz / 32_000)
        let dk = k / q
        let denominator = 4 - 2 * dk - k * k
        let w = warp((32_000 / .pi) * atan(k / sqrt(denominator)))
        let resonance = k * sqrt(denominator) / (2 * dk)
        let z = warp(8000)
        design(w, resonance, high ? 4 / denominator : -(w * w) / (z * z), 0, high ? 0 : w * w)
    }

    mutating func design(_ w: Double, _ q: Double, _ n2: Double, _ n1: Double, _ n0: Double) {
        analog(n2, n1, n0, 1, w / q, w * w)
    }

    mutating func analog(_ n2: Double, _ n1: Double, _ n0: Double, _ d2: Double, _ d1: Double, _ d0: Double) {
        let g = sqrt(d0 / d2)
        let k = d1 / (d2 * g)
        m0 = n2 / d2
        m1 = n1 / (d2 * g) - m0 * k
        m2 = n0 / d0 - m0
        if k > damping || m2 == 0 { s1 *= damping / k }
        damping = k
        a1 = 1 / (1 + g * (g + k))
        a2 = g * a1
        a3 = g * g * a1
    }

    mutating func process(_ x: Double) -> Double {
        let v3 = x - s2
        let v1 = a1 * s1 + a2 * v3
        let v2 = s2 + a2 * s1 + a3 * v3
        s1 = 2 * v1 - s1
        s2 = 2 * v2 - s2
        if abs(s1) < 1e-30 { s1 = 0 }
        if abs(s2) < 1e-30 { s2 = 0 }
        return m0 * x + m1 * v1 + m2 * v2
    }
}

struct GSFirstOrder {
    private var b0 = 1.0, b1 = 0.0, a1 = 0.0
    private var x1 = 0.0, y1 = 0.0

    mutating func clear() { x1 = 0; y1 = 0 }
    mutating func bypass() { b0 = 1; b1 = 0; a1 = 0 }

    mutating func analog(_ gain: Double, _ zero: Double, _ pole: Double) {
        b0 = gain * (1 + zero) / (1 + pole)
        b1 = gain * (zero - 1) / (1 + pole)
        a1 = (1 - pole) / (1 + pole)
    }

    mutating func set(_ b0: Double, _ b1: Double, _ a1: Double) {
        self.b0 = b0; self.b1 = b1; self.a1 = a1
    }

    mutating func highPass(_ w: Double) { analog(1, 0, w) }

    mutating func lowPass(_ w: Double) {
        b0 = w / (1 + w)
        b1 = b0
        a1 = (1 - w) / (1 + w)
    }

    mutating func lowShelf(_ w: Double, dB: Double) {
        let g = pow(10, dB / 20)
        analog(1, g >= 1 ? w : w * g, g >= 1 ? w / g : w)
    }

    mutating func highShelf(_ w: Double, dB: Double) {
        let g = pow(10, dB / 20)
        analog(g, g >= 1 ? w : w / g, g >= 1 ? w * g : w)
    }

    mutating func process(_ x: Double) -> Double {
        let y = b0 * x + b1 * x1 + a1 * y1
        x1 = x
        y1 = abs(y) < 1e-30 ? 0 : y
        return y1
    }
}

/// Left input and right output each lag one 32 kHz sample. At fractional
/// host delays use a Thiran allpass; whole delays use Float storage precision.
struct GSOutputLag {
    private var a = [Double](), inputs = [Double](), outputs = [Double]()

    init(delay: Double = 0) {
        let whole = abs(delay - delay.rounded()) < 1e-9
        let order = whole ? Int(delay.rounded()) : Int(delay) + 1
        inputs = [Double](repeating: 0, count: order + 1)
        guard !whole else { return }
        outputs = [Double](repeating: 0, count: order)
        var binomial = 1.0
        for k in 1...order {
            binomial = binomial * Double(order - k + 1) / Double(k)
            var product = 1.0
            for n in 0...order {
                let d = delay - Double(order)
                product *= (d + Double(n)) / (d + Double(k) + Double(n))
            }
            a.append((k % 2 == 0 ? 1 : -1) * binomial * product)
        }
    }

    mutating func clear() {
        for i in inputs.indices { inputs[i] = 0 }
        for i in outputs.indices { outputs[i] = 0 }
    }

    mutating func process(_ x: Double) -> Double {
        let order = inputs.count - 1
        for i in (1..<inputs.count).reversed() { inputs[i] = inputs[i - 1] }
        inputs[0] = x
        var y = inputs[order]
        if a.isEmpty { return Double(Float(y)) }
        for i in a.indices { y += a[i] * (inputs[order - 1 - i] - outputs[i]) }
        if abs(y) < 1e-30 { y = 0 }
        for i in (1..<order).reversed() { outputs[i] = outputs[i - 1] }
        outputs[0] = y
        return y
    }
}
