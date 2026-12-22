// SPDX-License-Identifier: Apache-2.0
// Copyright © 2026 Spessasus
// Swift adaptation of spessasus/spessasynth_core 4a6935c3, gs/implementation/dsp/
// effects/{guitar_multi,guitar_multis,clean_guitar_multi,bass_multi} and
// blocks/bass_amp_simulator. Share the preallocated stages across all six programs.

import Foundation

/// GS 04 00–05: Guitar Multi 1–3, Clean Guitar Multi 1–2 and Bass Multi.
final class GSInsertGuitar {
    private var type: UInt16 = 0x0400
    private var hasDrive: Bool { type <= 0x0402 || type == 0x0405 }
    private var p = InlineArray<20, Int>(repeating: 0)
    private var rate = 48_000.0, gain = 0.0
    private var inputLag = GSOutputLag(), outputLag = GSOutputLag()
    private let compressor = GSDynamics(), drive = GSDrive()
    private var dc = GSFirstOrder(), wah = GSWah(), bassAmp = BassAmp()
    private var eq = GSMultiEQ(), modulation = GSMultiModulation(), delay = GSMultiDelay()

    func configure(sampleRate: Double) {
        rate = sampleRate
        compressor.configure(sampleRate: rate)
        drive.configure(sampleRate: rate)
        inputLag = GSOutputLag(delay: rate / 32_000)
        outputLag = GSOutputLag(delay: rate / 32_000)
        dc.highPass(tan(.pi * 19.88 / rate))
        wah.configure(sampleRate: rate)
        eq.configure(sampleRate: rate)
        modulation.configure(sampleRate: rate)
        delay.configure(sampleRate: rate)
        setType(type)
    }

    func reset() {
        inputLag.clear(); outputLag.clear()
        compressor.reset(); drive.reset(); bassAmp.clear()
        dc.clear(); wah.clear(); eq.clear(); modulation.clear(); delay.clear()
    }

    func setType(_ type: UInt16) {
        switch type {
        case 0x0400: p = [100, 80, 100, 1, 0, 80, 0, 1, 69, 74, 1, 0, 8, 30, 102, 40, 60, 34, 15, 110]
        case 0x0401: p = [70, 127, 90, 1, 0, 80, 2, 1, 1, 76, 56, 2, 69, 54, 0, 8, 96, 102, 0, 80]
        case 0x0402: p = [1, 60, 10, 1, 1, 80, 2, 1, 64, 64, 1, 0, 8, 0, 89, 50, 32, 64, 30, 88]
        case 0x0403: p = [50, 127, 75, 1, 76, 0, 2, 69, 52, 0, 8, 40, 79, 100, 24, 40, 127, 30, 0, 95]
        case 0x0404: p = [1, 55, 40, 29, 80, 1, 76, 72, 0, 64, 64, 0, 8, 20, 102, 100, 6, 15, 80, 76]
        case 0x0405: p = [72, 100, 75, 1, 0, 48, 0, 0, 1, 66, 72, 1, 68, 64, 0, 5, 20, 102, 64, 76]
        default: return
        }
        self.type = type
        drive.resetMultiSections()
        if type == 0x0405 { modulation.setHighPass(202.88, 252.0 / 251) }
        else { modulation.setHighPass(0, 1) }
        update()
        reset()
    }

    func setParameter(_ index: Int, value: UInt8) {
        guard p.indices.contains(index), value <= 127 else { return }
        // Out-of-range switches, amp models and Q indices leave the old setting intact.
        let limit: UInt8 = switch (type, index) {
        case (0x0400...0x0402, 6): 3
        case (0x0405, 6): 2
        case (0x0401, 11), (0x0405, 11), (0x0403, 6), (0x0404, 8): 4
        case (0x0400...0x0403, 3), (0x0405, 3), (0x0402, 0), (0x0404, 0), (0x0404, 5),
             (0x0400...0x0402, 4), (0x0400...0x0402, 7), (0x0405, 4), (0x0405, 7),
             (0x0400, 10...11), (0x0402, 10...11), (0x0401, 8), (0x0405, 8),
             (0x0401, 14), (0x0405, 14), (0x0403, 9), (0x0404, 11): 1
        default: 127
        }
        guard value <= limit else { return }
        p[index] = Int(value)
        update()
    }

