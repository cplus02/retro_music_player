// SPDX-License-Identifier: GPL-3.0-or-later
import Accelerate
import Foundation
import MidiAudio
import MidiCompat
import MidiEngineCore

/// MU100 Effect Parameter List p.16: stereo dry, mono wet, no gate for insertion.
/// Yamaha specifies the controls but not the transfer curves or gain staging.
final class DriveInsert: StereoInsert {
    private var low = BiquadCoefficients.identity
    private var mid = BiquadCoefficients.identity
    private var cutoff = BiquadCoefficients.identity
    private var lowMemory = FilterMemory()
    private var midMemory = FilterMemory()
    private var cutoffMemory = FilterMemory()
    // Symmetric Kaiser FIR with 40 taps per phase plus the center tap. The two passes delay wet audio
    // by 40 frames plus ADAA's half oversample. Dry stays sample-exact.
    private var rate = 0.0
    private let factor: Int, length: Int
    private var up: [Double]
    private var down: [Double]
    private var input = [Double](repeating: 0, count: 82)
    private var shaped: [Double]

    init(highRejection: Bool = false) {
        factor = highRejection ? 8 : 4
        length = factor * 40 + 1
        up = .init(repeating: 0, count: factor * 41)
        down = .init(repeating: 0, count: length)
        shaped = .init(repeating: 0, count: 2 * length)
    }

    private var head = 0
    private var cursor = 0
    private var previous = 0.0
    private var blocker = BiquadCoefficients.identity
    private var blocker2 = BiquadCoefficients.identity
    private var dc2 = FilterMemory()
    private var dc = FilterMemory()

    private func prepare(_ sampleRate: Double) {
        rate = sampleRate
        // Butterworth pole pairs, -3 dB combined at 30 Hz.
        blocker = Biquad.highpass(frequency: 30, q: 0.541196100146197, sampleRate: rate)
        blocker2 = Biquad.highpass(frequency: 30, q: 1.306562964876377, sampleRate: rate)
        let fc = min(21000, rate * 0.4375) / (Double(factor) * rate)
        let radius = Double(length / 2)
        let beta = factor == 8 ? 10.5 : 8.0
        var sum = 0.0
        for i in 0..<length {
            let x = Double(i) - radius
            let sinc = x == 0 ? 2 * fc : sin(2 * .pi * fc * x) / (.pi * x)
            // I0(beta * sqrt(1 - r²)), Normalize below.
            let z = (beta * beta * 0.25) * (1 - x * x / (radius * radius))
            var window = 1.0, term = 1.0
            for k in 1...22 {
                term *= z / Double(k * k)
                window += term
            }
            down[i] = sinc * window
            sum += down[i]
        }
        for i in 0..<length {
            down[i] /= sum
            up[(i % factor) * 41 + i / factor] = Double(factor) * down[i]
        }
    }

    @inline(__always)
    private func primitive(_ x: Double) -> Double {
        let a = abs(x)
        let hard = a <= 1 ? x * x * 0.5 : a - 0.5
        return (1 - edge) * sqrt(1 + x * x) + edge * hard
    }

    @inline(__always)
    private func antialiased(_ sample: Double) -> Double {
        // Keep the previous sample unscaled: use the same instantaneous
        // pre-gain on both endpoints even while a controller is moving.
        let a = previous * drive, b = sample * drive
        previous = sample
        if abs(b - a) < 1e-7 {
            let x = (a + b) * 0.5
            return (1 - edge) * x / sqrt(1 + x * x) + edge * min(1, max(-1, x))
        }
        return (primitive(b) - primitive(a)) / (b - a)
    }

    private var drive = 1.0
    private var driveRamp = LinearSmoothedGain(sampleRate: 48_000)
    private var driveTarget: Double?
    private var wasModulated = false
    private var wetLevel = 0.0
    private var edge = 0.0
    private var wetGain = 0.0
    private var dryGain = 1.0

    func reset() {
        lowMemory = FilterMemory()
        midMemory = FilterMemory()
        cutoffMemory = FilterMemory()
        dc = FilterMemory()
        dc2 = FilterMemory()
        input.withUnsafeMutableBufferPointer { $0.update(repeating: 0) }
        shaped.withUnsafeMutableBufferPointer { $0.update(repeating: 0) }
        head = 0
        cursor = 0
        previous = 0
        driveTarget = nil
        wasModulated = false
    }

