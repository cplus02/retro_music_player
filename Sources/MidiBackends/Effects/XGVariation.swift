// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation
import MidiCompat

/// One Variation block per port. Yamaha MU1000/2000 Data List pp. 59–69,
/// 73–74, 77–78, 100–101: https://data.yamaha.com/download/files/2073544/
/// The program layouts and routing are XG; the DSP and non-reset patch
/// voicings approximate the MU using the player's existing insertion units.
final class XGVariation {
    private(set) var insertionPart: Int?
    private(set) var active = false
    private(set) var toReverb: Float = 0, toChorus: Float = 0
    /// System wet signal before the return fader and pan, for sends to other buses.
    private(set) var sendOutput = SIMD2<Float>.zero
    private var rate = 0.0, program = 0, variant = 0
    private var dry: Float = 0, wet = SIMD2<Float>.zero
    private var delay = XGVariationDelay()
    private let reverb = GSInsertReverb(), drive = GSDrive(), driveR = GSDrive(), pan = GSTremoloPan()
    private var rotary = GSRotary(), phaser = GSPhaser(), wah = GSWah()
    private var toneL = XGVariationTone(), toneR = XGVariationTone()

    func configure(sampleRate: Double) {
        rate = sampleRate
        delay.configure(sampleRate: rate); reverb.configure(sampleRate: rate)
        drive.configure(sampleRate: rate); driveR.configure(sampleRate: rate); pan.configure(sampleRate: rate)
        rotary.configure(sampleRate: rate); phaser.configure(sampleRate: rate)
        wah.configure(sampleRate: rate)
        reset()
    }

    func reset() {
        active = false; insertionPart = nil
        toReverb = 0; toChorus = 0; sendOutput = .zero
        // The next active update always starts with fresh DSP history.
    }

    func update(_ params: XGEffectParameters) {
        let p = XGVariationPatch(params: params)
        let connection = p.value(0x5A, 0), part = p.value(0x5B, 127)
        let system = connection == 1
        guard rate > 0, p.validVariant, system || (connection == 0 && part < 16) else { reset(); return }
        sendOutput = .zero
        let selected = system ? nil : part
        let changed = !active || program != p.type || variant != p.lsb || insertionPart != selected
        program = p.type; variant = p.lsb
        var balance = p.byte(10, 64)
        switch program {
        case 0x05...0x08, 0x14, 0x41...0x44, 0x46:
            if changed { delay.clear() }
            delay.set(p, rate: rate)
            if program <= 8 || program == 0x14 { balance = p.byte(10, 32) }
            if program == 0x46 { balance = 127 }
        case 0x01...0x04, 0x09...0x0B, 0x10...0x13:
            setReverb(p, changed: changed)
            balance = p.byte(10, 32)
        case 0x45:
            if changed { rotary.clear() }
            let hz = p.frequency(default: 84)
            rotary.set(hornRate: hz, drumRate: 0.8 * hz, hornAccel: 96, drumAccel: 80,
                       hornLevel: 127, drumLevel: 127, separation: p.byte(2, 96))
            if changed { rotary.settle() }
        case 0x47:
            if changed { pan.setType(0x0126) }
            let hz = p.frequency(default: 24)
            let code = hz <= 5 ? hz * 20 - 1 : (hz <= 7 ? hz * 10 + 49 : hz * 2 + 105)
            let direction = p.byte(4, 0)
            pan.setParameter(0, value: direction == 1 ? 4 : (direction == 2 ? 3 : 2))
            pan.setParameter(1, value: UInt8(min(125, max(0, code.rounded()))))
            pan.setParameter(2, value: UInt8(p.byte(2, 127)))
            balance = 127
        case 0x48:
            if changed { phaser.clear() }
            phaser.set(manual: p.byte(3, 64), rate: p.frequency(default: 10), depth: p.byte(2, 80),
                       resonance: min(127, abs(p.byte(4, 78) - 64) * 2))
        case 0x49...0x4B:
            func apply(_ unit: GSDrive) {
                if changed { unit.setType(program == 0x49 ? 0x0111 : 0x0110) }
                let amp = program == 0x4B ? min(3, p.byte(2, 1)) : 0
                unit.setParameter(0, value: UInt8(p.byte(1, program == 0x49 ? 76 : 48)))
                unit.setParameter(1, value: UInt8(amp)); unit.setParameter(2, value: amp == 0 ? 0 : 1)
                unit.setParameter(17, value: 64)
                unit.setParameter(19, value: UInt8(p.byte(program == 0x4B ? 4 : 5, 96)))
            }
            apply(drive)
            if variant == 8 { apply(driveR) }
            balance = p.byte(10, 127)
        case 0x4C, 0x4D: balance = 127
        case 0x4E, 0x52:
            if changed { wah.clear() }
            let touch = program == 0x52
            wah.set(bandPass: true, sensitivity: touch ? p.byte(1, 80) : nil,
                    manual: p.byte(touch ? 2 : 3, 48), peak: p.byte(touch ? 3 : 4, 64),
                    rate: touch ? 0 : p.frequency(default: 30), depth: touch ? 0 : p.byte(2, 80), up: true)
            balance = p.byte(10, 127)
        default: reset(); return // No Effect, Thru or an unsupported algorithm.
        }
        if changed { toneL = XGVariationTone(); toneR = XGVariationTone() }
        toneL.set(p, rate: rate); toneR.set(p, rate: rate)
        active = true; insertionPart = selected
        if system {
            // Return and sends: 0 = silence, 64 = unity, 127 ≈ +6 dB.
            let pan = Float(max(1, p.value(0x57, 64)) - 64) / 63
            dry = 0
            wet = SIMD2(min(1, 1 - pan), min(1, 1 + pan)) * (Float(p.value(0x56, 64)) / 64)
            toReverb = Float(p.value(0x58, 0)) / 64; toChorus = Float(p.value(0x59, 0)) / 64
        } else {
            // D63>W ... D=W ... D<W63. System return controls do not affect inserts.
            dry = min(1, Float(127 - balance) / 63)
            wet = SIMD2(repeating: min(1, Float(max(0, balance - 1)) / 63))
            toReverb = 0; toChorus = 0
        }
    }

