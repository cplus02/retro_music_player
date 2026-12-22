// SPDX-License-Identifier: GPL-3.0-or-later

import CRTAllocHook
import Testing

@testable import MidiBackends

@Suite struct GSDriveTests {
    private func impulse(_ fx: GSDrive) -> [SIMD2<Float>] {
        (0..<128).map { i in
            let y = fx.process(left: i == 11 ? 0.25 : 0, right: i == 0 ? 0.125 : 0)
            return SIMD2(y.left, y.right)
        }
    }

    // Bun outputs from GSOverdrive/GSDistortion, spessasus/spessasynth_core
    // 4a6935c3fedc48eb47b378d462e4bd26529c7779, Apache-2.0. Two staggered
    // impulses exercise both 32 kHz skews, the 3 Stack echo and the 2× clipper.
    @Test func matchesReferenceFrames() {
        func check(_ type: UInt16, _ rate: Double, _ patch: [UInt8], _ frames: [SIMD2<Float>]) {
            let fx = GSDrive()
            fx.configure(sampleRate: rate)
            fx.setType(type)
            for (index, value) in zip([0, 1, 2, 16, 17, 18, 19], patch) {
                fx.setParameter(index, value: value)
            }
            let samples = impulse(fx)
            for (i, expected) in zip([0, 17, 41, 89], frames) {
                let error = samples[i] - expected
                #expect(max(abs(error.x), abs(error.y)) < 1e-7, "type \(type) at \(rate) Hz, frame \(i)")
            }
        }
        check(0x0110, 48_000, [], [
            SIMD2(-0.00493161147, 0.000140903183), SIMD2(0.0404773429, 0.026116997),
            SIMD2(-0.027174741, -0.0309790093), SIMD2(0.00211823289, 0.00187276257),
        ])
        check(0x0111, 48_000, [], [
            SIMD2(-0.00199384172, 0.0000569669101), SIMD2(0.0315196067, 0.0252380446),
            SIMD2(-0.0142564299, -0.0141603509), SIMD2(-0.0072854138, -0.00766678248),
        ])
        check(0x0110, 44_100, [3, 3, 1, 73, 52, 22, 117], [
            SIMD2(-0.000535543659, 0.00000690787238), SIMD2(0.0270359088, 0.00886186585),
            SIMD2(-0.00172755029, -0.00195906567), SIMD2(-0.00120480603, -0.000601669657),
        ])
        check(0x0111, 22_050, [127, 2, 1, 52, 76, 127, 127], [
            .zero, SIMD2(0, 0.0568779334), SIMD2(0, -0.0332445726), SIMD2(0, 0.0327821225),
        ])
        check(0x0110, 32_000, [0, 0, 0, 76, 71, 0, 96], [
            SIMD2(0.0142751001, 0), SIMD2(0.00431767758, 0),
            SIMD2(-0.00483186729, 0), SIMD2(0.000200957496, 0),
        ])
        check(0x0110, 96_000, [2, 0, 1, 60, 63, 91, 108], [
            SIMD2(-0.000260742236, 0), SIMD2(0.00112220284, 0.000509901729),
            SIMD2(-0.00181875355, -0.00282166922), SIMD2(-0.000479068811, -0.000955765427),
        ])
    }

    @Test(arguments: [UInt16(0x0110), 0x0111])
    func resetPreservesPatchButTypeSelectionRestoresDefaults(type: UInt16) {
        let fx = GSDrive()
        fx.configure(sampleRate: 22_050)
        fx.setType(type)
        let defaults = impulse(fx)
        fx.reset()
        fx.setParameter(0, value: 0)
        fx.setParameter(16, value: 127)
        fx.setParameter(17, value: 0)
        let custom = impulse(fx)
        #expect(custom != defaults)
        fx.reset()
        #expect(impulse(fx) == custom)
        fx.reset()
        fx.setParameter(0, value: 1)
        fx.setParameter(16, value: 76)
        fx.setParameter(17, value: 52)
        fx.setParameter(1, value: 4)
        fx.setParameter(2, value: 2)
        fx.setParameter(19, value: 128)
        fx.setParameter(-1, value: 0)
        fx.setParameter(20, value: 0)
        #expect(impulse(fx) == custom)
        fx.setType(type)
        #expect(impulse(fx) == defaults)
        fx.setParameter(19, value: 0)
        fx.reset()
        #expect(impulse(fx).allSatisfy { $0 == .zero })
    }

    @Test func bypassedAmpKeepsItsCabinetHistory() {
        let live = GSDrive(), bypass = GSDrive()
        for fx in [live, bypass] {
            fx.configure(sampleRate: 32_000)
            fx.setType(0x0110)
            fx.setParameter(1, value: 3)
        }
        bypass.setParameter(2, value: 0)
        #expect(impulse(live) != impulse(bypass))
        bypass.setParameter(2, value: 1)
        // Flush one sample of right output skew after switching back.
        let a = live.process(left: 0, right: 0), b = bypass.process(left: 0, right: 0)
        #expect(a.left == b.left && a.left != 0)
        #expect(impulse(live) == impulse(bypass))
    }

    @Test(arguments: [22_050.0, 48_000.0])
    func typeParameterRenderAndResetAllocateNothing(rate: Double) {
        let fx = GSDrive()
        fx.configure(sampleRate: rate)
        RTAllocHook_begin()
        fx.setType(0x0110)
        fx.setParameter(0, value: 127)
        fx.setParameter(1, value: 3)
        fx.setParameter(16, value: 76)
        fx.setParameter(18, value: 55)
        for i in 0..<256 {
            if i == 128 { fx.setType(0x0111) }
            _ = fx.process(left: 0.02, right: -0.01)
        }
        fx.reset()
        let allocations = RTAllocHook_end()
        #expect(RTAllocHook_patchedSlots() > 0)
        #expect(allocations == 0)
    }
}
