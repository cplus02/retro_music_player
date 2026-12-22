// SPDX-License-Identifier: GPL-3.0-or-later

import CRTAllocHook
import Testing

@testable import MidiBackends

@Suite struct GSInsertDelayTests {
    // Stereo samples from spessasus/spessasynth_core 4a6935c3 (Apache-2.0),
    // driven directly with the input and live parameter changes below.
    @Test func matchesReferenceDuringTapChangesAndFeedbackSwitches() {
        let fx = GSInsertDelay()
        fx.configure(sampleRate: 44_100)
        func check(_ type: UInt16, _ expected: [SIMD2<Float>]) {
            fx.setType(type)
            fx.setParameter(15, value: 96)
            var next = 0
            for (frame, reference) in zip([10332, 10412, 10530, 16111, 24567, 34567], expected) {
                var sample = SIMD2<Float>.zero
                for i in next...frame {
                    switch i {
                    case 10333: // Resume the dormant right feedback read at a new delay.
                        fx.setParameter(1, value: 29)
                        fx.setParameter(3, value: 0)
                    case 10401: fx.setParameter(0, value: 15)
                    case 10431: fx.setParameter(0, value: 40) // Queue behind the running fade.
                    case 12043: fx.setParameter(7, value: 66)
                    case 18055:
                        fx.setParameter(16, value: 69)
                        fx.setParameter(17, value: 60)
                    case 18333: fx.setParameter(2, value: 106)
                    case 19888: fx.setParameter(5, value: 61)
                    case 22000: fx.setParameter(4, value: 1)
                    case 25234: fx.setParameter(0, value: 33)
                    case 27000: fx.setParameter(3, value: 1)
                    case 28888: fx.setParameter(1, value: 100)
                    default: break
                    }
                    let l = Float((i * 37 + 1) % 127 - 63) / 128
                    let r = Float((i * 53 + 7) % 109 - 54) / 128
                    let y = fx.process(left: l, right: r)
                    sample = SIMD2(y.left, y.right)
                }
                let delta = sample - reference
                #expect(max(abs(delta.x), abs(delta.y)) < 1e-7, "type \(type), frame \(frame)")
                next = frame + 1
            }
        }
        check(0x0150, [
            SIMD2(0.268524677, 0.111793585), SIMD2(-0.284778506, 0.0160507560),
            SIMD2(0.162702769, -0.139099881), SIMD2(0.0366915874, 0.0138498424),
            SIMD2(-0.0224274322, -0.0515662096), SIMD2(0.0438529253, 0.217432275),
        ])
        check(0x0151, [
            SIMD2(0.0234822519, 0.161596358), SIMD2(0.379529357, -0.0528335311),
            SIMD2(0.260876924, 0.0574471727), SIMD2(0.0489917956, 0.0179270972),
            SIMD2(0.00834164210, -0.00321086496), SIMD2(-0.0651305765, 0.174872413),
        ])
        check(0x0152, [
            SIMD2(-0.150689453, 0.111793585), SIMD2(0.185200557, 0.224026084),
            SIMD2(-0.00804750808, -0.167913064), SIMD2(-0.0404340774, -0.0903004482),
            SIMD2(-0.0368586592, -0.0323863328), SIMD2(0.0437216461, 0.0872652158),
        ])
        check(0x0153, [
            SIMD2(-0.132241696, 0.137308061), SIMD2(0.0258100405, 0.315702111),
            SIMD2(0.0643228441, -0.211274415), SIMD2(0.00988458842, 0.174289808),
            SIMD2(-0.0405954160, -0.0547876693), SIMD2(0.0445756167, 0.0849995390),
        ])
        check(0x0154, [
            SIMD2(-0.125587985, 0.0465377606), SIMD2(-0.00345104071, 0.0917747542),
            SIMD2(0.0938055143, -0.0991797671), SIMD2(0.0997194871, 0.113004461),
            SIMD2(-0.0348303728, -0.0322655924), SIMD2(0.0684731752, 0.0867375657),
        ])
    }

    @Test(arguments: UInt16(0x0150)...0x0154)
    func resetClearsHistoryAndReselectionRestoresDefaults(type: UInt16) {
        let fx = GSInsertDelay()
        fx.configure(sampleRate: 32_000)
        func render() -> [SIMD2<Float>] {
            (0..<12_000).map { i in
                let y = fx.process(left: i % 139 == 0 ? 0.75 : 0, right: i % 79 == 0 ? -0.5 : 0)
                return SIMD2(y.left, y.right)
            }
        }
        fx.setType(type)
        let defaults = render()
        fx.reset()
        fx.setParameter(15, value: 96)
        let edited = render()
        #expect(defaults != edited)
        fx.reset()
        fx.setParameter(-1, value: 0)
        fx.setParameter(20, value: 0)
        fx.setParameter(15, value: 255)
        #expect(render() == edited)
        fx.setType(type)
        #expect(render() == defaults)
    }

    @Test func liveProcessingAllocatesNothingAfterConfigure() {
        let fx = GSInsertDelay()
        fx.configure(sampleRate: 44_100)
        RTAllocHook_begin()
        for type in UInt16(0x0150)...0x0154 {
            fx.setType(type)
            for i in 0..<1024 {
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
