// SPDX-License-Identifier: Apache-2.0
// Copyright © 2026 Spessasus
// Adapted for Retro Music Player from spessasus/spessasynth_core 4a6935c3,
// gs/implementation/dsp/{effects/{phaser,auto_wah,rotary},blocks/{phaser,wah,
// rotary},conversion,glue}. Native per-frame Swift port with reusable stages,
// preallocated delay lines and independent patch selection / history reset.

import Foundation

/// Phaser (01 20), Auto Wah (01 21) and Rotary (01 22).
final class GSInsertSweep {
    private var type: UInt16 = 0x0120
    private var p = InlineArray<20, Int>(repeating: 0)
    private var phaser = GSPhaser(), wah = GSWah(), rotary = GSRotary()
    private var inputLag = GSOutputLag(), outputLag = GSOutputLag()
    private var lowL = GSFirstOrder(), lowR = GSFirstOrder()
    private var highL = GSFirstOrder(), highR = GSFirstOrder()
    private var bass = 0.0, treble = 0.0, wet = 0.0, gainL = 0.0, gainR = 0.0

    func configure(sampleRate: Double) {
        precondition(sampleRate.isFinite && sampleRate > 0)
        phaser.configure(sampleRate: sampleRate)
        wah.configure(sampleRate: sampleRate)
        rotary.configure(sampleRate: sampleRate)
        inputLag = GSOutputLag(delay: sampleRate / 32_000)
        outputLag = GSOutputLag(delay: sampleRate / 32_000)
        bass = sweepWarp(224.5, sampleRate)
        treble = sweepWarp(3969, sampleRate)
        setType(type)
    }

    func reset() {
        inputLag.clear(); outputLag.clear()
        lowL.clear(); lowR.clear(); highL.clear(); highR.clear()
        phaser.clear(); wah.clear(); rotary.clear()
        rotary.settle()
    }

    func setType(_ type: UInt16) {
        switch type {
        case 0x0120: p = [36, 16, 64, 16, 127, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 64, 64, 0, 104]
        case 0x0121: p = [1, 0, 68, 62, 40, 72, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 64, 64, 64, 96]
        case 0x0122: p = [6, 113, 24, 127, 17, 120, 88, 64, 96, 0, 0, 0, 0, 0, 0, 0, 64, 64, 0, 127]
        default: return
        }
        self.type = type
        update()
        reset()
    }

    func setParameter(_ index: Int, value: UInt8) {
        guard p.indices.contains(index), value <= 127 else { return }
        if type == 0x0121 && (index == 0 || index == 6) && value > 1 { return }
        p[index] = Int(value)
        update()
    }

    private func update() {
        let low = Double(max(-12, min(12, p[16] - 64)))
        let high = Double(max(-12, min(12, p[17] - 64)))
        lowL.lowShelf(bass, dB: low); lowR.lowShelf(bass, dB: low)
        highL.highShelf(treble, dB: high); highR.highShelf(treble, dB: high)
        let gain = GSInsertGain.levelGain(p[19]) * GSInsertGain.stageGain
        let output = gain / (127.0 / 256)
        switch type {
        case 0x0120:
            phaser.set(manual: p[0], rate: GSInsertGain.rate1(p[1]), depth: p[2], resonance: p[3])
            wet = GSInsertGain.levelGain(p[4]) * (127.0 / 128)
            gainL = gain; gainR = gain
        case 0x0121:
            wah.set(bandPass: p[0] == 1, sensitivity: p[1], manual: p[2], peak: p[3],
                    rate: GSInsertGain.rate1(p[4]), depth: p[5], up: p[6] == 1)
            gainL = GSInsertGain.panLeft(p[18]) * 4 * output
            gainR = GSInsertGain.panRight(p[18]) * 4 * output
        default:
            let fast = p[10] >= 64
            rotary.set(hornRate: GSInsertGain.rate1(p[fast ? 5 : 4]), drumRate: GSInsertGain.rate1(p[fast ? 1 : 0]),
                       hornAccel: p[6], drumAccel: p[2], hornLevel: p[7], drumLevel: p[3], separation: p[8])
            gainL = output; gainR = output
        }
    }

    func process(left: Float, right: Float) -> (left: Float, right: Float) {
        var l = Double(left), r = Double(right)
        if type == 0x0120 {
            phaser.step()
            l += wet * phaser.process(0, l)
            r += wet * phaser.process(1, r)
        } else {
            // The left input and the mono pan's right output each lag one hardware tick.
            let mono = 0.5 * (inputLag.process(l) + r) * (127.0 / 256 * 127 / 128)
            if type == 0x0121 {
                let y = highL.process(lowL.process(wah.process(mono)))
                return (Float(y * gainL), Float(outputLag.process(y * gainR)))
            }
            (l, r) = rotary.process(mono)
        }
        return (Float(highL.process(lowL.process(l)) * gainL), Float(highR.process(lowR.process(r)) * gainR))
    }
}

