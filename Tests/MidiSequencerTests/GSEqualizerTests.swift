// SPDX-License-Identifier: GPL-3.0-or-later

import CRTAllocHook
import Foundation
import Testing

@testable import MidiBackends

@Suite struct GSEqualizerTests {
    /// Two ports, each with 16 pairs of planar stereo buffers.
    private func withDry(count: Int, _ body: ([UnsafeMutablePointer<Float>]) -> Void) {
        var samples = [Float](repeating: 0, count: count * 64)
        samples.withUnsafeMutableBufferPointer { buffer in
            body((0..<64).map { buffer.baseAddress! + $0 * count })
        }
    }

    @Test func flatAndSwitchedOffAreBitExact() {
        let eq = GSEqualizer()
        eq.configure(sampleRate: 48_000)
        let values: [Float] = [-0.0, .leastNonzeroMagnitude, -0.75, 0.125]
        withDry(count: values.count) { dry in
            for plane in dry {
                for i in values.indices { plane[i] = values[i] }
            }
            eq.process(dry: dry, first: 0, count: values.count)
            eq.update(SIMD4(1, 64, 1, 64), parts: .max)
            eq.process(dry: dry, first: 0, count: values.count)
            eq.update(SIMD4(0, 76, 0, 52), parts: 0)
            eq.process(dry: dry, first: 16, count: values.count)
            for plane in dry {
                #expect(values.indices.allSatisfy { plane[$0].bitPattern == values[$0].bitPattern })
            }
        }
    }

    // Bun 1.4.5: unit impulse into DefaultGSEqualizer.process, zeroed Float32 outputs.
    // spessasus/spessasynth_core 4a6935c3fedc48eb47b378d462e4bd26529c7779 (Apache-2.0),
    // effects/gs/implementation/equalizer.ts. The nominal frequencies are not half-gain points.
    // Rate, GS bytes, dB at low/high labels (capped at 0.45 * rate), first two samples.
    @Test(arguments: [
        (8_000,  SIMD4(1, 52, 1, 76), -2.9845077,  2.7416803, 0.99378753, -0.40157765),
        (32_000, SIMD4(1, 70, 0, 64),  2.1975534,  0.0608769, 1.02039790,  0.03995967),
        (44_100, SIMD4(0, 76, 0, 52),  3.2008010, -2.7224425, 0.38932079,  0.23122610),
        (44_100, SIMD4(1, 52, 1, 76), -2.9669830,  2.7266320, 2.01425457, -1.42387700),
        (44_100, SIMD4(0, 64, 1, 69),  0.0029039,  1.8169896, 1.42998242, -0.38485301),
        (48_000, SIMD4(0, 76, 0, 52),  3.2007049, -2.7223360, 0.37954935,  0.21774401),
        (48_000, SIMD4(1, 52, 1, 76), -2.9666322,  2.7262613, 2.08226967, -1.45649588),
        (48_000, SIMD4(0, 64, 1, 69),  0.0029645,  1.8169898, 1.44816601, -0.38018635),
        (96_000, SIMD4(0, 76, 0, 52),  3.2003132, -2.7219019, 0.32007945,  0.12640843),
        (96_000, SIMD4(1, 52, 1, 76), -2.9651891,  2.7247323, 2.63628983, -1.50929797),
        (96_000, SIMD4(0, 64, 1, 69),  0.0032126,  1.8169893, 1.57491827, -0.30044743),
        (192_000, SIMD4(0, 76, 0, 52), 3.2002158, -2.7217930, 0.28704122,  0.06860393),
    ] as [(Double, SIMD4<UInt8>, Double, Double, Float, Float)])
    func upstreamImpulseAndPlateaus(sampleRate: Double, patch: SIMD4<UInt8>,
                                    lowDB: Double, highDB: Double, y0: Float, y1: Float) {
        let eq = GSEqualizer()
        eq.configure(sampleRate: sampleRate)
        eq.update(patch, parts: 1)
        let count = 8192
        withDry(count: count) { dry in
            let impulse = dry[0]
            impulse[0] = 1
            eq.process(dry: dry, first: 0, count: count)
            #expect(abs(impulse[0] - y0) < 1e-6)
            #expect(abs(impulse[1] - y1) < 1e-6)
            func gainDB(_ frequency: Double) -> Double {
                var real = 0.0, imaginary = 0.0
                for i in 0..<count {
                    let phase = 2 * Double.pi * frequency * Double(i) / sampleRate
                    real += Double(impulse[i]) * cos(phase)
                    imaginary -= Double(impulse[i]) * sin(phase)
                }
                return 20 * log10(hypot(real, imaginary))
            }
            let highFrequency = min(patch[2] == 0 ? 3_000 : 6_000, 0.45 * sampleRate)
            #expect(abs(gainDB(0) - (Double(patch[1]) - 64)) < 0.01)
            #expect(abs(gainDB(patch[0] == 0 ? 200 : 400) - lowDB) < 1e-5)
            #expect(abs(gainDB(highFrequency) - highDB) < 1e-5)
            #expect(abs(gainDB(sampleRate / 2) - (Double(patch[3]) - 64)) < 0.01)
        }
    }

    @Test func partAndStereoHistoryAreIndependentAndBypassDiscardsTails() {
        let eq = GSEqualizer()
        eq.configure(sampleRate: 48_000)
        let patch = SIMD4<UInt8>(0, 76, 1, 60)
        eq.update(patch, parts: .max)
        withDry(count: 1) { dry in
            func render() { eq.process(dry: dry, first: 16, count: 1) }
            dry[0][0] = 1  // Other port.
            dry[32][0] = 1
            dry[63][0] = 1
            render()
            let first = dry[32][0]
            #expect(dry[0][0] == 1 && first != 1 && dry[63][0] == first)
            #expect(dry[33..<63].allSatisfy { $0[0] == 0 })
            dry[32][0] = 0.125
            dry[63][0] = 0
            eq.update(patch, parts: 0x8000)
            render()
            #expect(dry[32][0] == 0.125 && dry[63][0] != 0)
            dry[32][0] = 0
            dry[63][0] = 0
            eq.update(patch, parts: .max)
            eq.update(patch, parts: .max)  // Unrelated parameter write.
            render()
            #expect(dry[32][0] == 0 && dry[63][0] != 0)
            dry[63][0] = 0
            eq.update(SIMD4(0, 64, 1, 64), parts: .max)
            eq.update(patch, parts: .max)
            render()
            #expect(dry[63][0] == 0)
            dry[32][0] = 1
            render()
            eq.reset()
            dry[32][0] = 1
            render()
            #expect(dry[32][0] == first)
        }
    }

    @Test func updateProcessAndResetAllocateNothing() {
        let eq = GSEqualizer()
        eq.configure(sampleRate: 48_000)
        withDry(count: 128) { dry in
            dry[0][0] = 1
            eq.update(SIMD4(0, 76, 1, 52), parts: .max)
            eq.process(dry: dry, first: 0, count: 128)
            RTAllocHook_begin()
            eq.update(SIMD4(1, 52, 0, 76), parts: 0x8001)
            eq.process(dry: dry, first: 0, count: 128)
            eq.reset()
            eq.update(SIMD4(0, 64, 0, 64), parts: .max)
            eq.process(dry: dry, first: 0, count: 128)
            let allocations = RTAllocHook_end()
            #expect(RTAllocHook_patchedSlots() > 0)
            #expect(allocations == 0)
        }
    }
}
