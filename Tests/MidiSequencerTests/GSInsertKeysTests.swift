// SPDX-License-Identifier: GPL-3.0-or-later

import CRTAllocHook
import Testing

@testable import MidiBackends

@Suite struct GSInsertKeysTests {
    private func sample(_ fx: GSInsertKeys, _ i: Int) -> SIMD2<Float> {
        let l = Float((i * 37 + 1) % 127 - 63) / 128
        let r = Float((i * 53 + 7) % 109 - 54) / 128
        let y = fx.process(left: l, right: r)
        return SIMD2(y.left, y.right)
    }

    // SpessaSynth Core 4a6935c3 (Apache-2.0), Bun 1.4.5. Change the patch in flight
    // to exercise the flanger loop, pitch window, mid-band rewrite and delay tails.
    @Test func matchesReferenceAcrossLiveChanges() {
        func check(_ type: UInt16, _ values: [UInt8], _ expected: [SIMD2<Float>]) {
            let fx = GSInsertKeys()
            fx.configure(sampleRate: 44_100)
            fx.setType(type)
            var next = 0
            for (frame, target) in zip([127, 1023, 1024, 1903, 6404, 12287], expected) {
                for i in next..<frame { _ = sample(fx, i) }
                if frame == 1024 {
                    for (index, value) in values.enumerated() { fx.setParameter(index, value: value) }
                }
                let error = sample(fx, frame) - target
                #expect(max(abs(error.x), abs(error.y)) < 1e-7, "type \(type), frame \(frame)")
                next = frame + 1
            }
        }
        check(0x0406, [79, 86, 48, 96, 72, 75, 99, 1, 83, 18, 55, 89, 98, 96, 0, 3, 90, 96, 1, 91], [
            SIMD2(0.728422105, 0.660152912), SIMD2(0.650900304, 0.766689479),
            SIMD2(-0.380583048, -1.11477065), SIMD2(-0.432792723, -0.555746436),
            SIMD2(0.0716912970, -0.00539972261), SIMD2(0.0839691907, 0.934004366),
        ])
        check(0x0500, [96, 72, 60, 47, 1, 72, 68, 51, 22, 2, 75, 49, 46, 24, 90, 33, 10, 71, 108, 97], [
            SIMD2(0.145206809, 0.231353566), SIMD2(0.179946989, 0.0290234517),
            SIMD2(-0.212027788, -0.279422283), SIMD2(-0.137518197, 0.0143923881),
            SIMD2(0.0463890247, -0.103296526), SIMD2(-0.0291562453, 0.0885762200),
        ])
    }

    @Test(arguments: [UInt16(0x0406), 0x0500])
    func resetRetainsEditsAndTypeSelectionRestoresDefaults(type: UInt16) {
        let fx = GSInsertKeys()
        fx.configure(sampleRate: 48_000)
        fx.setType(type)
        func render() -> [SIMD2<Float>] { (0..<2048).map { sample(fx, $0) } }
        let defaults = render()
        fx.setParameter(-1, value: 1)
        fx.setParameter(20, value: 1)
        fx.setParameter(19, value: 128)
        if type == 0x0406 {
            for index in [7, 14, 18] { fx.setParameter(index, value: 2) }
            fx.setParameter(15, value: 5)
        } else {
            fx.setParameter(4, value: 5)
            fx.setParameter(5, value: 69) // Same value must not rewrite the preset right EQ.
            fx.setParameter(7, value: 39)
            fx.setParameter(7, value: 77)
            fx.setParameter(9, value: 5)
        }
        fx.reset()
        #expect(render() == defaults)
        if type == 0x0406 {
            fx.setParameter(17, value: 96)
        } else {
            // Restoring the mid gain by hand doesn't restore the factory right-channel boost.
            fx.setParameter(5, value: 68)
            fx.setParameter(5, value: 69)
        }
        fx.reset()
        let edited = render()
        #expect(edited != defaults)
        fx.reset()
        #expect(render() == edited)
        fx.setType(type)
        #expect(render() == defaults)
        fx.setType(type == 0x0406 ? 0x0500 : 0x0406)
        _ = render()
        fx.setType(type)
        #expect(render() == defaults)
    }

    @Test func selectionChangesRenderAndResetAllocateNothing() {
        let fx = GSInsertKeys()
        fx.configure(sampleRate: 44_100)
        RTAllocHook_begin()
        for i in 0..<2 {
            fx.setType(i == 0 ? 0x0500 : 0x0406)
            fx.setParameter(7, value: 1)
            for j in 0..<512 {
                fx.setParameter(j % 20, value: UInt8(j % 128))
                _ = fx.process(left: 0.3, right: -0.2)
            }
            fx.reset()
        }
        let allocations = RTAllocHook_end()
        #expect(RTAllocHook_patchedSlots() > 0)
        #expect(allocations == 0)
    }
}
