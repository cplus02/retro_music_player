// SPDX-License-Identifier: GPL-3.0-or-later
// Fixed 2:1 decimator for a 2× FluidSynth tier. NOT WIRED INTO PLAYBACK as of
// 2.4.2: the tier shipped as interpolation-only because a user reported
// distortion that could not be reproduced offline (see
// docs/EFFECTS_AND_MIDI.md §08). The component and its tests are kept so the
// oversampling tier can be re-enabled once that report is isolated.
//
// It renders the synth at 2× the device rate, so every interpolation image the
// voices would fold back below Nyquist at 1× lands above it and is removed here.
//
// Kaiser-windowed sinc, cutoff at 0.45 of the *output* Nyquist (21.6 kHz at
// 96 kHz → 48 kHz), 255 taps: about −80 dB stopband from ~22.5 kHz up, so the
// alias band (≥ 24 kHz) is suppressed and the audible band is flat. The
// group delay is `taps / 2` input frames (≈1.3 ms at 96 kHz) — constant, and
// identical for both channels.
//
// Nothing allocates after `init`; `process` is RT-safe.

import Foundation

final class TwoToOneDecimator {
    static let taps = 255
    /// Input frames of look-ahead the filter needs (group delay in input frames).
    static let half = taps / 2

    private let coefficients: [Float]
    private var buffer: [Float]
    private var bufferCount = 0
    /// Virtual input index of `buffer[0]` (may be negative right after `reset`).
    private var bufferStart = 0
    /// Virtual input index of the next output centre.
    private var nextCentre = 0

    /// - Parameter maxInputPerCall: largest `count` passed to `process`.
    init(maxInputPerCall: Int) {
        coefficients = Self.design()
        buffer = [Float](repeating: 0, count: maxInputPerCall + 2 * Self.taps)
        reset()
    }

    func reset() {
        for index in buffer.indices { buffer[index] = 0 }
        // Invariant: half a kernel of look-ahead is always queued, so every
        // call that appends 2N frames can emit exactly N. The zeros stand in
        // for the negative indices the first centre reaches into.
        bufferCount = Self.taps - 1
        bufferStart = -Self.half
        nextCentre = 0
    }

    /// Appends `count` input frames and writes up to `capacity` decimated
    /// frames. Returns how many were written (the caller zero-fills the rest).
    func process(
        _ input: UnsafePointer<Float>, count: Int,
        into output: UnsafeMutablePointer<Float>, capacity: Int
    ) -> Int {
        precondition(count >= 0 && capacity >= 0)
        if count > 0 {
            precondition(bufferCount + count <= buffer.count, "decimator capacity")
            buffer.withUnsafeMutableBufferPointer { dst in
                (dst.baseAddress! + bufferCount).update(from: input, count: count)
            }
            bufferCount += count
        }
        var produced = 0
        buffer.withUnsafeBufferPointer { src in
            let base = src.baseAddress!
            while produced < capacity {
                let first = nextCentre - Self.half - bufferStart
                guard first >= 0, first + Self.taps <= bufferCount else { break }
                var sum: Float = 0
                for tap in 0..<Self.taps { sum += coefficients[tap] * base[first + tap] }
                output[produced] = sum
                produced += 1
                nextCentre += 2
            }
            // Drop what the next centre can no longer reach.
            let keepFrom = nextCentre - Self.half - bufferStart
            if keepFrom > 0 {
                let drop = min(keepFrom, bufferCount)
                if drop < bufferCount {
                    buffer.withUnsafeMutableBufferPointer { dst in
                        dst.baseAddress!.update(from: dst.baseAddress! + drop, count: bufferCount - drop)
                    }
                }
                bufferCount -= drop
                bufferStart += drop
            }
        }
        return produced
    }

    /// h[t] = 2·fc·sinc(2·fc·t) under a Kaiser window (β = 8), DC-normalised.
    private static func design() -> [Float] {
        let fc = 0.225  // 21.6 kHz at a 96 kHz input rate
        let beta = 8.0
        let half = Double(taps / 2)
        let windowPeak = bessel0(beta)
        var raw = [Double](repeating: 0, count: taps)
        var sum = 0.0
        for tap in 0..<taps {
            let t = Double(tap) - half
            let window =
                abs(t) < half
                ? bessel0(beta * (1 - (t / half) * (t / half)).squareRoot()) / windowPeak : 0
            let value =
                t == 0
                ? 2 * fc : window * sin(2 * Double.pi * fc * t) / (Double.pi * t)
            raw[tap] = value
            sum += value
        }
        return raw.map { Float($0 / sum) }
    }

    private static func bessel0(_ x: Double) -> Double {
        var term = 1.0
        var total = 1.0
        for k in 1...30 {
            term *= (x / 2) * (x / 2) / (Double(k) * Double(k))
            total += term
            if term < 1e-12 { break }
        }
        return total
    }
}
