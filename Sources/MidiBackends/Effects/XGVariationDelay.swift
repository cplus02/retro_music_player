// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation

/// Yamaha MU1000/2000 Data List, pp. 63–67, 77–78. The long delays use
/// 0.1 ms units, not the 7-bit GS delay curves. Share the GS tap crossfades
/// and storage between programs; neither live edits nor a reset resize them.
struct XGVariationDelay {
    private var left = GSGridLine(), right = GSGridLine()
    private var tapL = GSFadedGrid(), tapR = GSFadedGrid()
    private var extraL = GSFadedGrid(), extraR = GSFadedGrid()
    private var dampL = GSFirstOrder(), dampR = GSFirstOrder()
    private var feedback = SIMD2<Double>.zero, extra = 0.0
    private var inputGain = SIMD2<Double>(repeating: 1)
    private var step = 1.0, phase = 0.0, increment = 0.0, offset = 0.0
    private var mono = false, program = 0

    mutating func configure(sampleRate: Double) {
        step = sampleRate / 32_000
        left.configure(rate: sampleRate, seconds: 1.486)
        right.configure(rate: sampleRate, seconds: 0.743)
    }

    mutating func clear() {
        left.frame = 0; right.frame = 0
        dampL.clear(); dampR.clear(); phase = 0
    }

    mutating func set(_ p: XGVariationPatch, rate: Double) {
        program = p.type
        let empty = left.frame == 0
        func time(_ number: Int, _ fallback: Int, _ limit: Int = 7430) -> Double {
            Double(max(1, min(limit, p[number, fallback]))) * 3.2
        }
        func gain(_ number: Int, _ fallback: Int) -> Double {
            Double(max(1, p.byte(number, fallback)) - 64) / 64
        }
        var damp = 10
        switch program {
        case 0x05, 0x06: // Mono line with L/C/R taps or two feedback paths.
            tapL.set(base: time(1, 3333, 14860), empty: empty)
            tapR.set(base: time(2, 1667, 14860), empty: empty)
            extraL.set(base: time(3, 5000, 14860), empty: empty)
            extraR.set(base: time(4, 5000, 14860), empty: empty)
            feedback.x = gain(5, 74)
            extra = Double(p.byte(6, 100)) / 127
            damp = p.byte(program == 5 ? 7 : 6, 10)
        case 0x07: // Echo: two taps and independent feedback on each side.
            tapL.set(base: time(1, 2500), empty: empty)
            tapR.set(base: time(3, 3750), empty: empty)
            extraL.set(base: time(6, 1250), empty: empty)
            extraR.set(base: time(7, 1875), empty: empty)
            feedback = SIMD2(gain(2, 88), gain(4, 88))
            extra = Double(p.byte(8, 64)) / 127
            damp = p.byte(5, 10)
        case 0x08: // L→R and R→L. Input Select gates only the new signal.
            tapL.set(base: time(1, 2500), empty: empty)
            tapR.set(base: time(2, 2500), empty: empty)
            feedback = SIMD2(repeating: gain(3, 88))
            let select = p.byte(4, 2)
            inputGain = SIMD2(select == 1 ? 0 : 1, select == 0 ? 0 : 1)
            damp = p.byte(5, 10)
        case 0x14: // Karaoke uses table #7 (0.1...400 ms), not 14-bit time.
            let code = p.byte(1, p.lsb == 1 ? 48 : (p.lsb == 2 ? 80 : 32))
            tapL.set(base: 3.2 * (1 + (3999 * Double(code) / 127).rounded()), empty: empty)
            feedback.x = gain(2, 82)
        default: // Chorus, Celeste, Flanger, Symphonic, tremolo pitch modulation.
            let flange = program == 0x43, tremolo = program == 0x46
            let spread = program == 0x42 || program == 0x44
            let delay = p.byte(program == 0x44 ? 3 : 4, flange ? 2 : 106)
            let ms = delay <= 100 ? Double(delay) / 10 : (delay <= 105
                ? 10 + Double(delay - 100) * 1.1 : 15.5 + Double(delay - 105) * 34.5 / 22)
            let depth = Double(p.byte(tremolo ? 3 : 2, tremolo ? 0 : (flange ? 104 : 54))) / 127
            let base = tremolo ? 0 : 32 * ms
            let swing = depth * (flange ? 96 : 224)
            tapL.set(base: base, depth: swing, empty: empty)
            tapR.set(base: base, depth: swing, empty: empty)
            increment = p.frequency(default: tremolo ? 84 : (flange ? 14 : 6 + p.lsb * 2)) / rate
            offset = flange || tremolo ? Double(p.byte(14, flange ? 124 : 64) - 64) / 120 : (spread ? 1.0 / 3 : 0.25)
            feedback = SIMD2(repeating: tremolo || program == 0x44 ? 0 : gain(3, flange ? 104 : (p.lsb == 7 ? 100 : 77)))
            mono = !flange && p.byte(15, tremolo ? 1 : 0) == 0
            extra = tremolo ? Double(p.byte(2, 96)) / 127 : 0
        }
        dampL.setDamp(max(1, min(10, damp)) * 12, step: step)
        dampR.setDamp(max(1, min(10, damp)) * 12, step: step)
    }

    mutating func process(_ x: SIMD2<Double>) -> SIMD2<Double> {
        // Read before writing; the previous host frame is delay zero here.
        switch program {
        case 0x05, 0x06:
            let a = extraL.read(left, step: step, offset: 1)
            let b = extraR.read(left, step: step, offset: 1)
            let loop = program == 5 ? b : (a + b) * 0.5
            left.write((x.x + x.y) * 0.5 + feedback.x * dampL.process(loop))
            let center = program == 5 ? a * extra : 0
            return SIMD2(tapL.read(left, step: step), tapR.read(left, step: step)) + center
        case 0x07, 0x08:
            let l = tapL.read(left, step: step, offset: 1)
            let r = tapR.read(right, step: step, offset: 1)
            let cross = program == 8
            let y = cross ? SIMD2(r, l) : SIMD2(l, r)
            let feed = cross ? x * inputGain : x
            left.write(feed.x + feedback.x * dampL.process(y.x))
            right.write(feed.y + feedback.y * dampR.process(y.y))
            if cross { return y }
            return y + extra * SIMD2(extraL.read(left, step: step), extraR.read(right, step: step))
        case 0x14:
            let y = tapL.read(left, step: step, offset: 1)
            left.write((x.x + x.y) * 0.5 + feedback.x * y)
            return SIMD2(repeating: y)
        default:
            let lfo = SIMD2(sin(2 * .pi * phase), sin(2 * .pi * (phase + offset))) * 0.5 + 0.5
            phase += increment; if phase >= 1 { phase -= 1 }
            let y = SIMD2(tapL.read(left, position: lfo.x, step: step, offset: 1),
                          tapR.read(right, position: lfo.y, step: step, offset: 1))
            let feed = mono ? SIMD2(repeating: (x.x + x.y) * 0.5) : x
            left.write(feed.x + feedback.x * y.x); right.write(feed.y + feedback.y * y.y)
            return y * (1 - extra * lfo)
        }
    }
}
