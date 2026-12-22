// SPDX-License-Identifier: Apache-2.0
// Copyright © 2026 Spessasus
// Swift adaptation of SpessaSynth Core 4a6935c3, gs/implementation/dsp/effects/
// {parallel_combination,parallel_combinations,parallel_effect,parallel_stage,rotary_multi}.ts.
// One preallocated set of stages, with separate patch selection and history reset.

/// Rotary Multi (03 00) and the six drive/phaser parallel combinations (11 03–11 08).
final class GSInsertParallel {
    private static let stageInput = 127.0 / 256
    private static let full = 127.0 / 128
    private var type: UInt16 = 0x0300
    private var p = InlineArray<20, Int>(repeating: 0)
    private let drive = GSDrive(), secondDrive = GSDrive()
    private var phaser = GSPhaser(), wah = GSWah(), rotary = GSRotary(), eq = GSMultiEQ()
    private var firstL = GSOutputLag(), firstR = GSOutputLag(), secondR = GSOutputLag()
    private var firstGain = SIMD2<Double>.zero, secondGain = SIMD2<Double>.zero
    private var phaserMix = 0.0, rotaryGain = 0.0

    func configure(sampleRate: Double) {
        precondition(sampleRate.isFinite && sampleRate > 0)
        let tick = sampleRate / 32_000
        firstL = GSOutputLag(delay: tick)
        firstR = GSOutputLag(delay: 2 * tick)
        secondR = GSOutputLag(delay: tick)
        drive.configure(sampleRate: sampleRate)
        secondDrive.configure(sampleRate: sampleRate)
        phaser.configure(sampleRate: sampleRate)
        wah.configure(sampleRate: sampleRate)
        rotary.configure(sampleRate: sampleRate)
        eq.configure(sampleRate: sampleRate)
        setType(type)
    }

    func reset() {
        firstL.clear(); firstR.clear(); secondR.clear()
        drive.reset(); secondDrive.reset()
        phaser.clear(); wah.clear(); eq.clear()
        rotary.clear(); rotary.settle()
    }

    func setType(_ type: UInt16) {
        switch type {
        case 0x0300: p = [13, 1, 64, 72, 0, 64, 64, 6, 113, 24, 127, 17, 120, 88, 64, 96, 0, 0, 0, 96]
        case 0x1103: p = [0, 48, 1, 1, 0, 1, 76, 3, 1, 0, 0, 0, 0, 0, 0, 0, 96, 127, 84, 127]
        case 0x1104: p = [0, 48, 1, 1, 0, 6, 113, 24, 127, 17, 120, 88, 64, 96, 0, 0, 96, 127, 127, 127]
        case 0x1105: p = [0, 48, 1, 1, 0, 36, 16, 64, 16, 127, 0, 0, 0, 0, 0, 0, 96, 127, 127, 127]
        case 0x1106: p = [0, 48, 1, 1, 0, 1, 0, 68, 62, 40, 72, 1, 0, 0, 0, 0, 96, 127, 127, 127]
        case 0x1107: p = [36, 16, 64, 16, 127, 6, 113, 24, 127, 17, 120, 88, 64, 96, 0, 0, 127, 127, 127, 127]
        case 0x1108: p = [36, 16, 64, 16, 127, 1, 0, 68, 62, 40, 72, 1, 0, 0, 0, 0, 127, 127, 127, 127]
        default: return
        }
        self.type = type
        drive.resetMultiSections(); secondDrive.resetMultiSections()
        update()
        reset()
    }

    func setParameter(_ index: Int, value: UInt8) {
        guard p.indices.contains(index), value <= 127 else { return }
        let limit: UInt8 = switch (type, index) {
        case (0x0300, 1), (0x1103...0x1106, 0), (0x1103...0x1106, 3),
             (0x1103, 5), (0x1103, 8), (0x1106, 5), (0x1106, 11), (0x1108, 5), (0x1108, 11): 1
        case (0x1103...0x1106, 2), (0x1103, 7): 3
        case (0x0300, 4): 4
        default: 127
        }
        guard value <= limit else { return }
        p[index] = Int(value)
        update()
    }

