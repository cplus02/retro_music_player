// SPDX-License-Identifier: GPL-3.0-or-later

import CRTAllocHook
import Testing

@testable import MidiBackends

@Suite struct GSTremoloPanTests {
    private func sample(_ fx: GSTremoloPan, _ i: Int) -> SIMD2<Float> {
        let l = Float((i * 37 + 1) % 127 - 63) / 128
        let r = Float((i * 53 + 7) % 109 - 54) / 128
        let y = fx.process(left: l, right: r)
        return SIMD2(y.left, y.right)
    }

    private func patch(_ fx: GSTremoloPan, _ values: [UInt8]) {
        for (index, value) in zip([0, 1, 2, 16, 17, 19], values) {
            fx.setParameter(index, value: value)
        }
    }

    // Bun outputs from GSTremolo/GSAutoPan in spessasus/spessasynth_core
    // 4a6935c3fedc48eb47b378d462e4bd26529c7779 (Apache-2.0), using sample() inputs.
    @Test func matchesReferenceAcrossWaveformsAndRateBreakpoints() {
        func check(_ type: UInt16, _ values: [UInt8], _ expected: [SIMD2<Float>]) {
            let fx = GSTremoloPan()
            fx.configure(sampleRate: 32_000)
            fx.setType(type)
            patch(fx, values)
            var next = 0
            for (frame, reference) in zip([0, 257, 3577, 9841], expected) {
                for i in next..<frame { _ = sample(fx, i) }
                let error = sample(fx, frame) - reference
                #expect(max(abs(error.x), abs(error.y)) < 1e-7, "type \(type), patch \(values), frame \(frame)")
                next = frame + 1
            }
        }
        check(0x0125, [], [
            SIMD2(-0.302397817, -0.229237065), SIMD2(0.352887630, -0.364332229),
            SIMD2(-0.348327100, -0.127521440), SIMD2(-0.125708729, -0.0912489966),
        ])
        check(0x0126, [], [
            SIMD2(-0.302397817, -0.226915479), SIMD2(0.352887630, -0.128148496),
            SIMD2(-0.348327100, -0.0401642360), SIMD2(-0.125708729, -0.289715558),
        ])
        check(0x0126, [0, 99, 127, 76, 52, 97], [
            SIMD2(-0.0757166818, -0.0585299730), SIMD2(0.00957733300, -0.149664417),
            SIMD2(-0.0366739631, 0.00299264421), SIMD2(-0.0746578872, -0.00411360618),
        ])
        check(0x0126, [2, 100, 105, 52, 76, 127], [
            SIMD2(-0.581803799, -0.441037804), SIMD2(0.422965080, -0.505754411),
            SIMD2(-0.527812660, -0.572812974), SIMD2(-0.555025876, -0.673706472),
        ])
        check(0x0126, [3, 119, 71, 54, 70, 85], [
            SIMD2(-0.311362118, -0.236031935), SIMD2(0.240356639, -0.241613939),
            SIMD2(-0.266080558, -0.182102591), SIMD2(-0.361410707, -0.204122052),
        ])
        check(0x0126, [4, 120, 66, 127, 0, 111], [
            SIMD2(-0.142697781, -0.108174399), SIMD2(0.0971895009, -0.156906903),
            SIMD2(-0.0413844436, 0.0284641888), SIMD2(-0.0618214011, -0.0891202614),
        ])
    }

    @Test(arguments: [UInt16(0x0125), 0x0126])
    func resetPreservesPatchAndReselectionRestoresDefaults(type: UInt16) {
        let fx = GSTremoloPan()
        fx.configure(sampleRate: 44_100)
        func render() -> [SIMD2<Float>] { (0..<512).map { sample(fx, $0) } }
        fx.setType(type)
        let defaults = render()
        fx.reset()
        patch(fx, [3, 125, 127, 52, 76, 89])
        let custom = render()
        #expect(custom != defaults)
        fx.reset()
        patch(fx, [5, 127, 255, 0, 127, 128]) // Invalid wave/depth/level ignored; rate and shelves saturate.
        fx.setParameter(-1, value: 0)
        fx.setParameter(20, value: 0)
        #expect(render() == custom)
        fx.setType(type)
        #expect(render() == defaults)
        fx.setParameter(19, value: 0)
        #expect(render().allSatisfy { $0 == .zero })
    }

    @Test func selectionLiveChangesRenderAndResetAllocateNothing() {
        let fx = GSTremoloPan()
        fx.configure(sampleRate: 48_000)
        RTAllocHook_begin()
        fx.setType(0x0125)
        for i in 0..<1024 {
            if i == 512 { fx.setType(0x0126) }
            fx.setParameter(0, value: UInt8(i % 5))
            fx.setParameter(1, value: UInt8(i % 128))
            fx.setParameter(2, value: UInt8(i % 128))
            fx.setParameter(16, value: 76)
            fx.setParameter(17, value: 52)
            fx.setParameter(19, value: 110)
            _ = fx.process(left: 0.3, right: -0.2)
        }
        fx.reset()
        let allocations = RTAllocHook_end()
        #expect(RTAllocHook_patchedSlots() > 0)
        #expect(allocations == 0)
    }
}