private func sweepWarp(_ hz: Double, _ rate: Double) -> Double {
    tan(.pi * min(hz, 0.49 * rate) / rate)
}

private func wrapped(_ phase: Double) -> Double {
    phase >= 1 ? phase - 2 : (phase < -1 ? phase + 2 : phase)
}

/// Both sweeps use a triangle and the chorus swing in milliseconds divided by 16.
private struct SweepLFO {
    var phase = 0.0, increment = 0.0, depth = 0.0

    mutating func set(_ hz: Double, _ code: Int, _ rate: Double) {
        increment = 2 * hz / rate
        depth = GSInsertGain.modulationDepth(code) / 16
    }

    mutating func next() -> Double {
        phase = wrapped(phase + increment)
        return depth * abs(phase)
    }
}

/// Advance the shared pole once, then process one or both channels. Wet signal only.
struct GSPhaser {
    private struct Channel {
        var dc = GSFirstOrder()
        var sections = SIMD8<Double>.zero
        var history = [Double]()

        mutating func process(_ x: Double, _ a: Double, _ resonance: Double, _ fraction: Double) -> Double {
            // Feedback is one 32 kHz sample old, interpolated at fractional host delays.
            let i = history.count - 2
            let feedback = history[i] + (history[i + 1] - history[i]) * fraction
            var y = dc.process(x + resonance * feedback)
            for k in 0..<8 {
                let out = a * y + sections[k]
                sections[k] = y - a * out
                y = out
            }
            for k in (1..<history.count).reversed() { history[k] = history[k - 1] }
            history[0] = y
            return y
        }
    }

    private var channels = InlineArray<2, Channel>(repeating: Channel())
    private var lfo = SweepLFO()
    private var sampleRate = 48_000.0, scale = 1.0, fraction = 0.0
    private var pole = 0.0, resonance = 0.0, coefficient = 0.0

    mutating func configure(sampleRate: Double) {
        self.sampleRate = sampleRate
        scale = 32_000 / sampleRate
        let delay = max(1, sampleRate / 32_000)
        fraction = delay - floor(delay)
        for i in channels.indices {
            channels[i].dc.highPass(sweepWarp(19.88, sampleRate))
            channels[i].history = .init(repeating: 0, count: Int(delay) + 1)
        }
        clear()
    }

    mutating func clear() {
        lfo.phase = 0
        for i in channels.indices {
            channels[i].dc.clear()
            channels[i].sections = .zero
            for j in channels[i].history.indices { channels[i].history[j] = 0 }
        }
    }

    mutating func set(manual: Int, rate: Double, depth: Int, resonance: Int) {
        pole = 0.45 * Double(Self.poles[manual]) / 8192
        lfo.set(rate, depth, sampleRate)
        lfo.depth *= 0.9 * Double(Self.sweeps[min(manual, 58)]) / 128
        self.resonance = GSInsertGain.resonanceGain(resonance)
    }

    mutating func step() {
        let distance = 1 - (pole + lfo.next())
        let t = distance / (2 - distance) * scale
        coefficient = (t - 1) / (1 + t)
    }

    mutating func process(_ channel: Int, _ x: Double) -> Double {
        channels[channel].process(x, coefficient, resonance, fraction)
    }

    // Hardware manual pole and maximum sweep curves (not linear controls).
    private static let poles: InlineArray<128, Int16> = [
        14842, 14696, 14551, 14407, 14265, 14124, 13985, 13846, 13709, 13573, 13439, 13305, 13173, 13042, 12912, 12783,
        12656, 12529, 12404, 12279, 12156, 11912, 11673, 11438, 11206, 10978, 10754, 10534, 10317, 10103, 9893, 9686,
        9483, 9282, 9084, 8890, 8698, 8509, 8323, 8140, 7959, 7781, 7606, 7433, 7262, 7094, 6928, 6764,
        6603, 6444, 6286, 6131, 5978, 5828, 5679, 5532, 4824, 4159, 3534, 2943, 2386, 1858, 1357, 882,
        430, 0, -410, -802, -1177, -1536, -1880, -2210, -2526, -2831, -3124, -3406, -3678, -3941, -4194, -4439,
        -4676, -4905, -5127, -5342, -5550, -5753, -5949, -6140, -6326, -6506, -6682, -6853, -7020, -7183, -7341, -7496,
        -7647, -7795, -7939, -8080, -8218, -8353, -8486, -8615, -8742, -8866, -8988, -9108, -9225, -9340, -9453, -9564,
        -9674, -9781, -9887, -9990, -10093, -10193, -10292, -10390, -10486, -10581, -10674, -10766, -10857, -10947, -10947, -10947,
    ]
    private static let sweeps: InlineArray<59, UInt8> = [
        16, 17, 19, 20, 22, 23, 25, 26, 28, 29, 30, 32, 33, 34, 36, 37,
        38, 40, 41, 42, 44, 47, 49, 51, 53, 55, 57, 60, 62, 64, 66, 69,
        71, 73, 75, 77, 79, 81, 83, 85, 87, 89, 91, 92, 94, 96, 97, 99,
        101, 102, 103, 104, 106, 107, 108, 110, 118, 123, 127,
    ]
}

