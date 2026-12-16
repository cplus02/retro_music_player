// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import MidiAudio
import MidiCompat

typealias XGFrame = SIMD2<Float>

// Wet-only processors. The host owns dry/wet balance and send topology.
// Parameter units follow the MU100 tables. Reflection geometry, modulation
// waveforms, diffusion and gain laws approximate the proprietary algorithms.
final class History {
    let buffer: UnsafeMutablePointer<Float>
    let count: Int
    var index = 0
    init(_ size: Double) {
        count = max(4, Int(size) + 3)
        buffer = .allocate(capacity: count)
        reset()
    }
    deinit { buffer.deallocate() }
    func reset() {
        index = 0
        buffer.initialize(repeating: 0, count: count)
    }
    func push(_ value: Float) {
        buffer[index] = value
        index += 1
        if index == count { index = 0 }
    }
    func tap(_ samples: Int) -> Float {
        let i = index - min(count, max(1, samples))
        return buffer[i < 0 ? i + count : i]
    }
    func read(_ samples: Float) -> Float {
        let whole = Int(samples)
        let a = tap(whole)
        return a + (tap(whole + 1) - a) * (samples - Float(whole))
    }
}

struct StereoBand {
    var left = FilterMemory(), right = FilterMemory()
    var coefficient = BiquadCoefficients.identity
    mutating func set(_ c: BiquadCoefficients) {
        if coefficient != c {
            left = FilterMemory()
            right = FilterMemory()
            coefficient = c
        }
    }
    mutating func tick(_ input: XGFrame) -> XGFrame {
        if coefficient == .identity { return input }
        return XGFrame(Float(left.tick(Double(input.x), coefficient)),
                       Float(right.tick(Double(input.y), coefficient)))
    }
}

struct Equalizer {
    var bands = InlineArray<5, StereoBand>(repeating: StereoBand())
    var enabled = false
    mutating func update(_ eq: SIMD32<UInt8>, rate: Double) {
        enabled = false
        for i in 0..<5 {
            let gain = Double(eq[4*i]) - 64
            let hz = XGEffectTable.value(3, Int(eq[4*i+1]))
            let q = max(0.1, Double(eq[4*i+2]) / 10)
            if gain == 0 {
                bands[i].set(.identity)
                continue
            }
            enabled = true
            if eq[4*i+3] == 0 && i == 0 {
                bands[i].set(Biquad.lowShelf(frequency: hz, gainDB: gain, slope: 1, sampleRate: rate))
            } else if eq[4*i+3] == 0 && i == 4 {
                bands[i].set(Biquad.highShelf(frequency: hz, gainDB: gain, slope: 1, sampleRate: rate))
            } else {
                bands[i].set(Biquad.peaking(frequency: hz, gainDB: gain, q: q, sampleRate: rate))
            }
        }
    }
    mutating func reset() {
        for i in 0..<5 {
            bands[i].left = FilterMemory()
            bands[i].right = FilterMemory()
        }
    }
    mutating func tick(_ input: XGFrame) -> XGFrame {
        if !enabled { return input }
        var y = input
        for i in 0..<5 { y = bands[i].tick(y) }
        return y
    }
}

final class XGRoom {
    let rate: Double
    private let pre: History
    private let lateRight: History
    private var skew = 0
    private let lines: [History]
    private var offsets = SIMD8<Int32>.zero
    private var gains = SIMD8<Float>.zero
    private var direction = SIMD8<Float>.zero
    private var reflection: Float = 0
    private var midWeights = SIMD8<Float>.zero, sideWeights = SIMD8<Float>.zero
    private var spread = 1
    private var width: Float = 1
    private var memory = SIMD8<Float>.zero
    private var h = FilterMemory(), l = FilterMemory()
    private var hp = BiquadCoefficients.identity, lp = BiquadCoefficients.identity
    private var early = 1, late = 1, count = 4
    private var damp: Float = 0, balance: Float = 0, feedback: Float = 0
    private var enabled = false

