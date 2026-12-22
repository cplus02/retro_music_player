// SPDX-License-Identifier: Apache-2.0
// Copyright © 2026 Spessasus
// Adapted for Swift from SpessaSynth Core 4a6935c3, effects/dsp/{grid_read,
// fixed_read,delay_line,kaiser}. Host-rate memory, 32 kHz read positions.
import Foundation

struct GSGridLine {
    var samples = [Float]()
    var frame = 0
    var mask = 0

    mutating func configure(rate: Double, seconds: Double = 0.357) {
        _ = Self.kernel.count
        let length = Int(ceil(seconds * rate)) + 24
        let count = 1 << (Int.bitWidth - length.leadingZeroBitCount)
        samples = .init(repeating: 0, count: count)
        mask = count - 1
        frame = 0
    }

    mutating func write(_ sample: Double) {
        frame += 1
        samples[frame & mask] = Float(sample)
    }

    func read(_ delay: Int) -> Double {
        delay < frame ? Double(samples[(frame - delay) & mask]) : 0
    }
}

/// First-order Thiran allpass between host samples. Initialize from the
/// adjacent sample when a tap moves or skips a frame.
private struct GSGridTap {
    var delay = -1.0
    var next = -1
    var state = 0.0

    mutating func read(_ line: GSGridLine, _ offset: Double) -> Double {
        if offset < 0.25 { return line.read(0) }
        if offset == floor(offset) { return line.read(Int(offset)) }
        let d = max(0.5, offset)
        let i = Int(d - 0.5)
        let f = d - Double(i)
        if next != line.frame || delay != d {
            let n = Int(d + 1)
            let a = line.read(n)
            state = a + (line.read(n + 1) - a) * (d + 1 - Double(n))
        }
        next = line.frame + 1
        delay = d
        let y = line.read(i + 1) + ((1 - f) / (1 + f)) * (line.read(i) - state)
        state = abs(y) < 1e-30 ? 0 : y
        return y
    }
}

struct GSGrid {
    private var near = GSGridTap(), far = GSGridTap()
    var last = -100_000

    mutating func read(_ line: GSGridLine, position: Double, step: Double, offset: Double = 0, bandLimited: Bool = false) -> Double {
        let index = Int(floor(position))
        if bandLimited {
            let a = line.bandRead(Double(index) * step - offset)
            let f = position - Double(index)
            if f == 0 { return a }
            return a + f * (line.bandRead(Double(index + 1) * step - offset) - a)
        }
        if abs(last - index) == 1 { swap(&near, &far) }
        last = index
        let a = near.read(line, Double(index) * step - offset)
        let f = position - Double(index)
        if f == 0 { return a }
        let b = far.read(line, Double(index + 1) * step - offset)
        return a + f * (b - a)
    }
}

extension GSGridLine {
    // Build once, during configure. Quantize the 16 taps before normalizing,
    // as the reference Float32Array does for each of its 1025 phases.
    private static let kernel: [Float] = {
        func i0(_ x: Double) -> Double {
            var sum = 1.0, term = 1.0
            for k in 1..<32 {
                let ratio = x / Double(2 * k)
                term *= ratio * ratio
                sum += term
            }
            return sum
        }
        let scale = i0(8)
        var taps = [Float](repeating: 0, count: 1025 * 16)
        for phase in 0...1024 {
            var sum = 0.0
            for i in 0..<16 {
                let t = Double(i - 7) - Double(phase) / 1024
                let x = Double.pi * t
                let value = (t == 0 ? 1 : sin(x) / x) * (i0(8 * sqrt(1 - t * t / 64)) / scale)
                taps[phase * 16 + i] = Float(value)
                sum += value
            }
            for i in 0..<16 {
                let index = phase * 16 + i
                taps[index] = Float(Double(taps[index]) / sum)
            }
        }
        return taps
    }()

    func bandRead(_ offset: Double) -> Double {
        if offset <= 0 { return read(0) }
        let n = Int(offset)
        let fraction = offset - Double(n)
        if fraction == 0 { return read(n) }
        var result = 0.0
        if n >= 7 {
            let row = Int((fraction * 1024).rounded()) * 16
            for i in 0..<16 { result += Double(Self.kernel[row + i]) * read(n - 7 + i) }
        } else {
            let count = n >= 3 ? 8 : (n >= 1 ? 4 : 3)
            let start = n >= 3 ? n - 3 : max(0, n - 1)
            let t = offset - Double(start)
            for j in 0..<count {
                var w = 1.0
                for k in 0..<count where k != j { w *= (t - Double(k)) / Double(j - k) }
                result += w * read(start + j)
            }
        }
        return result
    }
}