/// Auto Wah's state-variable filter. Multis without Sens pass nil to disable the follower.
struct GSWah {
    private var filter = GSSection(), side1 = GSFirstOrder(), side2 = GSFirstOrder()
    private var lfo = SweepLFO()
    private var sampleRate = 48_000.0, attack = 0.0, seed = 0.0, release = 0.0, smoothing = 0.0
    private var bandPass = false, up = true, sensitivity: Double?
    private var peak = 0.0, manual = 0.0, envelope = 0.0, coefficient = 0.0

    mutating func configure(sampleRate: Double) {
        self.sampleRate = sampleRate
        let w = sweepWarp(32_000 / .pi * atan(75.0 / 181), sampleRate)
        side1.analog(182.0 / 181, 0, w)
        side2.analog(182.0 / 181, 0, w)
        let scale = 32_000 / sampleRate
        let rise = 1.03662109375
        attack = pow(rise, scale)
        seed = (attack - 1) / 4_194_304 / (rise - 1)
        release = pow(1 - 1.0 / 2048, scale)
        smoothing = 1 - pow(255.0 / 256, scale)
        clear()
    }

    mutating func clear() {
        filter.clear(); side1.clear(); side2.clear()
        lfo.phase = 0; envelope = 0; coefficient = 0
    }

    mutating func set(bandPass: Bool, sensitivity: Int?, manual: Int, peak: Int, rate: Double, depth: Int, up: Bool) {
        self.bandPass = bandPass
        self.sensitivity = sensitivity.map { 4 * GSInsertGain.levelGain($0) }
        self.manual = GSInsertGain.levelGain(manual)
        self.peak = bandPass ? 4 * pow(40, -Double(peak) / 127) : pow(25, -Double(peak) / 127)
        lfo.set(rate, depth, sampleRate)
        self.up = up
    }

    mutating func process(_ x: Double) -> Double {
        var swing = lfo.next()
        if let sensitivity {
            let input = abs(side2.process(side1.process(x)) * (127.0 / 32) * sensitivity)
            envelope = min(1, input >= 0.1 * envelope ? envelope * attack + seed : envelope * release)
            swing += envelope < 0.1 ? 4.9609375 * envelope : 0.5555419921875 * envelope + 0.4444580078125
        }
        let w = max(0, min(1, up ? manual - 0.1 + (127.0 / 128) * swing : manual + 0.1 - swing))
        let target = Double.pi * ((127.0 / 128) * w < 0.5 ? 3 * w / 32 + 1.0 / 64 : 3 * w / 8 - 1.0 / 8)
        coefficient += smoothing * (target - coefficient)
        design(coefficient)
        return filter.process(x)
    }

    /// Map the smoothed 32 kHz Chamberlin filter to the host rate. Band-pass mode
    /// preserves both edges in Hz; low-pass mode preserves the pole frequency.
    private mutating func design(_ f: Double) {
        let s1 = min(bandPass ? peak * max(0.1, min(0.4, f)) : 1, 1.95, 2 - f)
        let fd = f * s1 * (bandPass ? 1 : peak)
        let s2 = 4 - 2 * fd - f * f
        let w = f / sqrt(s2)
        if bandPass {
            let width = 2 * fd / s2
            var low = sqrt(w * w + 0.25 * width * width) - 0.5 * width
            var high = low + width
            if sampleRate != 32_000 {
                let lowHz = 32_000 / .pi * atan(low), highHz = 32_000 / .pi * atan(high)
                low = sweepWarp(lowHz, sampleRate)
                high = max(sweepWarp(highHz, sampleRate), low * highHz / lowHz)
            }
            let band = high - low
            filter.analog(0, (127.0 / 64) * band, 0, 1, band, low * high)
        } else {
            let l = sampleRate == 32_000 ? 1 : w / sweepWarp(32_000 / .pi * atan(w), sampleRate)
            let n = (127.0 / 128) * 0.5 * f * f
            filter.analog(0, n * l, n, s2 * l * l, 2 * fd * l, f * f)
        }
    }
}