    init(_ rate: Double) {
        self.rate = rate
        lateRight = History(rate * 0.001)
        pre = History(rate * 0.21)
        lines = (0..<8).map { _ in History(rate * 0.2) }
    }
    func reset() {
        lateRight.reset()
        pre.reset()
        for line in lines { line.reset() }
        memory = .zero
        h = FilterMemory()
        l = FilterMemory()
    }
    func update(_ b: XGEffectBlock) {
        enabled = b.type != 0 && (XGEffectTable.model(b.type)?.blocks ?? 0) & 1 != 0
        guard enabled else { return }
        func p(_ i: Int) -> Int { b.bounded(i, block: 1) }
        func v(_ t: Int, _ i: Int) -> Double { XGEffectTable.value(t, p(i)) }
        // A sub-millisecond path difference for rooms with coherent late modes.
        // Leave early arrivals, feedback timing and the other voicings intact.
        switch b.type {
        case 0x0100, 0x0201, 0x0202, 0x1000, 0x1100, 0x1300:
            skew = max(1, Int((rate * 0.00058).rounded()))
        default: skew = 0
        }
        let seconds = v(4, 0)
        let diffusion = Float(p(1)) / 10
        spread = max(1, Int(rate * (0.00063 + Double(diffusion) * 0.00031)))
        early = max(1, Int(v(5, 2) * rate / 1000))
        late = early + Int(v(5, 10) * rate / 1000)
        hp = p(3) == 0 ? .identity : Biquad.highpass(frequency: v(3, 3), q: 0.707, sampleRate: rate)
        lp = p(4) >= 60 ? .identity : Biquad.lowpass(frequency: v(3, 4), q: 0.707, sampleRate: rate)
        count = 4 + p(11)
        balance = Float(p(12) - 1) / 126
        damp = (1 - Float(p(13)) / 10) * 0.45
        feedback = Float(p(14) - 64) / 72
        // Rotate the Householder normal instead of scaling the reflection.
        // This keeps the scattering lossless even at intermediate diffusion.
        var norm: Float = 0
        for i in 0..<count {
            direction[i] = i == 0 ? 1 : diffusion
            norm += direction[i] * direction[i]
            let geometry = b.type >= 0x1000 ? v(11, 5 + i % 3) / 343 + Double(p(8)) * Double(i+1) * 0.00007 : 0
            let length = 0.023 + Double(i*i + 3*i) * 0.00038 + geometry
            offsets[i] = Int32(length * rate) | 1
            gains[i] = Float(pow(0.001, Double(offsets[i]) / (seconds * rate)))
        }
        reflection = 2 / norm
        width = b.type >= 0x1000 ? 2.05 : 1.5
        // Orthogonal readouts for each active line count. Keep the early
        // spread independent of the diffuse field's stereo energy ratio.
        switch count {
        case 4:
            midWeights = [1, -1, 1, -1, 0, 0, 0, 0]
            sideWeights = [1, 1, -1, -1, 0, 0, 0, 0]
        case 5:
            midWeights = [1, -1, 1, -1, 0, 0, 0, 0]
            sideWeights = [1, 1, -1, -1, 1, 0, 0, 0]
        case 6:
            midWeights = [1, 0, 1, -2, 1, -1, 0, 0]
            sideWeights = [0, 1, -2, -1, 0, 0, 0, 0]
        case 7:
            midWeights = [1, 0, 2, -2, -2, 2, -2, 0]
            sideWeights = [2, 2, 1, -1, 1, -1, 1, 0]
        default:
            midWeights = [0, -2, 0, -1, -2, 1, 1, 2]
            sideWeights = [1, 0, 1, -2, -1, 0, 0, -2]
        }
        // Preserve combined output power for uncorrelated lines.
        let ratio: Float = 1.23
        let gain = 1.1 * balance * sqrt((1 + width * width) / (1 + ratio * ratio))
        midWeights *= gain / sqrt((midWeights * midWeights).sum())
        sideWeights *= gain * ratio / sqrt((sideWeights * sideWeights).sum())
    }
    func tick(_ input: Float) -> XGFrame {
        if !enabled { return .zero }
        let first = pre.tap(early)
        let source = pre.tap(late)
        let filtered = Float(l.tick(h.tick(Double(input), hp), lp))
        // Separate early wall arrivals. Keep the first arrival at Initial Delay.
        let er = XGFrame(first - 0.6 * pre.tap(early + 7 * spread),
                         pre.tap(early + 3 * spread) - 0.6 * pre.tap(early + 11 * spread))
        pre.push(filtered + feedback * first)
        var sum: Float = 0
        var mid: Float = 0, side: Float = 0
        for i in 0..<count {
            let sample = lines[i].tap(Int(offsets[i]))
            memory[i] = sample + damp * (memory[i] - sample)
            sum += direction[i] * memory[i]
            mid += midWeights[i] * sample
            side += sideWeights[i] * sample
        }
        let reflected = reflection * sum
        for i in 0..<count {
            lines[i].push(source + gains[i] * (memory[i] - direction[i] * reflected))
        }
        if skew > 0 {
            let right = lateRight.tap(skew)
            lateRight.push(mid - side)
            let left = mid + side
            mid = (left + right) * 0.5
            side = (left - right) * 0.5
        }
        let earlyGain = 1 - balance
        mid += (er.x + er.y) * earlyGain * 0.5
        side += (er.x - er.y) * earlyGain * 0.5 * width
        return XGFrame(mid + side, mid - side)
    }
}