    private func setReverb(_ p: XGVariationPatch, changed: Bool) {
        let gate = (9...11).contains(program)
        if changed {
            reverb.setType(gate ? 0x0156 : 0x0155)
            reverb.setParameter(15, value: 127) // Mix the untouched dry path only once below.
        }
        let ms = 0.1 + Double(min(63, p.byte(gate ? 4 : 3, 4))) * 199.9 / 127
        let pre = ms <= 5 ? ms * 10 : (ms <= 10 ? 40 + ms * 2 : (ms <= 50 ? 50 + ms : 75 + ms / 2))
        reverb.setParameter(1, value: UInt8(pre.rounded()))
        if gate {
            reverb.setParameter(0, value: program == 11 ? 1 : 0)
            reverb.setParameter(2, value: UInt8(min(99, p.byte(2, 16) * 2)))
        } else {
            let room = program == 2 || program == 0x10 || program == 0x13
            let character = room ? 0 : (program == 3 || program == 4 ? 2 : 4)
            let time = min(69, p.byte(1, (room ? 10 : 24) + min(7, variant) * 2))
            reverb.setParameter(0, value: UInt8(character + (variant & 1)))
            reverb.setParameter(2, value: UInt8((127 * (1 - exp(-Double(time + 3) / 16))).rounded()))
            reverb.setParameter(3, value: UInt8(min(10, p.byte(14, 8)) * 12))
        }
    }

    func process(_ input: SIMD2<Float>) -> SIMD2<Float> {
        guard active else { return .zero }
        let x = SIMD2<Double>(input)
        let y: SIMD2<Double>
        switch program {
        case 0x05...0x08, 0x14, 0x41...0x44, 0x46: y = delay.process(x)
        case 0x45:
            let r = rotary.process((x.x + x.y) * 0.5)
            y = SIMD2(r.left, r.right)
        case 0x47:
            let m = (input.x + input.y) * 0.5
            let r = pan.process(left: m, right: m)
            y = SIMD2(Double(r.left), Double(r.right))
        case 0x48:
            phaser.step()
            y = SIMD2(phaser.process(0, x.x), phaser.process(1, x.y))
        case 0x49...0x4B:
            if variant == 8 {
                let l = drive.process(left: input.x, right: input.x)
                let r = driveR.process(left: input.y, right: input.y)
                y = SIMD2(Double(l.left), Double(r.left))
            } else {
                let r = drive.process(left: input.x, right: input.y)
                y = SIMD2(Double(r.left), Double(r.right))
            }
        case 0x4C: y = SIMD2(repeating: (x.x + x.y) * 0.5)
        case 0x4D: y = x
        case 0x4E, 0x52: y = SIMD2(repeating: wah.process((x.x + x.y) * 0.5))
        default:
            let r = reverb.process(left: input.x, right: input.y)
            y = SIMD2(Double(r.left), Double(r.right))
        }
        let effect = SIMD2(Float(toneL.process(y.x)), Float(toneR.process(y.y)))
        if insertionPart == nil { sendOutput = effect }
        return input * dry + wet * effect
    }
}