    private func setDrive(_ stage: GSDrive, _ base: Int) {
        stage.setPreset(p[base] == 1 ? .highPassDistortion : .overdrive)
        stage.setDrive(p[base + 1])
        stage.setAmp(p[base + 2])
    }

    private func setPhaser(_ base: Int) {
        phaser.set(manual: p[base], rate: GSInsertGain.rate1(p[base + 1]),
                   depth: p[base + 2], resonance: p[base + 3])
        phaserMix = GSInsertGain.levelGain(p[base + 4])
    }

    private func setRotary(_ base: Int) {
        let speed = p[base + 9] >= 64 ? 1 : 0
        rotary.set(hornRate: GSInsertGain.rate1(p[base + 4 + speed]), drumRate: GSInsertGain.rate1(p[base + speed]),
                   hornAccel: p[base + 6], drumAccel: p[base + 2], hornLevel: p[base + 7],
                   drumLevel: p[base + 3], separation: p[base + 8])
    }

    private func gains(_ base: Int, _ level: Double) -> SIMD2<Double> {
        SIMD2(GSInsertGain.panLeft(p[base]), GSInsertGain.panRight(p[base])) * GSInsertGain.levelGain(p[base + 1]) * level
    }

    private func update() {
        let level = GSInsertGain.levelGain(p[19]) * (GSInsertGain.stageGain / Self.stageInput)
        if type == 0x0300 {
            drive.setPreset(.rotary)
            drive.setDrive(p[0])
            eq.setShelves(p[2], p[6])
            eq.setMid(p[3], p[4], p[5])
            setRotary(7)
            rotaryGain = level
            return
        }
        if type >= 0x1107 { setPhaser(0) } else { setDrive(drive, 0) }
        switch type {
        case 0x1103: setDrive(secondDrive, 5)
        case 0x1104, 0x1107: setRotary(5)
        case 0x1105: setPhaser(5)
        default:
            wah.set(bandPass: p[5] == 1, sensitivity: p[6], manual: p[7], peak: p[8],
                    rate: GSInsertGain.rate1(p[9]), depth: p[10], up: p[11] == 1)
        }
        firstGain = gains(15, level)
        // OD / Wah attenuates after the filter; PH / Wah attenuates its input instead.
        secondGain = gains(17, type == 0x1106 ? level * Self.full : level)
    }

    private func driven(_ stage: GSDrive, _ x: Double, ampOn: Bool) -> Double {
        let y = stage.processDrive(x)
        let amp = stage.processAmp(y) // Keep the cabinet history live even in bypass.
        return ampOn ? amp : y
    }

    private func phased(_ x: Double) -> Double {
        phaser.step()
        return x + phaserMix * phaser.process(0, x)
    }

    func process(left: Float, right: Float) -> (left: Float, right: Float) {
        if type == 0x0300 {
            let mono = 0.5 * (firstL.process(Double(left)) + Double(right))
            let y = drive.processDrive(mono * (Self.stageInput * Self.full))
            let tone = eq.process(p[1] == 1 ? y : drive.blockedInput)
            let out = rotary.process(2 * Self.full * tone) // Undo the rotary's input halving.
            return (Float(out.left * rotaryGain), Float(out.right * rotaryGain))
        }

        let l = Double(left) * Self.stageInput, r = Double(right) * Self.stageInput
        let first = type >= 0x1107 ? phased(l * Self.full) : driven(drive, l, ampOn: p[3] == 1)
        // The left input and the right output each lag one 32 kHz tick. Rotary
        // already includes the right microphone's lag in its own delay taps.
        let a = SIMD2(firstL.process(first), firstR.process(first)) * firstGain
        let b: SIMD2<Double>
        if type == 0x1104 || type == 0x1107 {
            let out = rotary.process(r)
            b = SIMD2(out.left, out.right)
        } else {
            let second: Double = switch type {
            case 0x1103: driven(secondDrive, r, ampOn: p[8] == 1)
            case 0x1105: phased(r)
            default: 4 * wah.process(type == 0x1108 ? r * Self.full : r)
            }
            b = SIMD2(second, secondR.process(second))
        }
        let out = a + secondGain * b
        return (Float(out.x), Float(out.y))
    }
}
