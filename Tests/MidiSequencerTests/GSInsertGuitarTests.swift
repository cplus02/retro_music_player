// SPDX-License-Identifier: GPL-3.0-or-later

import CRTAllocHook
import Testing

@testable import MidiBackends

@Suite struct GSInsertGuitarTests {
    private func sample(_ fx: GSInsertGuitar, _ i: Int) -> SIMD2<Float> {
        let l = Float((i * 37 + 1) % 127 - 63) / 128
        let r = Float((i * 53 + 7) % 109 - 54) / 128
        let y = fx.process(left: l, right: r)
        return SIMD2(y.left, y.right)
    }

    // SpessaSynth Core 4a6935c3 (Apache-2.0), 44.1 kHz. Exercise live bypasses,
    // flanger feedback, delay damping and all three bass amps, not just defaults.
    @Test func matchesLiveEdits() {
        let fx = GSInsertGuitar()
        fx.configure(sampleRate: 44_100)
        // A bypassed peak must not inherit the distortion poles from an earlier patch.
        fx.setType(0x0402)
        typealias Edits = [(Int, UInt8)]
        func check(_ code: UInt16, _ first: Edits, _ second: Edits, _ third: Edits = [], expected: [SIMD2<Float>]) {
            fx.setType(code)
            var next = 0
            for (frame, target) in zip([1940, 6355, 12287], expected) {
                for i in next..<frame {
                    if i == 1024 || i == 4096 || i == 8192 {
                        let edits = i == 1024 ? first : i == 4096 ? second : third
                        for (index, value) in edits { fx.setParameter(index, value: value) }
                    }
                    _ = sample(fx, i)
                }
                let error = sample(fx, frame) - target
                #expect(max(abs(error.x), abs(error.y)) < 1e-7, "type \(code), frame \(frame)")
                next = frame + 1
            }
        }
        check(0x0400, [(3, 0), (10, 0), (11, 1), (15, 90), (16, 6), (18, 70)], [(3, 1), (10, 1), (6, 3)], expected: [
            SIMD2(-0.00844994187, 0.0101515073), SIMD2(0.0227731783, -0.00221936195), SIMD2(-0.0583876483, -0.0567057095),
        ])
        check(0x0401, [(4, 1), (7, 0), (14, 1), (18, 91), (11, 4)], [(8, 0)], expected: [
            SIMD2(-0.0300345346, -0.0304948036), SIMD2(-0.00179237570, 0.00186053629), SIMD2(-0.0150731849, -0.00463669235),
        ])
        check(0x0402, [(0, 0), (1, 93), (2, 90), (7, 0)], [(3, 0)], expected: [
            SIMD2(0.00334701594, 0.00636036322), SIMD2(-0.0128899785, -0.0153888408), SIMD2(0.0261349399, 0.00884670392),
        ])
        check(0x0403, [(3, 0), (9, 1), (13, 79), (14, 5), (16, 8), (17, 80), (15, 72)], [(3, 1)], expected: [
            SIMD2(0.0203903057, -0.0157189779), SIMD2(-0.00172474014, 0.0107352417), SIMD2(-0.00640624529, 0.000273923826),
        ])
        check(0x0404, [(5, 0), (1, 75), (2, 75), (4, 64)], [(5, 1), (0, 0)], expected: [
            SIMD2(0.0361060910, -0.196074456), SIMD2(-0.208905727, 0.356658876), SIMD2(-0.0743236244, -0.0770857856),
        ])
        check(0x0405, [(4, 1), (7, 1)], [(6, 1)], [(6, 2)], expected: [
            SIMD2(0.00553930504, 0.00570129463), SIMD2(-0.0175302606, -0.0173241422), SIMD2(0.0230755340, -0.0143057108),
        ])
    }

    @Test func resetRetainsEditsAndSwitchingFromBassRestoresDefaults() {
        let fx = GSInsertGuitar()
        fx.configure(sampleRate: 48_000)
        func render() -> [SIMD2<Float>] { (0..<2048).map { sample(fx, $0) } }
        for code in UInt16(0x0400)...0x0405 {
            fx.setType(code)
            let initial = render()
            fx.setParameter(19, value: 40)
            fx.reset()
            let edited = render()
            #expect(edited != initial)
            fx.setParameter(-1, value: 0)
            fx.setParameter(20, value: 0)
            fx.setParameter(19, value: 128)
            fx.setParameter(code == 0x0404 ? 5 : 3, value: 2)
            if code == 0x0405 { fx.setParameter(6, value: 3) }
            fx.reset()
            let retained = render() == edited
            #expect(retained, "Invalid parameter changed type \(code)")
            fx.setType(0x0405)
            _ = render()
            fx.setType(code)
            let restored = render() == initial
            #expect(restored, "Reselect failed for type \(code)")
        }
    }

    @Test func renderingAndPatchChangesAllocateNothing() {
        let fx = GSInsertGuitar()
        fx.configure(sampleRate: 44_100)
        RTAllocHook_begin()
        for code in UInt16(0x0400)...0x0405 {
            fx.setType(code)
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
