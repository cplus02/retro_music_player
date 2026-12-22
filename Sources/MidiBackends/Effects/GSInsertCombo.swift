// SPDX-License-Identifier: Apache-2.0
// Copyright © 2026 Spessasus
// Swift port of spessasus/spessasynth_core 4a6935c3, gs/implementation/dsp/effects/
// {combination_stage,drive_combination,enhancer_combination,modulation_series,
// modulation_parallel,parallel_effect}.ts and their presets. Two preallocated
// mono lines replace the per-program blocks; reset retains the current patch.

import Foundation

/// GS 02 00–0B (series) and 11 00–02 (parallel).
final class GSInsertCombo {
    private var type: UInt16 = 0x0200
    private var p = InlineArray<20, Int>(repeating: 0)
    private let drive = GSDrive()
    private var enhancerL = GSInsertFilter.Channel(), enhancerR = GSInsertFilter.Channel()
    private var first = CombinationStage(), second = CombinationStage()
    private var firstLag = GSOutputLag(), secondLag = GSOutputLag(), doubleLag = GSOutputLag()
    private var output = GSStereoOutput()
    private var firstDry = 0.0, firstWet = 0.0, secondDry = 0.0, secondWet = 0.0
    private var firstPan = SIMD2<Double>.zero, secondPan = SIMD2<Double>.zero
    private var lineGain = 0.0, enhance = 0.0

    private static let lineInput = 127.0 / 128
    private static let stageMix = 127.0 / 256

    func configure(sampleRate: Double) {
        drive.configure(sampleRate: sampleRate)
        enhancerL.configure(sampleRate); enhancerR.configure(sampleRate)
        first.configure(sampleRate, seconds: 0.114)
        second.configure(sampleRate, seconds: 0.501)
        firstLag = GSOutputLag(delay: sampleRate / 32_000)
        secondLag = GSOutputLag(delay: sampleRate / 32_000)
        doubleLag = GSOutputLag(delay: 2 * sampleRate / 32_000)
        output.configure(sampleRate: sampleRate)
        setType(0x0200)
    }

    func reset() {
        drive.reset()
        enhancerL.clear(); enhancerR.clear()
        first.clear(); second.clear()
        firstLag.clear(); secondLag.clear(); doubleLag.clear()
        output.clear()
        update()
    }

    func setType(_ type: UInt16) {
        switch type {
        case 0x0200: p = [48, 64, 1, 0, 0, 10, 8, 72, 0, 64, 0, 0, 0, 0, 0, 0, 64, 64, 0, 80]
        case 0x0201: p = [48, 64, 1, 0, 0, 16, 11, 40, 104, 32, 0, 0, 0, 0, 0, 0, 64, 64, 0, 80]
        case 0x0202: p = [48, 64, 1, 0, 0, 111, 80, 127, 0, 48, 0, 0, 0, 0, 0, 0, 64, 64, 0, 80]
        case 0x0203: p = [48, 64, 1, 0, 0, 10, 8, 72, 0, 64, 0, 0, 0, 0, 0, 0, 64, 64, 0, 72]
        case 0x0204: p = [48, 64, 1, 0, 0, 11, 11, 24, 104, 32, 0, 0, 0, 0, 0, 0, 64, 64, 0, 72]
        case 0x0205: p = [48, 64, 1, 0, 0, 111, 80, 127, 0, 48, 0, 0, 0, 0, 0, 0, 64, 64, 0, 72]
        case 0x0206: p = [64, 127, 0, 0, 0, 64, 8, 101, 0, 64, 0, 0, 0, 0, 0, 0, 64, 64, 0, 80]
        case 0x0207: p = [64, 127, 0, 0, 0, 16, 11, 24, 104, 48, 0, 0, 0, 0, 0, 0, 64, 64, 0, 96]
        case 0x0208: p = [64, 127, 0, 0, 0, 111, 80, 127, 0, 48, 0, 0, 0, 0, 0, 0, 64, 64, 0, 88]
        case 0x0209: p = [10, 9, 120, 0, 64, 111, 80, 127, 0, 48, 0, 0, 0, 0, 0, 0, 64, 64, 0, 127]
        case 0x020a: p = [16, 11, 24, 104, 64, 111, 80, 127, 0, 48, 0, 0, 0, 0, 0, 0, 64, 64, 0, 127]
        case 0x020b: p = [10, 8, 120, 0, 64, 16, 11, 24, 104, 64, 0, 0, 0, 0, 0, 0, 64, 64, 0, 112]
        case 0x1100: p = [10, 8, 120, 0, 64, 111, 80, 127, 0, 40, 0, 0, 0, 0, 0, 0, 127, 127, 127, 96]
        case 0x1101: p = [16, 11, 24, 104, 64, 111, 80, 127, 0, 48, 0, 0, 0, 0, 0, 0, 127, 127, 127, 96]
        case 0x1102: p = [16, 8, 120, 0, 64, 16, 11, 24, 104, 64, 0, 0, 0, 0, 0, 0, 127, 127, 127, 88]
        default: return
        }
        self.type = type
        drive.resetMultiSections()
        reset()
    }

