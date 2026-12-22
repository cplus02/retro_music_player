// SPDX-License-Identifier: GPL-3.0-or-later

import CRTAllocHook
import Testing

@testable import MidiBackends

@Suite struct GSDynamicsTests {
    // Alternate loud and quiet square waves; the loud sections clip both input channels.
    private func frame(_ fx: GSDynamics, _ i: Int) -> SIMD2<Float> {
        let scale: Float = i % 8192 < 2048 ? 1 : 1 / 64
        let y = fx.process(left: (i % 29 < 13 ? 0.75 : -0.125) * scale,
                           right: (i % 43 < 19 ? -1 : 0.375) * scale)
        return SIMD2(y.left, y.right)
    }

    // Offline Bun 1.4.5 outputs of GSCompressor and GSLimiter (Apache-2.0),
    // spessasus/spessasynth_core 4a6935c3fedc48eb47b378d462e4bd26529c7779.
    @Test func matchesReferenceFrames() {
        func check(_ type: UInt16, _ rate: Double, _ patch: [UInt8], _ expected: [SIMD2<Float>]) {
            let fx = GSDynamics()
            fx.configure(sampleRate: rate)
            fx.setType(type)
            for (index, value) in zip([0, 1, 2, 3, 16, 17, 18, 19], patch) {
                fx.setParameter(index, value: value)
            }
            let delay = Int(((type == 0x0130 ? 0.001 : 0.00375) * rate).rounded())
            var next = 0
            for (i, target) in zip([delay, 512, 4096, 8888, 24582, 32767], expected) {
                for j in next..<i {
                    let y = frame(fx, j)
                    if j < delay { #expect(y == .zero) }
                }
                let error = frame(fx, i) - target
                #expect(max(abs(error.x), abs(error.y)) < 1e-8, "type \(type), \(rate) Hz, frame \(i)")
                next = i + 1
            }
        }
        check(0x0130, 48_000, [], [
            [-0.000534033985, 0.0000152581142], [0.00335529563, 0.00353845349],
            [-0.00310077844, -0.00263241888], [0.00845360663, 0.0125061572],
            [0.00103569985, 0.00045949503], [0.00545255002, 0.00511234673],
        ])
        check(0x0131, 48_000, [], [
            [-4.76780542e-6, 1.36223008e-7], [1.6596814e-5, 1.62226279e-5],
            [-2.82793371e-6, -3.50397772e-6], [0.000588704308, 0.000539329369],
            [0.000330479554, 0.000411661924], [0.000300646469, 0.000384330633],
        ])
        check(0x0130, 44_100, [127, 92, 3, 0, 76, 52, 20, 87], [
            [-0.00465337606, 0.0000560848275], [0.352008253, 0.109033056],
            [-0.0526879169, -0.0210009068], [0.097037673, 0.0399407931],
            [0.0788533911, 0.021109093], [0.102204546, 0.0530380644],
        ])
        check(0x0131, 44_100, [18, 0, 9, 2, 40, 95, 90, 113], [
            [-0.177281424, 0.00803943723], [-0.10912741, -0.0337849297],
            [-0.000946252956, -0.00747193582], [0.00764568243, -0.0181281175],
            [0.000926354202, 0.00162670331], [-0.000759145827, 0.00154365762],
        ])
    }

    @Test func limiterRatioChangesPreserveHistory() {
        let fx = GSDynamics()
        fx.configure(sampleRate: 32_000)
        fx.setType(0x0131)
        let expected: [Float] = [-0.0309784953, -0.010173846, -0.00721091544, -0.00936519634]
        var last: Float = 0
        for (index, target) in expected.enumerated() {
            fx.setParameter(1, value: UInt8(index))
            for i in 0..<4096 {
                let x: Float = i % 8 < 4 ? 0.25 : -0.25
                let y = fx.process(left: x, right: x)
                if i == 0 { #expect(y.right == last) } // One hardware sample of output skew.
                last = y.left
            }
            #expect(abs(last - target) < 1e-8)
        }
    }

    @Test(arguments: [UInt16(0x0130), 0x0131])
    func resetRetainsPatchAndTypeSelectRestoresDefaults(type: UInt16) {
        let fx = GSDynamics()
        fx.configure(sampleRate: 48_000)
        fx.setType(type)
        func render() -> [SIMD2<Float>] { (0..<512).map { frame(fx, $0) } }
        let defaults = render()
        fx.reset()
        fx.setParameter(16, value: 127)
        fx.setParameter(17, value: 0)
        fx.setParameter(18, value: 0)
        let custom = render()
        #expect(custom != defaults)
        #expect(custom.allSatisfy { $0.y == 0 })
        fx.reset()
        #expect(render() == custom)
        fx.reset()
        fx.setParameter(16, value: 76)
        fx.setParameter(17, value: 52)
        fx.setParameter(type == 0x0130 ? 2 : 3, value: 4)
        if type == 0x0131 { fx.setParameter(1, value: 4) }
        fx.setParameter(19, value: 128)
        fx.setParameter(-1, value: 0)
        fx.setParameter(20, value: 0)
        #expect(render() == custom)
        fx.setType(type)
        #expect(render() == defaults)
        fx.setType(0)
        let dry = fx.process(left: 0.75, right: -1)
        #expect(dry.left == 0.75 && dry.right == -1)
    }

    @Test(arguments: [32_000.0, 44_100.0])
    func switchingEditingRenderingAndResetAllocateNothing(rate: Double) {
        let fx = GSDynamics()
        fx.configure(sampleRate: rate)
        RTAllocHook_begin()
        for i in 0..<1024 {
            if i == 0 || i == 512 {
                fx.setType(i == 0 ? 0x0130 : 0x0131)
                fx.setParameter(0, value: 96)
                fx.setParameter(1, value: 2)
                fx.setParameter(2, value: 3)
                fx.setParameter(3, value: 3)
                fx.setParameter(16, value: 52)
                fx.setParameter(17, value: 76)
                fx.setParameter(18, value: 25)
                fx.setParameter(19, value: 120)
            }
            _ = frame(fx, i)
        }
        fx.reset()
        let allocations = RTAllocHook_end()
        #expect(RTAllocHook_patchedSlots() > 0)
        #expect(allocations == 0)
    }
}
