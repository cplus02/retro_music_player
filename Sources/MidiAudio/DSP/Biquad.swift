// SPDX-License-Identifier: GPL-3.0-or-later
// P2-06a: RBJ biquad coefficient design (Double precision), TDF-II friendly.
// Reference: W3C Audio EQ Cookbook (https://www.w3.org/TR/audio-eq-cookbook/).
//
// Coefficients are normalized by a0 and stored as Double; the runtime filters
// (EQ10, SoundStageBank wet filters) keep Double state as well — a 31.5 Hz
// shelf in Float would leak visible rounding noise.
import Foundation

/// Normalized biquad coefficients (a0 == 1). TDF-II:
/// `y = b0*x + z1; z1 = b1*x - a1*y + z2; z2 = b2*x - a2*y`.
public struct BiquadCoefficients: Sendable, Equatable {
    public var b0: Double
    public var b1: Double
    public var b2: Double
    public var a1: Double
    public var a2: Double

    public init(b0: Double = 1, b1: Double = 0, b2: Double = 0, a1: Double = 0, a2: Double = 0) {
        self.b0 = b0
        self.b1 = b1
        self.b2 = b2
        self.a1 = a1
        self.a2 = a2
    }

    public static let identity = BiquadCoefficients()
}

/// RBJ cookbook designs. Every function clamps the frequency to
/// `(0, 0.45 * sampleRate]` so 16 kHz stays valid at 44.1 kHz and no design
/// can reach Nyquist.
public enum Biquad {
    @inline(__always)
    private static func clampedOmega(_ freq: Double, _ sampleRate: Double) -> Double {
        let f = min(max(freq, 1), 0.45 * sampleRate)
        return 2 * Double.pi * f / sampleRate
    }

    private static func normalized(
        _ b0: Double, _ b1: Double, _ b2: Double, _ a0: Double, _ a1: Double, _ a2: Double
    ) -> BiquadCoefficients {
        let inv = 1 / a0
        return BiquadCoefficients(
            b0: b0 * inv, b1: b1 * inv, b2: b2 * inv, a1: a1 * inv, a2: a2 * inv
        )
    }

    public static func peaking(
        frequency: Double, gainDB: Double, q: Double, sampleRate: Double
    ) -> BiquadCoefficients {
        let a = pow(10, gainDB / 40)
        let w0 = clampedOmega(frequency, sampleRate)
        let alpha = sin(w0) / (2 * q)
        let c = cos(w0)
        return normalized(
            1 + alpha * a, -2 * c, 1 - alpha * a,
            1 + alpha / a, -2 * c, 1 - alpha / a
        )
    }

    public static func lowShelf(
        frequency: Double, gainDB: Double, slope: Double, sampleRate: Double
    ) -> BiquadCoefficients {
        let a = pow(10, gainDB / 40)
        let w0 = clampedOmega(frequency, sampleRate)
        let c = cos(w0)
        let alpha = sin(w0) / 2 * ((a + 1 / a) * (1 / slope - 1) + 2).squareRoot()
        let t = 2 * a.squareRoot() * alpha
        return normalized(
            a * ((a + 1) - (a - 1) * c + t),
            2 * a * ((a - 1) - (a + 1) * c),
            a * ((a + 1) - (a - 1) * c - t),
            (a + 1) + (a - 1) * c + t,
            -2 * ((a - 1) + (a + 1) * c),
            (a + 1) + (a - 1) * c - t
        )
    }

    public static func highShelf(
        frequency: Double, gainDB: Double, slope: Double, sampleRate: Double
    ) -> BiquadCoefficients {
        let a = pow(10, gainDB / 40)
        let w0 = clampedOmega(frequency, sampleRate)
        let c = cos(w0)
        let alpha = sin(w0) / 2 * ((a + 1 / a) * (1 / slope - 1) + 2).squareRoot()
        let t = 2 * a.squareRoot() * alpha
        return normalized(
            a * ((a + 1) + (a - 1) * c + t),
            -2 * a * ((a - 1) + (a + 1) * c),
            a * ((a + 1) + (a - 1) * c - t),
            (a + 1) - (a - 1) * c + t,
            2 * ((a - 1) - (a + 1) * c),
            (a + 1) - (a - 1) * c - t
        )
    }

    public static func lowpass(
        frequency: Double, q: Double, sampleRate: Double
    ) -> BiquadCoefficients {
        let w0 = clampedOmega(frequency, sampleRate)
        let alpha = sin(w0) / (2 * q)
        let c = cos(w0)
        return normalized(
            (1 - c) / 2, 1 - c, (1 - c) / 2, 1 + alpha, -2 * c, 1 - alpha
        )
    }

    public static func highpass(
        frequency: Double, q: Double, sampleRate: Double
    ) -> BiquadCoefficients {
        let w0 = clampedOmega(frequency, sampleRate)
        let alpha = sin(w0) / (2 * q)
        let c = cos(w0)
        return normalized(
            (1 + c) / 2, -(1 + c), (1 + c) / 2, 1 + alpha, -2 * c, 1 - alpha
        )
    }

    /// Magnitude |H(e^{jw})| at `frequency` (analytic; used by Auto-Headroom
    /// and by the tests as an independent reference).
    public static func magnitude(
        _ k: BiquadCoefficients, frequency: Double, sampleRate: Double
    ) -> Double {
        let w = 2 * Double.pi * frequency / sampleRate
        let c1 = cos(w)
        let s1 = sin(w)
        let c2 = cos(2 * w)
        let s2 = sin(2 * w)
        let nr = k.b0 + k.b1 * c1 + k.b2 * c2
        let ni = -(k.b1 * s1 + k.b2 * s2)
        let dr = 1 + k.a1 * c1 + k.a2 * c2
        let di = -(k.a1 * s1 + k.a2 * s2)
        let num = nr * nr + ni * ni
        let den = dr * dr + di * di
        return (num / max(den, 1e-300)).squareRoot()
    }
}