    func setParameter(_ index: Int, value: UInt8) {
        guard p.indices.contains(index), value <= 127 else { return }
        if type <= 0x0205 && ((index == 2 && value > 3) || (index == 3 && value > 1)) { return }
        p[index] = Int(value)
        update()
    }

    private func update() {
        let parallel = type >= 0x1100
        var gain = GSInsertGain.levelGain(p[19]) * GSInsertGain.stageGain
        if type <= 0x0205 {
            drive.setPreset(type <= 0x0202 ? .overdrive : .highPassDistortion)
            drive.setDrive(p[0]); drive.setAmp(p[2])
            firstPan = SIMD2(GSInsertGain.panLeft(p[1]), GSInsertGain.panRight(p[1]))
            lineGain = (firstPan.x + firstPan.y) * 0.5 * Self.lineInput
            gain /= Self.stageMix
        } else if type <= 0x0208 {
            enhance = Double(max(p[0], 1)) / 16 * GSInsertGain.levelGain(p[1])
        } else {
            first.setModulation(flanger: type == 0x020a || type == 0x1101, skew: parallel ? 0 : -1,
                                paired: parallel, pre: p[0], speed: p[1], depth: p[2], feedback: p[3])
            firstDry = GSInsertGain.balanceDry(p[4]); firstWet = GSInsertGain.balanceWet(p[4])
        }

        let skew: Double = parallel ? 1 : (type <= 0x0205 ? 0 : -1)
        switch type {
        case 0x0202, 0x0205, 0x0208, 0x0209, 0x020a, 0x1100, 0x1101:
            second.setDelay(skew: skew, time: p[5], feedback: p[6], damp: p[7])
        default:
            let chorus = type == 0x0200 || type == 0x0203 || type == 0x0206
            second.setModulation(flanger: !chorus, skew: skew, paired: parallel,
                                 pre: p[5], speed: p[6], depth: p[7], feedback: p[8])
        }
        if parallel {
            firstPan = SIMD2(GSInsertGain.panLeft(p[15]), GSInsertGain.panRight(p[15])) * GSInsertGain.levelGain(p[16]) * gain
            secondPan = SIMD2(GSInsertGain.panLeft(p[17]), GSInsertGain.panRight(p[17])) * GSInsertGain.levelGain(p[18]) * gain
            secondDry = GSInsertGain.balanceDry(p[9]); secondWet = GSInsertGain.balanceWet(p[9])
        } else {
            output.set(balance: p[9], low: p[16], high: p[17], gain: gain)
        }
    }

    func process(left: Float, right: Float) -> (left: Float, right: Float) {
        let l = Double(left), r = Double(right)
        if type >= 0x1100 {
            // The first output is one tick late on the left and two on the right.
            // The second wet path already includes its right tick in the line read.
            let a = first.process(l * Self.lineInput), b = second.process(r * Self.lineInput)
            let x = firstDry * l + firstWet * a.x, y = secondDry * r
            return (Float(firstPan.x * firstLag.process(x) + secondPan.x * (y + secondWet * b.x)),
                    Float(firstPan.y * doubleLag.process(x) + secondPan.y * (secondLag.process(y) + secondWet * b.y)))
        }
        if type <= 0x0205 {
            let mono = 0.5 * (firstLag.process(l) + r)
            let driven = drive.processDrive(mono * (Self.stageMix * Self.lineInput))
            let amp = drive.processAmp(driven) // Keep the cabinet running even in bypass.
            let x = p[3] == 1 ? amp : driven
            let wet = second.process(x * lineGain)
            let y = output.process(firstPan.x * x, wet.x, firstPan.y * x, wet.y)
            return (Float(y.left), Float(secondLag.process(y.right)))
        }
        let dryL: Double, dryR: Double
        if type <= 0x0208 {
            // Only EH → Delay boosts the right side; the other two still DC-block it.
            dryL = enhancerL.enhance(l * Self.lineInput, enhance)
            dryR = enhancerR.enhance(r * Self.lineInput, type == 0x0208 ? enhance : 0)
        } else {
            let a = first.process(0.5 * (firstLag.process(l) + r) * Self.stageMix)
            dryL = firstDry * l + firstWet * a.x
            dryR = firstDry * r + firstWet * a.y
        }
        let wet = second.process(0.5 * (secondLag.process(dryL) + dryR) * Self.stageMix)
        let y = output.process(dryL, wet.x, dryR, wet.y)
        return (Float(y.left), Float(y.right))
    }
}

