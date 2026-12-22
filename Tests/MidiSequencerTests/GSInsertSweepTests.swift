// SPDX-License-Identifier: GPL-3.0-or-later

import CRTAllocHook
import Testing

@testable import MidiBackends

@Suite struct GSInsertSweepTests {
    private func sample(_ fx: GSInsertSweep, _ i: Int) -> SIMD2<Float> {
        let l = Float((i * 37 + 1) % 127 - 63) / 128
        let r = Float((i * 53 + 7) % 109 - 54) / 128
        let y = fx.process(left: l, right: r)
        return SIMD2(y.left, y.right)
    }

    // SpessaSynth Core 4a6935c3 (Apache-2.0), Bun 1.4.5. Change the patch in
    // flight to check the feedback, wah envelope and rotor acceleration histories.
    @Test func matchesReferenceAcrossLiveChanges() {
        func check(_ type: UInt16, _ values: [UInt8], _ expected: [SIMD2<Float>]) {
            let fx = GSInsertSweep()
            fx.configure(sampleRate: 44_100)
            fx.setType(type)
            var next = 0
            for (frame, target) in zip([127, 1023, 1024, 1903, 6404, 12287], expected) {
                for i in next..<frame { _ = sample(fx, i) }
                if frame == 1024 {
                    for (index, value) in values.enumerated() { fx.setParameter(index, value: value) }
                    for (index, value) in zip(16...19, [UInt8(76), 52, 101, 93]) { fx.setParameter(index, value: value) }
                }
                let error = sample(fx, frame) - target
                #expect(max(abs(error.x), abs(error.y)) < 1e-7, "type \(type), frame \(frame)")
                next = frame + 1
            }
        }
        check(0x0120, [125, 124, 102, 88, 112], [
            SIMD2(-0.294418603, 0.410198420), SIMD2(-0.185303330, 0.234942719),
            SIMD2(-0.137010232, 0.267591000), SIMD2(0.0923228934, 0.0856711045),
            SIMD2(0.105136298, 0.00454759412), SIMD2(-0.0367728770, -0.00842561573),
        ])
        check(0x0121, [0, 92, 88, 104, 110, 104, 0], [
            SIMD2(0.00296684704, 0.00339060137), SIMD2(-0.0541784912, -0.0448927395),
            SIMD2(-0.0210305154, -0.0534163862), SIMD2(-0.0986795872, -0.188404173),
            SIMD2(-0.00551421428, -0.00994252600), SIMD2(-0.00469923206, -0.00859613344),
        ])
        check(0x0122, [26, 123, 120, 98, 13, 118, 116, 109, 113, 0, 127], [
            SIMD2(-0.00978378858, -0.0249746069), SIMD2(0.151356101, 0.0814401582),
            SIMD2(0.0930994302, 0.0483849235), SIMD2(0.0149743352, 0.0187487435),
            SIMD2(0.0363695771, 0.0108521534), SIMD2(0.0304863844, 0.0227156412),
        ])
    }

    @Test(arguments: [UInt16(0x0120), 0x0121, 0x0122])
    func resetPreservesEditsAndReselectionRestoresDefaults(type: UInt16) {
        let fx = GSInsertSweep()
        fx.configure(sampleRate: 48_000)
        fx.setType(type)
        func render() -> [SIMD2<Float>] { (0..<2048).map { sample(fx, $0) } }
        let defaults = render()
        fx.setParameter(19, value: 80)
        fx.reset()
        let edited = render()
        #expect(edited != defaults)
        fx.setParameter(-1, value: 0)
        fx.setParameter(20, value: 0)
        fx.setParameter(19, value: 128)
        if type == 0x0121 {
            fx.setParameter(0, value: 2)
            fx.setParameter(6, value: 2)
        }
        fx.reset()
        #expect(render() == edited)
        fx.setType(type)
        #expect(render() == defaults)
    }

    @Test func selectionChangesRenderAndResetAllocateNothing() {
        let fx = GSInsertSweep()
        fx.configure(sampleRate: 44_100)
        RTAllocHook_begin()
        for type in UInt16(0x0120)...0x0122 {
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