    private func update() {
        let cleanWah = type == 0x0404
        if type == 0x0402 || cleanWah {
            wah.set(bandPass: p[0] == 1, sensitivity: nil, manual: p[1], peak: p[2],
                    rate: cleanWah ? GSInsertGain.rate1(p[3]) : 0, depth: cleanWah ? p[4] : 0, up: true)
        } else {
            compressor.setMultiCompressor(attack: UInt8(p[0]), sustain: UInt8(p[1]), level: UInt8(p[2]), bass: type == 0x0405)
        }
        if hasDrive {
            if type == 0x0405 {
                drive.setPreset(p[4] == 1 ? .bassDistortion : .bassOverdrive)
                bassAmp.set(p[6], rate: rate)
            } else {
                drive.setPreset(p[4] == 1 ? .highPassDistortion : .overdrive)
                drive.setAmp(p[6])
            }
            drive.setDrive(p[5])
        }
        // All programs use the same five modulation parameters, at different offsets.
        let mod: Int
        switch type {
        case 0x0400, 0x0402:
            eq.setShelves(p[8], p[9]); eq.setMid(0, 0, 64)
            mod = 11
        case 0x0401, 0x0405:
            eq.setShelves(p[9], p[13]); eq.setMid(p[10], p[11], p[12])
            mod = 14
        case 0x0403:
            eq.setShelves(p[4], p[8]); eq.setMid(p[5], p[6], p[7])
            mod = 9
        default: // Clean Guitar Multi 2
            eq.setShelves(p[6], p[10]); eq.setMid(p[7], p[8], p[9])
            mod = 11
        }
        modulation.update(p[mod] == 1, p[mod + 1], p[mod + 2], p[mod + 3], p[mod + 4])
        if type == 0x0403 { delay.update(p[14], p[15], p[17], p[16]) }
        else if type != 0x0401 && type != 0x0405 { delay.update(p[16], p[17], p[18]) }
        let output = cleanWah ? GSInsertGain.stageGain : GSInsertGain.stageGain / (127.0 / 256)
        gain = GSInsertGain.levelGain(p[19]) * output
    }

    func process(left: Float, right: Float) -> (left: Float, right: Float) {
        let cleanWah = type == 0x0404
        let mono = 0.5 * (inputLag.process(Double(left)) + Double(right))
        var x = mono * (cleanWah ? 127.0 / 128 : 127.0 / 256 * 127 / 128)
        // Bypassed stages still run so that live switches retain filter and detector history.
        if type == 0x0402 || cleanWah {
            let filtered = wah.process(cleanWah ? dc.process(x) : x)
            if p[cleanWah ? 5 : 3] == 1 { x = filtered * (127.0 / 32 * 127 / 128) }
        } else {
            let compressed = compressor.processMono(x)
            if p[3] == 1 { x = compressed }
        }
        // Only Guitar 2 and Bass put a three-band EQ after the amp and omit delay.
        let postEQ = type == 0x0401 || type == 0x0405
        if hasDrive {
            var driven = drive.processDrive(x * (128.0 / 127)) * (127.0 / 128)
            if !postEQ { driven = eq.process(driven) }
            let amp = type == 0x0405 ? bassAmp.process(driven) : drive.processAmp(driven)
            if p[7] == 1 { driven = amp }
            // The bypass also skips the two-band EQ, but not the three-band EQ.
            let bypass = drive.blockedInput * (postEQ ? 127.0 / 128 : 1)
            x = p[postEQ ? 8 : 10] == 1 ? driven : bypass
            if postEQ { x = eq.process(x) }
            if type != 0x0405 { x *= GSInsertGain.panLeft(64) }
        } else {
            x = eq.process(x)
        }
        var y = modulation.process(x)
        if !postEQ { y = delay.process(y.left, y.right) }
        return (Float(y.left * gain), Float(outputLag.process(y.right * gain)))
    }

    private struct BassAmp {
        private var high = GSFirstOrder(), resonance = GSSection(), low = GSSection()
        private var gain = 0.0

        mutating func clear() { high.clear(); resonance.clear(); low.clear() }

        mutating func set(_ model: Int, rate: Double) {
            func warp(_ hz: Double) -> Double { tan(.pi * min(hz, rate * 0.49) / rate) }
            switch model {
            case 0:
                high.analog(0.99608, 0, warp(39.945))
                resonance.chamberlin(162.43, 4, high: true, warp: warp)
                low.chamberlin(2000, 4, high: false, warp: warp)
                gain = 0.5 * (127.0 / 128) * 0.9375
            case 1:
                high.highPass(warp(80.2))
                resonance.bypass()
                low.chamberlin(2000, 8, high: false, warp: warp)
                gain = 0.25 * (127.0 / 128) * 2.5
            default:
                high.bypass()
                resonance.chamberlin(39.945, 4, high: true, warp: warp)
                low.chamberlin(4000, 4, high: false, warp: warp)
                gain = (127.0 / 128) * 0.5 * (127.0 / 128) * 1.875
            }
        }

        mutating func process(_ x: Double) -> Double {
            gain * low.process(resonance.process(high.process(x)))
        }
    }
}