/// A mono line with two stereo reads, or opposite-phase pairs in parallel mode.
/// Skew is in 32 kHz ticks: −1 advances the left read, +1 delays the right.
private struct CombinationStage {
    private var line = GSGridLine(), loop = GSFadedGrid()
    private var left = GSFadedGrid(), right = GSFadedGrid(), leftPair = GSFadedGrid(), rightPair = GSFadedGrid()
    private var dc = GSFirstOrder(), loopDamp = GSFirstOrder(), leftDamp = GSFirstOrder(), rightDamp = GSFirstOrder()
    private var step = 1.0, phase = 0.0, increment = 0.0, feedback = 0.0
    private var smooth = SIMD2<Double>.zero
    private var delay = false, flanger = false, paired = false, sharedPair = false

    mutating func configure(_ rate: Double, seconds: Double) {
        step = rate / 32_000
        line.configure(rate: rate, seconds: seconds)
        dc.highPass(tan(.pi * 19.88 / rate))
    }

    mutating func clear() {
        line.frame = 0; phase = 0; smooth = .zero
        dc.clear(); loopDamp.clear(); leftDamp.clear(); rightDamp.clear()
    }

    mutating func setDelay(skew: Double, time: Int, feedback: Int, damp: Int) {
        delay = true
        let base = GSInsertGain.delay3Ticks(time)
        let empty = line.frame == 0
        left.set(base: base + min(0, skew), empty: empty, frame: line.frame)
        right.set(base: base + max(0, skew), empty: empty, frame: line.frame)
        loop.set(base: base, depth: 1, empty: empty, frame: line.frame)
        self.feedback = GSInsertGain.feedbackGain(feedback)
        loopDamp.setDamp(damp, step: step)
        leftDamp.setDamp(damp, step: step); rightDamp.setDamp(damp, step: step)
    }

    mutating func setModulation(flanger: Bool, skew: Double, paired: Bool, pre: Int, speed: Int, depth: Int, feedback: Int) {
        delay = false
        self.flanger = flanger; self.paired = paired; sharedPair = paired && skew == 0
        self.feedback = flanger ? GSInsertGain.feedbackGain(feedback) : 0
        increment = 2 * GSInsertGain.rate1(speed) / (step * 32_000)
        let base = GSInsertGain.preDelay(pre) * 32, swing = GSInsertGain.modulationDepth(depth) * 32
        let empty = line.frame == 0
        left.set(base: base + min(0, skew), depth: swing, empty: empty, frame: line.frame)
        right.set(base: base + max(0, skew), depth: swing, empty: empty, frame: line.frame)
        loop.set(base: base + 1, depth: swing, empty: empty, frame: line.frame)
        if paired {
            leftPair.set(base: base, depth: swing, empty: empty, frame: line.frame)
            rightPair.set(base: base + skew, depth: swing, empty: empty, frame: line.frame)
        }
    }

    mutating func process(_ x: Double) -> SIMD2<Double> {
        if delay {
            let echo = loop.read(line, position: 1, step: step, offset: 1, bandLimited: true)
            line.write(dc.process(x + feedback * loopDamp.process(echo)))
            return SIMD2(leftDamp.process(left.read(line, step: step)), rightDamp.process(right.read(line, step: step)))
        }
        phase += increment
        if phase >= 1 { phase -= 2 }
        let opposite = phase + 1
        smooth += SIMD2(abs(phase), abs(opposite >= 1 ? opposite - 2 : opposite)) - smooth
        let pos = flanger ? smooth * smooth : smooth
        var input = x
        if feedback != 0 {
            input += feedback * loop.read(line, position: pos.x, step: step, offset: 1, bandLimited: true)
        }
        line.write(dc.process(input))
        let l = left.read(line, position: pos.x, step: step)
        if !paired {
            return SIMD2(l, right.read(line, position: flanger ? pos.x : pos.y, step: step))
        }
        let a = 0.5 * (l + leftPair.read(line, position: pos.y, step: step))
        if sharedPair { return SIMD2(repeating: a) }
        let r = right.read(line, position: pos.x, step: step)
        return SIMD2(a, 0.5 * (r + rightPair.read(line, position: pos.y, step: step)))
    }
}