    func configure(_ state: InsertionState, sampleRate: Double) {
        if state.snapDrive || rate != sampleRate { reset() }
        if rate != sampleRate { prepare(sampleRate) }
        let p = state.parameters
        // Ramp P1 in its native units (linear in dB), including the return
        // to the base value. Direct, unmodulated SysEx retains its old timing.
        let target = state.modulatedDrive ?? Double(min(p[0], 127))
        if driveTarget == nil || state.snapDrive {
            driveRamp = LinearSmoothedGain(value: Float(target), sampleRate: sampleRate)
        } else if target != driveTarget {
            if wasModulated || state.modulatedDrive != nil {
                driveRamp.setTarget(Float(target))
            } else {
                driveRamp.snapTo(Float(target))
            }
        }
        driveTarget = target
        wasModulated = state.modulatedDrive != nil
        if driveRamp.isSettled { drive = pow(10, 2.4 * target / 127) }
        low = Biquad.lowShelf(
            frequency: XGFrequency.hz(min(40, max(4, p[1]))),
            gainDB: Double(min(76, max(52, p[2]))) - 64, slope: 1, sampleRate: sampleRate)
        cutoff = p[3] >= 60 ? .identity : Biquad.lowpass(
            frequency: XGFrequency.hz(max(34, p[3])), q: 1 / sqrt(2), sampleRate: sampleRate)
        mid = Biquad.peaking(
            frequency: XGFrequency.hz(min(54, max(14, p[6]))),
            gainDB: Double(min(76, max(52, p[7]))) - 64,
            q: Double(min(120, max(10, p[8]))) / 10, sampleRate: sampleRate)
        let mix = (Double(min(127, max(1, p[9]))) - 1) / 126
        dryGain = 1 - mix
        wetLevel = mix * Double(min(127, p[4]))
        wetGain = wetLevel / (127 * sqrt(drive))
        let sharpness = Double(min(127, p[10])) / 127
        // Over Drive retains a softer knee than Distortion even at maximum Edge.
        edge = state.type == 0x4A00 ? 0.4 * sharpness : 0.4 + 0.6 * sharpness
    }

    func process(_ left: UnsafeMutablePointer<Float>, _ right: UnsafeMutablePointer<Float>, count: Int) {
        up.withUnsafeBufferPointer { phases in
            down.withUnsafeBufferPointer { fir in
                input.withUnsafeMutableBufferPointer { ring in
                    shaped.withUnsafeMutableBufferPointer { output in
                        run(left, right, count, phases.baseAddress!, fir.baseAddress!,
                            ring.baseAddress!, output.baseAddress!)
                    }
                }
            }
        }
    }

    private func run(_ left: UnsafeMutablePointer<Float>, _ right: UnsafeMutablePointer<Float>,
                     _ count: Int, _ taps: UnsafePointer<Double>, _ decimator: UnsafePointer<Double>,
                     _ src: UnsafeMutablePointer<Double>, _ history: UnsafeMutablePointer<Double>) {
        for i in 0..<count {
            if !driveRamp.isSettled {
                let value = Double(driveRamp.next())
                // Preserve the exact Double endpoint and update the compensation
                // together with the pre-gain, once per output sample.
                let control = driveRamp.isSettled ? (driveTarget ?? value) : value
                drive = pow(10, 2.4 * control / 127)
                wetGain = wetLevel / (127 * sqrt(drive))
            }
            let l = Double(left[i]), r = Double(right[i])
            let mono = (l + r) * 0.5
            // Mirrored rings give contiguous dot products across wraparound.
            head = head == 0 ? 40 : head - 1
            src[head] = mono
            src[head + 41] = mono
            var filtered = 0.0
            for phase in 0..<factor {
                var u = 0.0
                vDSP_dotprD(src + head, 1, taps + phase * 41, 1, &u, 41)
                let y = antialiased(u)
                cursor = cursor == 0 ? length - 1 : cursor - 1
                history[cursor] = y
                history[cursor + length] = y
                if phase == 0 {
                    vDSP_dotprD(history + cursor, 1, decimator, 1, &filtered, vDSP_Length(length))
                }
            }
            let bandLimited = cutoffMemory.tick(dc2.tick(dc.tick(filtered, blocker), blocker2), cutoff)
            let wet = wetGain * midMemory.tick(lowMemory.tick(bandLimited, low), mid)
            left[i] = Float(dryGain * l + wet)
            right[i] = Float(dryGain * r + wet)
        }
    }
}