final class XGModulator {
    let rate: Double
    private let lines: [History]
    private var eq = Equalizer()
    private var phase: Float = 0, shift: Float = 0, step: Float = 0, depth: Float = 0
    private var offset = XGFrame.zero, last = XGFrame.zero
    private var feedback: Float = 0
    private var stages = 0, kind = 0, direction = 0
    private var secondary: Float = 0
    private var mono = false, widen = true, panSlope: Float = 8
    private var z = InlineArray<12, XGFrame>(repeating: .zero)

    init(_ rate: Double) {
        self.rate = rate
        lines = [History(rate * 0.15), History(rate * 0.15)]
    }
    func reset() {
        for line in lines { line.reset() }
        phase = 0
        last = .zero
        z = .init(repeating: .zero)
        eq.reset()
    }
    func update(_ b: XGEffectBlock, block: Int = 2) {
        let model = XGEffectTable.model(b.type)
        kind = (model?.blocks ?? 0) & block == 0 ? 0 : Int(b.type >> 8)
        if kind == 0 { return }
        // Keep preset voicing independent of Variation-only writes on the chorus bus.
        func p(_ i: Int) -> Int {
            if block == 2 && i >= 9 { return Int(model?.defaults[i] ?? 0) }
            return b.bounded(i, block: block)
        }
        func ms(_ i: Int) -> Float { Float(XGEffectTable.value(2, p(i)) * rate / 1000) }
        widen = block == 2
        mono = (kind == 65 || kind == 66) && p(14) == 0
        step = Float(XGEffectTable.value(1, p(0)) / rate)
        depth = Float(p(1)) / 127
        shift = kind == 67 ? Float(p(13) - 64) / 120 : 0.25
        feedback = kind == 68 || kind == 87 ? 0 : Float(p(kind == 72 ? 3 : 2) - 64) / 68
        offset = .init(repeating: ms(kind == 68 ? 2 : 3))
        if kind == 70 || kind == 71 {
            direction = p(3)
            secondary = Float(p(2)) / 127
            mono = (kind == 70 || b.type == 0x4701) && p(14) == 0
            if b.type == 0x4701 { depth *= 0.3 }
            panSlope = b.type == 0x4701 ? 1 + Float(p(4)) * 0.5 : 8
            shift = Float(p(13) - 64) / 120
        } else if kind == 72 {
            stages = p(10)
            offset = .init(repeating: Float(p(2)) / 127)
            shift = p(11) == 0 ? 0 : 0.5
            mono = p(11) == 0
            if b.type == 0x4808 {
                mono = false
                shift = Float(p(12) - 64) / 120
            }
        } else if kind == 87 {
            offset = XGFrame(ms(1), ms(2))
            step = Float((1 - pow(2, Double(p(0)-64) / 1200)) / (0.03 * rate))
        }
        var bands = XGEffectTable.eq(0)
        let start = kind == 87 ? 10 : 5
        bands[0] = UInt8(p(start+1))
        bands[1] = UInt8(p(start))
        bands[16] = UInt8(p(start+3))
        bands[17] = UInt8(p(start+2))
        if kind != 87 && kind != 72 {
            bands[8] = UInt8(p(11))
            bands[9] = UInt8(p(10))
            bands[10] = UInt8(p(12))
        }
        eq.update(bands, rate: rate)
    }

