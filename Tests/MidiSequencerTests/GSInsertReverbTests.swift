// SPDX-License-Identifier: GPL-3.0-or-later

import CRTAllocHook
import Testing

@testable import MidiBackends

@Suite struct GSInsertReverbTests {
    // Wet-only impulses rendered by Bun, spessasus/spessasynth_core 4a6935c3
    // (Apache-2.0). Check late reflections, not just the direct signal.
    @Test func matchesReferenceTails() {
        let fx = GSInsertReverb()
        fx.configure(sampleRate: 44_100)
        func check(_ type: UInt16, _ mode: UInt8, _ frame: Int, _ left: Float, _ right: Float) {
            fx.setType(type)
            fx.setParameter(0, value: mode)
            fx.setParameter(15, value: 114)
            for i in 0..<frame {
                _ = fx.process(left: i == 11 ? 0.25 : 0, right: i == 0 ? 0.125 : 0)
            }
            let y = fx.process(left: 0, right: 0)
            #expect(abs(y.left - left) < 1e-8 && abs(y.right - right) < 1e-8, "type \(type), mode \(mode)")
        }
        check(0x0155, 0, 11072, -0.00036217761, 0.00071618368)
        check(0x0155, 1, 11072, -0.00056862371, 0.00162531191)
        check(0x0155, 2, 11132, 0.00226412364, -0.00046660297)
        check(0x0155, 3, 12600, -0.00044555974, 0.00572029501)
        check(0x0155, 4, 13452, 0.00168755080, 0.00034585979)
        check(0x0155, 5, 13437, 0.00203041197, 0.00203045714)
        check(0x0156, 0, 3825, 0.00738479896, 0.01165032107)
        check(0x0156, 1, 3825, 0.00262478227, 0.00710546505)
        check(0x0156, 2, 4269, 0.01152718626, -0.00588853890)
        check(0x0156, 3, 3825, 0.00778679689, 0.01636991091)
    }

    @Test(arguments: [22_050.0, 44_100.0])
    func noRenderAllocations(rate: Double) {
        let fx = GSInsertReverb()
        fx.configure(sampleRate: rate)
        RTAllocHook_begin()
        for i in 0..<4096 {
            if i == 0 { fx.setType(0x0155) }
            if i == 2048 { fx.setType(0x0156) }
            if i % 512 == 256 {
                fx.setParameter(0, value: UInt8(i / 512 % 4))
                fx.setParameter(1, value: UInt8(i / 512))
            }
            _ = fx.process(left: 0.02, right: -0.01)
        }
        fx.reset()
        let allocations = RTAllocHook_end()
        #expect(RTAllocHook_patchedSlots() > 0)
        #expect(allocations == 0)
    }
}
