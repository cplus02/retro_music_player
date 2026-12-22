// SPDX-License-Identifier: GPL-3.0-or-later

import CRTAllocHook
import Testing

@testable import MidiBackends

@Suite struct GSInsertFilterTests {
    private func sample(_ fx: GSInsertFilter, _ i: Int) -> SIMD2<Float> {
        let l = Float((i * 37 + 1) % 127 - 63) / 128
        let r = Float((i * 53 + 7) % 109 - 54) / 128
        let y = fx.process(left: l, right: r)
        return SIMD2(y.left, y.right)
    }

    // Bun outputs from spessasus/spessasynth_core 4a6935c3fedc48eb47b378d462e4bd26529c7779
    // (Apache-2.0), sample() inputs at 44.1 kHz, edits immediately before frame 64.
    @Test func matchesReferenceAcrossLiveEdits() {
        func check(_ type: UInt16, _ edits: [(Int, UInt8)], _ expected: [SIMD2<Float>]) {
            let fx = GSInsertFilter()
            fx.configure(sampleRate: 44_100)
            fx.setType(type)
            var next = 0
            for (frame, reference) in zip([0, 63, 64, 65, 123, 511], expected) {
                for i in next..<frame { _ = sample(fx, i) }
                if frame == 64 {
                    for (i, value) in edits { fx.setParameter(i, value: value) }
                }
                let delta = sample(fx, frame) - reference
                #expect(max(abs(delta.x), abs(delta.y)) < 1e-7, "type \(type), frame \(frame)")
                next = frame + 1
            }
        }
        check(0x0100, [(0, 0), (1, 0), (2, 0), (3, 78), (4, 0), (5, 4), (6, 52),
                       (7, 127), (8, 3), (9, 127), (19, 99)], [
            SIMD2(-0.277622372, -0.210455656), SIMD2(-0.224912941, 0.00732272118),
            SIMD2(0.270831823, -0.862607777), SIMD2(0.837180138, 0.504809260),
            SIMD2(0.231106326, 0.745574355), SIMD2(0.737604678, 0.454452366),
        ])
        check(0x0101, [(0, 76), (1, 0), (5, 55), (7, 127), (8, 4), (18, 24), (19, 107)], [
            SIMD2(-0.109026089, 0.00319123315), SIMD2(-0.0477114916, 0.0245223325),
            SIMD2(-0.235693365, -0.0306034219), SIMD2(0.0463061072, -0.0895712823),
            SIMD2(0.00729160663, 0.131910101), SIMD2(0.0152927088, -0.103936911),
        ])
        check(0x0102, [(0, 0), (1, 99), (16, 127), (17, 52), (19, 116)], [
            SIMD2(-1.23968613, -0.939762056), SIMD2(0.628776789, 0.979750872),
            SIMD2(0.381489009, 0.407332987), SIMD2(0.377764493, 0.276733696),
            SIMD2(0.154362321, 0.154191971), SIMD2(0.109599404, -0.107451826),
        ])
    }

    @Test(arguments: [UInt16(0x0100), 0x0101, 0x0102])
    func resetKeepsEditsAndReselectionRestoresDefaults(type: UInt16) {
        let fx = GSInsertFilter()
        fx.configure(sampleRate: 48_000)
        func render() -> [SIMD2<Float>] { (0..<128).map { sample(fx, $0) } }
        fx.setType(type)
        let defaults = render()
        fx.reset()
        fx.setParameter(1, value: 56)
        let custom = render()
        #expect(custom != defaults)
        fx.reset()
        fx.setParameter(-1, value: 0)
        fx.setParameter(20, value: 0)
        fx.setParameter(19, value: 128)
        if type == 0x0100 {
            fx.setParameter(0, value: 2)
            fx.setParameter(2, value: 2)
            fx.setParameter(5, value: 5)
        }
        if type != 0x0102 { fx.setParameter(8, value: 5) }
        #expect(render() == custom)
        fx.setType(type)
        #expect(render() == defaults)
    }

    @Test func selectionLiveEditsAndResetAllocateNothing() {
        let fx = GSInsertFilter()
        fx.configure(sampleRate: 44_100)
        RTAllocHook_begin()
        for type in UInt16(0x0100)...0x0102 {
            fx.setType(type)
            for i in 0..<512 {
                fx.setParameter(i % 20, value: UInt8(i % 128))
                _ = fx.process(left: 0.3, right: -0.2)
            }
            fx.reset()
        }
        let allocations = RTAllocHook_end()
        #expect(RTAllocHook_patchedSlots() > 0)
        #expect(allocations == 0)
    }
}