    func tick(_ input: XGFrame) -> XGFrame {
        if kind == 0 { return .zero }
        phase += step
        phase -= floor(phase)
        let x = mono ? XGFrame(repeating: (input.x + input.y) * 0.5) : input
        var y = XGFrame.zero
        if kind == 70 {
            for i in 0..<2 {
                let wave = (1 + sin(2 * Float.pi * (phase + shift * Float(i)))) * 0.5
                let delay = wave * secondary * Float(rate * 0.006)
                lines[i].push(x[i])
                y[i] = lines[i].read(1 + delay) * (1 - wave * depth)
            }
        } else if kind == 71 {
            let angle = 2 * Float.pi * phase
            let pan: Float
            switch direction {
            case 1, 2:
                // Short return ramp keeps a one-way sweep continuous at wrap.
                let sweep = min(phase / 0.96, (1 - phase) / 0.04) * 2 - 1
                pan = direction == 1 ? sweep : -sweep
            case 3: pan = -cos(angle)
            case 4: pan = cos(angle)
            case 5: pan = min(1, max(-1, -panSlope * sin(angle)))
            default: pan = sin(angle)
            }
            let distance = direction == 3 || direction == 4 ? sin(angle) : -1
            y = x * XGFrame(1 - pan * depth, 1 + pan * depth).squareRoot()
                * (1 - secondary * (1 + distance) * 0.5)
        } else if kind == 72 {
            var a = XGFrame.zero
            for i in 0..<2 {
                let lfo = sin(2 * Float.pi * (phase + Float(i) * shift))
                a[i] = min(0.95, max(-0.95, offset[i] * 1.8 - 0.9 + depth * lfo * 0.7))
            }
            y = x + last * feedback
            // Normalized scattering keeps the time-varying network passive.
            let complement = (XGFrame(repeating: 1) - a * a).squareRoot()
            for i in 0..<stages {
                if !widen {
                    let next = complement * z[i] - a * y
                    z[i] = complement * y + a * z[i]
                    y = next
                    continue
                }
                let next = z[i] - a * y
                z[i] = y + a * next
                y = next
            }
        } else {
            for i in 0..<2 {
                let line = lines[i]
                if kind == 87 {
                    // Dual crossfaded read heads with opposite pitch offsets.
                    let t = i == 0 ? phase : 1 - phase
                    let u = t < 0.5 ? t + 0.5 : t - 0.5
                    let w = abs(2 * t - 1)
                    let span = Float(rate * 0.03)
                    y[i] = line.read(offset[i] + t * span) * (1-w) + line.read(offset[i] + u * span) * w
                } else {
                    let voices = kind == 68 ? 3 : kind == 66 ? 2 : 1
                    for j in 0..<voices {
                        let t = phase + shift * Float(i) + Float(j) / Float(voices)
                        let modulation = depth * (1 + sin(2 * Float.pi * t))
                        y[i] += line.read(offset[i] + modulation * Float(rate * 0.003)) / Float(voices)
                    }
                }
                line.push(x[i] + y[i] * feedback)
            }
        }
        last = y
        // Leave mono diffusion and flanger phase settings intact. Widen
        // only the output, never the feedback path.
        if kind == 66 {
            // Compensate for averaging two voices with different delays.
            y *= Float(2).squareRoot()
        } else if widen && (kind == 68 || (kind == 72 && !mono)) {
            let side = (y.x - y.y) * (kind == 68 ? 0.32 : 0.12)
            y += XGFrame(side, -side)
        }
        return eq.tick(y)
    }
}

final class XGDelay {
    let rate: Double
    let left: History, right: History
    var taps = SIMD8<Int32>.zero
    var gain = XGFrame.zero, filtered = XGFrame.zero
    var damp: Float = 0, extra: Float = 0
    var kind = 0, inputSelect = 0
    var eq = Equalizer()
    init(_ rate: Double) {
        self.rate = rate
        left = History(rate * 3.04)
        right = History(rate * 3.04)
    }
    func reset() {
        left.reset()
        right.reset()
        filtered = .zero
        eq.reset()
    }
    func configurePair(left: Int, right: Int, repeatTime: Int, feedback: Int) {
        kind = 6
        taps[0] = Int32(left)
        taps[1] = Int32(right)
        taps[2] = Int32(repeatTime)
        taps[3] = taps[2]
        gain = .init(repeating: Float(feedback - 64) / 68)
        damp = 1
        eq = Equalizer()
    }
    func update(_ b: XGEffectBlock, system: Bool) {
        kind = system && b.type & 255 == 0 ? Int(b.type >> 8) : 0
        guard (5...8).contains(kind) else { kind = 0; return }
        func p(_ i: Int) -> Int { b.bounded(i, block: 4) }
        for i in 0..<7 { taps[i] = Int32((Double(p(i)) * rate / 10000).rounded()) }
        gain = XGFrame(repeating: Float(p(kind == 8 ? 2 : 4) - 64) / 68)
        if kind == 7 { gain = XGFrame(Float(p(1)-64), Float(p(3)-64)) / 68 }
        damp = Float(p(kind == 5 ? 6 : kind == 6 ? 5 : 4)) / 10
        extra = Float(p(kind == 5 ? 5 : 7)) / 127
        inputSelect = p(3)
        var bands = XGEffectTable.eq(0)
        bands[0] = UInt8(p(13))
        bands[1] = UInt8(p(12))
        bands[16] = UInt8(p(15))
        bands[17] = UInt8(p(14))
        eq.update(bands, rate: rate)
    }
    func tick(_ input: XGFrame) -> XGFrame {
        if kind == 0 { return .zero }
        var x = input
        var output = XGFrame(left.tap(Int(taps[0])), right.tap(Int(taps[kind == 7 ? 2 : 1])))
        var fb = output
        switch kind {
        case 5:
            let center = (left.tap(Int(taps[2])) + right.tap(Int(taps[2]))) * 0.5
            output += XGFrame(repeating: center * extra)
            fb = XGFrame(left.tap(Int(taps[3])), right.tap(Int(taps[3])))
        case 6:
            fb = XGFrame(left.tap(Int(taps[2])), right.tap(Int(taps[3])))
        case 7:
            output += XGFrame(left.tap(Int(taps[5])), right.tap(Int(taps[6]))) * extra
        default:
            if inputSelect == 0 { x.y = 0 }
            if inputSelect == 1 { x.x = 0 }
            output = XGFrame(output.y, output.x)
            fb = output
        }
        filtered += (fb - filtered) * damp
        let write = x + gain * filtered
        left.push(write.x)
        right.push(write.y)
        return eq.tick(output)
    }
}

