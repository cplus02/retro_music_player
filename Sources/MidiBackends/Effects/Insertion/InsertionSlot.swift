// SPDX-License-Identifier: GPL-3.0-or-later
import MidiAudio
import MidiCompat

protocol StereoInsert: AnyObject {
    func reset()
    func configure(_ state: InsertionState, sampleRate: Double)
    func process(_ left: UnsafeMutablePointer<Float>, _ right: UnsafeMutablePointer<Float>, count: Int)
}

/// Allocated once per physical slot. Run before metering even on silent input:
/// an IIR or a delay may still emit samples from an earlier block.
final class InsertionSlot {
    func setEffectBeat(_ seconds: Float) { shared.setEffectBeat(seconds) }
    private let shared: VariationInsert
    private var part: UInt8 = 127
    private var model: UInt16 = 0
    private let drive = DriveInsert()
    private let eq: any StereoInsert

    init(eq: any StereoInsert = StereoEQ(), rate: Double = 48000) {
        shared = VariationInsert(rate)
        self.eq = eq
    }

    func reset() {
        part = 127
        shared.reset()
        eq.reset()
        drive.reset()
    }

    func update(_ state: InsertionState, sampleRate: Double) {
        guard state.enabled, state.part < 16, state.supportsDSP else {
            reset()
            return
        }
        if part != state.part || model != state.type { reset() }
        model = state.type
        part = state.part
        switch model {
        case 0x4900, 0x4A00, 0x4C00, 0x4D00:
            processor.configure(state, sampleRate: sampleRate)
        default:
            shared.update(state)
        }
    }

    private var processor: any StereoInsert {
        switch model {
        case 0x4900, 0x4A00: drive
        default: eq
        }
    }

    func render(channel: UInt8, left: UnsafeMutablePointer<Float>, right: UnsafeMutablePointer<Float>, count: Int) {
        guard channel == part else { return }
        switch model {
        case 0x4900, 0x4A00, 0x4C00, 0x4D00:
            processor.process(left, right, count: count)
        default:
            shared.render(channel: channel, left: left, right: right, count: count)
        }
    }
}

struct FilterMemory {
    var z1 = 0.0
    var z2 = 0.0

    @inline(__always)
    mutating func tick(_ x: Double, _ c: BiquadCoefficients) -> Double {
        let y = c.b0 * x + z1
        z1 = c.b1 * x - c.a1 * y + z2
        z2 = c.b2 * x - c.a2 * y
        return y
    }
}

enum XGFrequency {
    // MU100 Effect Data Assign Table #3. LPF index 60 is bypass at the call site.
    private static let frequencies: InlineArray<61, Double> = [
        20, 22, 25, 28,
        32, 36, 40, 45, 50, 56, 63, 70, 80, 90, 100, 110, 125, 140, 160, 180, 200, 225,
        250, 280, 315, 355, 400, 450, 500, 560, 630, 700, 800, 900, 1000, 1100, 1200,
        1400, 1600, 1800, 2000, 2200, 2500, 2800, 3200, 3600, 4000, 4500, 5000, 5600,
        6300, 7000, 8000, 9000, 10000, 11000, 12000, 14000, 16000, 18000, 20000,
    ]

    static func hz(_ value: UInt16) -> Double { frequencies[Int(min(60, value))] }
}

// MU100 p.17: 3-band defaults to mono, parameter 15 can enable stereo.
private final class StereoEQ: StereoInsert {
    private var mono = false
    private var low = BiquadCoefficients()
    private var mid = BiquadCoefficients.identity
    private var high = BiquadCoefficients()
    private var ll = FilterMemory(), lr = FilterMemory()
    private var ml = FilterMemory(), mr = FilterMemory()
    private var hl = FilterMemory(), hr = FilterMemory()

    func reset() {
        ll = FilterMemory()
        lr = FilterMemory()
        ml = FilterMemory()
        mr = FilterMemory()
        hl = FilterMemory()
        hr = FilterMemory()
    }

    func configure(_ state: InsertionState, sampleRate: Double) {
        let three = state.type == 0x4C00
        let nextMono = three && state.parameters[14] == 0
        if nextMono != mono { reset() }
        mono = nextMono
        let lf = max(three ? 8 : 4, min(40, state.parameters[three ? 5 : 0]))
        let hf = max(28, min(58, state.parameters[three ? 6 : 2]))
        let lg = Double(max(52, min(76, state.parameters[three ? 0 : 1]))) - 64
        let hg = Double(max(52, min(76, state.parameters[three ? 4 : 3]))) - 64
        let mg = three ? Double(max(52, min(76, state.parameters[2]))) - 64 : 0
        low = lg == 0 ? .identity : Biquad.lowShelf(
            frequency: XGFrequency.hz(lf), gainDB: lg, slope: 1, sampleRate: sampleRate)
        mid = mg == 0 ? .identity : Biquad.peaking(
            frequency: XGFrequency.hz(max(14, min(54, state.parameters[1]))), gainDB: mg,
            q: Double(max(10, min(120, state.parameters[3]))) / 10, sampleRate: sampleRate)
        high = hg == 0 ? .identity : Biquad.highShelf(
            frequency: XGFrequency.hz(hf), gainDB: hg, slope: 1, sampleRate: sampleRate)
        if lg == 0 { ll = FilterMemory(); lr = FilterMemory() }
        if mg == 0 { ml = FilterMemory(); mr = FilterMemory() }
        if hg == 0 { hl = FilterMemory(); hr = FilterMemory() }
    }

    func process(_ left: UnsafeMutablePointer<Float>, _ right: UnsafeMutablePointer<Float>, count: Int) {
        for i in 0..<count {
            let l = Double(left[i]), r = Double(right[i])
            let input = mono ? (l + r) * 0.5 : l
            let bass = ll.tick(input, low)
            left[i] = Float(hl.tick(ml.tick(bass, mid), high))
            right[i] = mono ? left[i] : Float(hr.tick(mr.tick(lr.tick(r, low), mid), high))
        }
    }
}
