// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import MidiCompat
import MidiEngineCore
import Testing
@testable import MidiBackends

private final class DistortionFixture {
    private let slot = InsertionSlot()
    private var engine = CompatEngine(profiles: [
        (standard: .xg, caps: .insertionEffects, catalogs: [:])
    ])

    init(depth: UInt8) {
        // Drive 0 leaves room for a full AC1 sweep. Part 4, default AC1 = CC16.
        var arena = PayloadArena()
        for data: [UInt8] in [[0, 0x49, 0, 0], [0x10, depth], [12, 4]] {
            let bytes: [UInt8] = [0xF0, 0x43, 0x10, 0x4C, 3, 0] + data + [0xF7]
            let handle = SysExHandle(slice: arena.append(bytes))
            for event in SysExDecoder().decode(bytes[...]).events {
                send(.sysEx(port: 0, decoded: event, handle: handle))
            }
        }
    }

    private func send(_ input: CompatInput) {
        var output = CompatOutput()
        engine.process(input, into: &output)
        for i in 0..<output.callCount {
            if case .setInsertion(0, 0, let state) = output.calls[i] {
                slot.update(state, sampleRate: 48000)
            }
        }
    }

    func cc16(_ value: UInt8) {
        send(.voice(RawMIDIEvent(
            tick: 0, kind: .controlChange, channel: 4, port: 0, data1: 16, data2: value,
            payload: .inlineValue(value: 0, length: 0))))
    }

    func process(_ input: [Float]) -> [Float] {
        var l = input, r = input
        slot.render(channel: 4, left: &l, right: &r, count: input.count)
        #expect(l == r && l.allSatisfy { $0.isFinite && abs($0) < 1 })
        return l
    }
}

// Coherent 1 kHz tone at 48 kHz. Average the last ten periods after the
// ramp and filter transients, measure the 2nd–23rd harmonics relative to H1.
private func distortionPercent(_ samples: [Float]) -> Double {
    var period = [Double](repeating: 0, count: 48)
    for (i, sample) in samples.suffix(480).enumerated() {
        period[i % 48] += Double(sample)
    }
    func power(_ n: Int) -> Double {
        var re = 0.0, im = 0.0
        for i in period.indices {
            let angle = Double(i * n) * .pi / 24
            re += period[i] * cos(angle)
            im += period[i] * sin(angle)
        }
        return re * re + im * im
    }
    let harmonics = (2...23).reduce(0.0) { $0 + power($1) }
    return 100 * sqrt(harmonics / power(1))
}

@Test func insertionCC16SweepIncreasesDistortion() {
    let fixture = DistortionFixture(depth: 127)
    let sine = (0..<2400).map { Float(0.05 * sin(Double($0 % 48) * .pi / 24)) }
    var previous = 0.0
    for cc: UInt8 in 0...127 {
        fixture.cc16(cc)
        let thd = distortionPercent(fixture.process(sine))
        #expect(thd > previous, "CC16=\(cc), THD=\(thd)%, previous=\(previous)%")
        if cc % 32 == 0 || cc == 127 {
            print("Distortion AC1 +63, CC16=\(cc), THD=\(thd)%")
        }
        previous = thd
    }
}

@Test func insertionCC16SmoothStepAndZeroDepthBitExact() {
    // Constant input separates the controller step from the audio waveform.
    let signal = [Float](repeating: 0.1, count: 4800)
    let fixture = DistortionFixture(depth: 127)
    let before = fixture.process(signal).last!
    fixture.cc16(64)
    let after = fixture.process(signal)
    let change = abs(after.last! - before)
    #expect(change > 0.01)
    #expect(abs(after.first! - before) < 0.05 * change)
    let largestStep = zip(after, after.dropFirst()).map { abs($0 - $1) }.max()!
    #expect(largestStep < 0.1 * change)

    let noDepth = DistortionFixture(depth: 64)
    let reference = DistortionFixture(depth: 64)
    for value: UInt8 in [127, 0, 72] {
        noDepth.cc16(value)
        let a = noDepth.process(signal), b = reference.process(signal)
        #expect(a.elementsEqual(b) { $0.bitPattern == $1.bitPattern })
    }
}