final class XGSystem {
    func setEffectBeat(_ seconds: Float) { processor.setEffectBeat(seconds) }
    private let room: XGRoom, chorus: XGModulator, processor: XGVariation
    private let rate: Double
    private var lastReturn = XGFrame.zero
    private var release = XGFrame.zero
    private var remaining: Float = 0
    private var state = XGEffectState()
    private var master = Equalizer()
    private var rev = XGFrame.zero, cho = XGFrame.zero, variation = XGFrame.zero
    private var cr: Float = 0, vr: Float = 0, vc: Float = 0
    var active: Bool { state.active }
    var hasEQ: Bool { master.enabled }
    init(_ rate: Double) {
        self.rate = rate
        room = XGRoom(rate)
        chorus = XGModulator(rate)
        processor = XGVariation(rate)
    }
    func reset() {
        room.reset()
        chorus.reset()
        processor.reset()
        lastReturn = .zero
        remaining = 0
        master.reset()
    }
    func update(_ next: XGEffectState) {
        if state.system && !next.system {
            release = lastReturn
            remaining = 1
        }
        if state.eq != next.eq { master.update(next.eq, rate: rate) }
        if state.active != next.active || state.reverb.type != next.reverb.type { room.reset() }
        if state.active != next.active || state.chorus.type != next.chorus.type { chorus.reset() }
        if state.active && !next.active { processor.reset() }
        if next.active {
            if !state.active || next.reverb != state.reverb { room.update(next.reverb) }
            if !state.active || next.chorus != state.chorus { chorus.update(next.chorus) }
            if !state.active || state.system != next.system || next.variation != state.variation {
                processor.update(next.variation, system: next.system)
            }
            // MU100 anchors 0/96/127 = mute/unity/+6 dB. Approximate
            // intermediate values with two linear amplitude segments.
            func gain(_ value: UInt8) -> Float {
                value <= 96 ? Float(value) / 96 : 1 + Float(value - 96) / 31
            }
            func level(_ b: XGEffectBlock) -> XGFrame {
                let pan = (Float(b.pan) - 64) / 63
                return XGFrame(1 - max(0, pan), 1 + min(0, pan)) * gain(b.level)
            }
            rev = level(next.reverb)
            cho = level(next.chorus)
            variation = level(next.variation)
            cr = gain(next.chorusToReverb)
            vr = gain(next.variationToReverb)
            vc = gain(next.variationToChorus)
        }
        state = next
    }
    func equalize(_ signal: XGFrame) -> XGFrame { master.tick(signal) }
    func mix(_ dry: XGFrame, _ r: Float, _ c: XGFrame, _ v: XGFrame, _ scale: Float) -> XGFrame {
        // System buses are wet only. Cross sends tap before return and pan.
        let d = processor.tick(v)
        let m = chorus.tick(c + d * vc)
        let feed = d * vr + m * cr
        let tail = room.tick(r + 0.5 * (feed.x + feed.y))
        lastReturn = d * variation
        if remaining > 0 {
            lastReturn += release * remaining
            remaining -= Float(500 / rate)
        }
        return master.tick(dry + lastReturn + m * cho + tail * rev * scale)
    }
}
