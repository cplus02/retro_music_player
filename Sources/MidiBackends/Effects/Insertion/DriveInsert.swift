// SPDX-License-Identifier: GPL-3.0-or-later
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
    private var aa1 = BiquadCoefficients.identity
    private var aa2 = BiquadCoefficients.identity
    private var lowMemory = FilterMemory()
    private var midMemory = FilterMemory()
    private var cutoffMemory = FilterMemory()
    private var first = FilterMemory()
    private var second = FilterMemory()
    private var previous = 0.0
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
        first = FilterMemory()
        second = FilterMemory()
        previous = 0
        driveTarget = nil
        wasModulated = false
    }

    func configure(_ state: InsertionState, sampleRate: Double) {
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
        // Two sections of a fourth-order Butterworth at 4x the output rate.
        aa1 = Biquad.lowpass(frequency: 0.41 * sampleRate, q: 0.5411961, sampleRate: 4 * sampleRate)
        aa2 = Biquad.lowpass(frequency: 0.41 * sampleRate, q: 1.306563, sampleRate: 4 * sampleRate)
    }

    func process(_ left: UnsafeMutablePointer<Float>, _ right: UnsafeMutablePointer<Float>, count: Int) {
        for i in 0..<count {
            if !driveRamp.isSettled {
                let value = Double(driveRamp.next())
                // Preserve the exact Double endpoint and update the compensation
                // together with the pre-gain, once per output sample (not 4x).
                let control = driveRamp.isSettled ? (driveTarget ?? value) : value
                drive = pow(10, 2.4 * control / 127)
                wetGain = wetLevel / (127 * sqrt(drive))
            }
            let l = Double(left[i]), r = Double(right[i])
            let mono = (l + r) * 0.5
            let step = (mono - previous) * 0.25
            var filtered = 0.0
            // Interpolate before the nonlinearity, then filter before decimating.
            for phase in 1...4 {
                let x = drive * (previous + Double(phase) * step)
                let soft = x / sqrt(1 + x * x)
                let hard = min(1, max(-1, x))
                let shaped = soft + edge * (hard - soft)
                filtered = second.tick(first.tick(shaped, aa1), aa2)
            }
            previous = mono
            let bandLimited = cutoffMemory.tick(filtered, cutoff)
            let wet = wetGain * midMemory.tick(lowMemory.tick(bandLimited, low), mid)
            left[i] = Float(dryGain * l + wet)
            right[i] = Float(dryGain * r + wet)
        }
    }
}
