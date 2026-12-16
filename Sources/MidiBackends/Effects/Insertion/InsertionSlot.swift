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
    private var part: UInt8 = 127
    private let eq: any StereoInsert

    init(eq: any StereoInsert = StereoEQ()) {
        self.eq = eq
    }

    func reset() {
        part = 127
        eq.reset()
    }

    func update(_ state: InsertionState, sampleRate: Double) {
        guard state.enabled, state.part < 16, state.supportsDSP else {
            reset()
            return
        }
        if part != state.part { reset() }
        part = state.part
        eq.configure(state, sampleRate: sampleRate)
    }

    func render(channel: UInt8, left: UnsafeMutablePointer<Float>, right: UnsafeMutablePointer<Float>, count: Int) {
        guard channel == part else { return }
        eq.process(left, right, count: count)
    }
}

private struct FilterMemory {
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

private final class StereoEQ: StereoInsert {
    // MU128 Effect Data Table 3, indices 4...58. Inline storage avoids lazy heap allocation.
    private let frequencies: InlineArray<55, Double> = [
        32, 36, 40, 45, 50, 56, 63, 70, 80, 90, 100, 110, 125, 140, 160, 180, 200, 225,
        250, 280, 315, 355, 400, 450, 500, 560, 630, 700, 800, 900, 1000, 1100, 1200,
        1400, 1600, 1800, 2000, 2200, 2500, 2800, 3200, 3600, 4000, 4500, 5000, 5600,
        6300, 7000, 8000, 9000, 10000, 11000, 12000, 14000, 16000,
    ]
    private var low = BiquadCoefficients()
    private var high = BiquadCoefficients()
    private var ll = FilterMemory(), lr = FilterMemory()
    private var hl = FilterMemory(), hr = FilterMemory()

    func reset() {
        ll = FilterMemory()
        lr = FilterMemory()
        hl = FilterMemory()
        hr = FilterMemory()
    }

    func configure(_ state: InsertionState, sampleRate: Double) {
        let lf = max(4, min(40, Int(state.parameters[0])))
        let hf = max(28, min(58, Int(state.parameters[2])))
        let lg = Double(max(52, min(76, state.parameters[1]))) - 64
        let hg = Double(max(52, min(76, state.parameters[3]))) - 64
        low = lg == 0 ? .identity : Biquad.lowShelf(
            frequency: frequencies[lf - 4], gainDB: lg, slope: 1, sampleRate: sampleRate)
        high = hg == 0 ? .identity : Biquad.highShelf(
            frequency: frequencies[hf - 4], gainDB: hg, slope: 1, sampleRate: sampleRate)
        if lg == 0 { ll = FilterMemory(); lr = FilterMemory() }
        if hg == 0 { hl = FilterMemory(); hr = FilterMemory() }
    }

    func process(_ left: UnsafeMutablePointer<Float>, _ right: UnsafeMutablePointer<Float>, count: Int) {
        for i in 0..<count {
            left[i] = Float(hl.tick(ll.tick(Double(left[i]), low), high))
            right[i] = Float(hr.tick(lr.tick(Double(right[i]), low), high))
        }
    }
}
