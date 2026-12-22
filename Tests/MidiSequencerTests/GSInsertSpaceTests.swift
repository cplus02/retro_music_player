// SPDX-License-Identifier: GPL-3.0-or-later

import CRTAllocHook
import Testing

@testable import MidiBackends

@Suite struct GSInsertSpaceTests {
    // Samples rendered with spessasus/spessasynth_core 4a6935c3 (Apache-2.0).
    // The same edits exercise moving taps, interrupted azimuth fades, direction
    // and stop controls, and both hard and ramped speaker/phones switches.
    @Test func matchesReferenceDuringLiveChanges() {
        let fx = GSInsertSpace()
        fx.configure(sampleRate: 44_100)
        let changes: [(frame: Int, index: Int, value: UInt8)] = [
            (0, 1, 96), (0, 2, 1), (37, 0, 99), (58, 0, 6), (130, 14, 1),
            (350, 1, 123), (351, 2, 0), (800, 0, 45), (830, 3, 0), (1150, 7, 39),
            (1300, 15, 78), (1950, 14, 0), (2150, 3, 99), (2280, 16, 69), (2390, 17, 62),
            (3200, 0, 117), (3400, 2, 99), (3890, 1, 8), (7400, 14, 1), (7800, 0, 16),
            (7900, 1, 18), (8010, 2, 20), (8080, 7, 66), (10102, 0, 122), (12233, 0, 22),
            (14321, 0, 95), (14987, 14, 0), (15700, 3, 1),
        ]
        func check(_ type: UInt16, _ expected: [SIMD2<Float>]) {
            fx.setType(type)
            var edit = 0, next = 0
            for (frame, reference) in zip([56, 79, 821, 2050, 3416, 8277, 10550, 17000], expected) {
                var sample = SIMD2<Float>.zero
                for i in next...frame {
                    while edit < changes.count && changes[edit].frame == i {
                        fx.setParameter(changes[edit].index, value: changes[edit].value)
                        edit += 1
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
        check(0x0144, [
            SIMD2(-0.263636112, -0.108871661), SIMD2(-0.278506368, 0.00463521620),
            SIMD2(-0.198299646, -0.158772826), SIMD2(-0.430173755, 0.285695255),
            SIMD2(-0.189298362, -0.0326970071), SIMD2(0.0120423893, 0.186105251),
            SIMD2(-0.0375172384, -0.0724448413), SIMD2(0.188809872, -0.0360964388),
        ])
        check(0x0157, [
            SIMD2(-0.154852822, -0.163643882), SIMD2(-0.473852545, -0.0356159322),
            SIMD2(-0.281771064, -0.203284457), SIMD2(-0.171741188, 0.222895578),
            SIMD2(-0.143631577, -0.235978112), SIMD2(-0.0591317229, 0.0913005471),
            SIMD2(0.0476282835, 0.167667747), SIMD2(0.123536453, -0.180339038),
        ])
        check(0x0170, [
            SIMD2(-0.106422439, -0.0242630225), SIMD2(0.0542955548, 0.00864808634),
            SIMD2(0.135597914, -0.0177900847), SIMD2(0.569185317, -0.00216540159),
            SIMD2(0.110926226, -0.123446248), SIMD2(0.0736438707, -0.105693094),
            SIMD2(-0.0428993739, 0.241086796), SIMD2(-0.0804438367, 0.0306938589),
        ])
        check(0x0171, [
            SIMD2(-0.124676794, -0.0301730372), SIMD2(0.126071796, 0.0318271890),
            SIMD2(0.0901022926, 0.0407943353), SIMD2(0.569185317, -0.00216540159),
            SIMD2(0.110926226, -0.123446248), SIMD2(0.0736438707, -0.105693094),
            SIMD2(-0.0428993739, 0.241086796), SIMD2(-0.0757675394, 0.00702721672),
        ])
    }

    @Test(arguments: [UInt16(0x0144), 0x0157, 0x0170, 0x0171])
    func resetRetainsEditsAndReselectionRestoresDefaults(type: UInt16) {
        let fx = GSInsertSpace()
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
        fx.setParameter(19, value: 51)
        let edited = render()
        #expect(defaults != edited)
        fx.reset()
        fx.setParameter(-1, value: 0)
        fx.setParameter(20, value: 0)
        fx.setParameter(19, value: 255)
        fx.setParameter(14, value: 2)
        #expect(render() == edited)
        fx.setType(type)
        #expect(render() == defaults)
    }

    @Test func switchingEditingAndProcessingAllocateNothingAfterConfigure() {
        let fx = GSInsertSpace()
        fx.configure(sampleRate: 44_100)
        let types: [UInt16] = [0x0144, 0x0157, 0x0170, 0x0171]
        RTAllocHook_begin()
        for type in types {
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
