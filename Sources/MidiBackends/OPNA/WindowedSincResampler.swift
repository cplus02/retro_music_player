// SPDX-License-Identifier: GPL-3.0-or-later
// Streaming arbitrary-ratio resampler for the OPNA backend: a Kaiser-windowed
// sinc low-pass looked up per output sample on a 256-entry phase table. The
// chip renders at 332.8 kHz (clock/12); this brings it to the device rate.
//
// Pull protocol: ask `inputNeeded(forOutputs:)`, append exactly that many
// input samples, and `process` yields exactly that many outputs. Keeping
// only the window (half a kernel of history and of look-ahead) between
// calls is what holds the delay constant.
// Nothing allocates after init; the input buffer slides by update(from:).

import Foundation

final class WindowedSincResampler {
    /// Input samples per output sample (> 0; < 1 upsamples — the 0.45
    /// cutoff term then limits by the input rate, which is the correct
    /// anti-imaging low-pass for upsampling).
    let ratio: Double
    let taps: Int
    let phases: Int
    /// phases × taps, each row summing to 1 (DC gain 1).
    private let coefficients: [Float]
    /// Unconsumed input, always `inputCount` valid samples at the front.
    private var input: [Float]
    private(set) var inputCount = 0
    /// Position of the next output centre, in input samples from the front.
    private var position = 0.0
    private var half: Int { taps / 2 }

    /// - Parameter maxInputPerCall: input samples the caller may append at once.
    ///   The first call after a reset needs `maxOutputPerCall × ratio` plus a kernel.
    init?(
        inputRate: Double, outputRate: Double, taps: Int = 320, phases: Int = 256,
        maxInputPerCall: Int
    ) {
        guard inputRate > 0, outputRate > 0, taps > 0, taps % 2 == 0, phases > 0 else {
            return nil
        }
        ratio = inputRate / outputRate
        guard ratio > 0 else { return nil }
        self.taps = taps
        self.phases = phases
        // Passband edge at 0.8 × output Nyquist: a 320-tap design is deep in
        // its stopband before the aliasing band starts.
        let cutoff = min(0.4 / ratio, 0.45)
        coefficients = Self.design(cutoff: cutoff, taps: taps, phases: phases)
        input = [Float](repeating: 0, count: maxInputPerCall + 2 * taps)
        reset()
    }

    func reset() {
        for index in input.indices { input[index] = 0 }
        inputCount = 0
        position = Double(half)
    }

    /// Input samples to append so that the next `process(capacity:)` can
    /// write `capacity` outputs. Call it after every `process`.
    func inputNeeded(forOutputs capacity: Int) -> Int {
        let reach = Int((position + Double(capacity) * ratio).rounded(.up)) + half + 1
        return max(0, reach - inputCount)
    }

    /// Appends wide chip samples, then writes up to `capacity` output samples.
    /// Returns how many were written; the window stays for the next call.
    func process(
        _ input: UnsafePointer<Int32>, count: Int,
        into output: UnsafeMutablePointer<Float>, capacity: Int
    ) -> Int {
        let written: Int = self.input.withUnsafeMutableBufferPointer { buffer -> Int in
            guard count >= 0, inputCount + count <= buffer.count else { return 0 }
            for index in 0..<count {
                buffer[inputCount + index] = Float(input[index]) * (1 / 32768)
            }
            inputCount += count
            var produced = 0
            while produced < capacity {
                // Round to the nearest phase, carrying the last half-step into the next sample.
                // This avoids block-dependent truncation just below integer positions.
                let nearest = position + 0.5 / Double(phases)
                let center = Int(nearest)
                guard center + half < inputCount else { break }
                let phase = min(Int((nearest - Double(center)) * Double(phases)), phases - 1)
                let row = phase * taps
                var sum: Float = 0
                let first = center - half
                for tap in 0..<taps {
                    sum += coefficients[row + tap] * buffer[first + tap]
                }
                output[produced] = sum
                produced += 1
                position += ratio
            }
            let drop = Int(position) - half
            if drop > 0 {
                buffer.baseAddress!.update(
                    from: buffer.baseAddress! + drop, count: inputCount - drop)
                position -= Double(drop)
                inputCount -= drop
            }
            return produced
        }
        return written
    }

    /// h(t) = 2c·sinc(2ct) under a Kaiser window, sampled at each phase's
    /// fractional offset, normalised per row.
    private static func design(cutoff: Double, taps: Int, phases: Int) -> [Float] {
        let beta = 8.0  // about −80 dB stopband
        let half = Double(taps / 2)
        let windowPeak = bessel0(beta)
        var table = [Float](repeating: 0, count: phases * taps)
        for phase in 0..<phases {
            let fraction = Double(phase) / Double(phases)
            var row = [Double](repeating: 0, count: taps)
            var sum = 0.0
            for tap in 0..<taps {
                // Sample `tap` sits at −half relative to the integer centre;
                // the fractional centre lies `fraction` ahead of it.
                let t = Double(tap - taps / 2) - fraction
                let window =
                    abs(t) < half
                    ? bessel0(beta * (1 - (t / half) * (t / half)).squareRoot()) / windowPeak : 0
                let value =
                    t == 0
                    ? 2 * cutoff : window * sin(2 * Double.pi * cutoff * t) / (Double.pi * t)
                row[tap] = value
                sum += value
            }
            for tap in 0..<taps { table[phase * taps + tap] = Float(row[tap] / sum) }
        }
        return table
    }

    /// Modified Bessel function of the first kind, order 0 (series).
    private static func bessel0(_ x: Double) -> Double {
        var term = 1.0
        var sum = 1.0
        for k in 1...30 {
            term *= (x / 2) * (x / 2) / (Double(k) * Double(k))
            sum += term
            if term < 1e-12 { break }
        }
        return sum
    }
}