/// The moving and fixed taps already include the right microphone's one-tick lag.
struct GSRotary {
    private struct Rotor {
        var line = GSGridLine()
        var movingL = GSGrid(), movingR = GSGrid(), fixedL = GSGrid(), fixedR = GSGrid()
        var target = 0.0, speed = 0.0, phase = 0.0, ramp = 0.0, gain = 0.0

        mutating func clear() {
            phase = 0; line.frame = 0
            movingL = GSGrid(); movingR = GSGrid(); fixedL = GSGrid(); fixedR = GSGrid()
        }

        mutating func set(_ hz: Double, _ accel: Int, _ level: Int, _ sampleRate: Double) {
            let words = SIMD16<Double>(1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 12, 16, 32, 64, 128, 255)
            let seconds = 8.192 / words[accel >> 3]
            ramp = 1 - pow(1 - 1 / (32_000 * seconds), 32_000 / sampleRate)
            target = hz
            gain = GSInsertGain.levelGain(level)
        }

        mutating func advance(_ x: Double, _ sampleRate: Double) {
            line.write(gain * x)
            speed += ramp * (target - speed)
            phase = wrapped(phase + 2 * speed / sampleRate)
        }

        var lagged: Double { wrapped(phase - speed / 16_000) }
    }

    private var sampleRate = 48_000.0, step = 1.5
    private var horn = Rotor(), drum = Rotor()
    private var dc = GSFirstOrder(), hornFilter = GSSection(), drumFilter = GSFirstOrder()
    private var depth = 0.0, rest = 1.0

    mutating func configure(sampleRate: Double) {
        self.sampleRate = sampleRate
        step = sampleRate / 32_000
        horn.line.configure(rate: sampleRate, seconds: 903.0 / 32_000)
        drum.line.configure(rate: sampleRate, seconds: 1190.0 / 32_000)
        dc.highPass(sweepWarp(19.88, sampleRate))
        // Inverse bilinear transform of the measured 32 kHz crossover coefficients.
        let a1 = 1.7796630859375, a2 = -0.92626953125
        let d2 = 1 + a1 - a2, d1 = 2 + 2 * a2, d0 = 1 - a1 - a2
        let w = sweepWarp(32_000 / .pi * atan(sqrt(d0 / d2)), sampleRate)
        hornFilter.design(w, sqrt(d0 * d2) / d1, 4 * 0.926483154296875 / d2, 0, 0)
        let pole = 0.66815185546875
        drumFilter.lowPass(sweepWarp(32_000 / .pi * atan((1 - pole) / (1 + pole)), sampleRate))
        clear()
    }

    mutating func clear() {
        dc.clear(); hornFilter.clear(); drumFilter.clear()
        horn.clear(); drum.clear()
    }

    mutating func set(hornRate: Double, drumRate: Double, hornAccel: Int, drumAccel: Int,
                      hornLevel: Int, drumLevel: Int, separation: Int) {
        horn.set(hornRate, hornAccel, hornLevel, sampleRate)
        drum.set(drumRate, drumAccel, drumLevel, sampleRate)
        depth = GSInsertGain.levelGain(separation)
        rest = floor((127 - 128 * depth) / 2) / 64
    }

    /// Jump to the selected rates on patch selection; live speed edits ramp instead.
    mutating func settle() {
        horn.speed = horn.target
        drum.speed = drum.target
    }

    mutating func process(_ x: Double) -> (left: Double, right: Double) {
        let u = 0.5 * dc.process(x)
        horn.advance(hornFilter.process(u), sampleRate)
        drum.advance(drumFilter.process(u), sampleRate)
        let h = horn.phase, p = horn.lagged, later = wrapped(p + 1)
        let micL = (rest + depth * abs(wrapped(h + 0.5))) * 0.5 *
            (horn.movingL.read(horn.line, position: 33.25 * (h * h), step: step) +
             horn.fixedL.read(horn.line, position: 123, step: step))
        let micR = (rest + depth * (1 - abs(wrapped(p + 0.5)))) * 0.5 *
            (horn.movingR.read(horn.line, position: 1 + 33.25 * (later * later), step: step) +
             horn.fixedR.read(horn.line, position: 902, step: step))
        let drumL = drum.movingL.read(drum.line, position: 20 * abs(drum.phase), step: step)
        let drumR = drum.movingR.read(drum.line, position: 1 + 20 * abs(drum.lagged), step: step)
        let l = (127.0 / 32) * micL - drum.fixedL.read(drum.line, position: 328, step: step) - 1.5 * drumL
        let r = (127.0 / 32) * micR - drum.fixedR.read(drum.line, position: 1189, step: step) - 1.5 * drumR
        return (l, r)
    }
}
