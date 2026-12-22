// SPDX-License-Identifier: GPL-3.0-or-later

import CRTAllocHook
import Testing

@testable import MidiBackends

@Suite struct GSInsertLoFiTests {
    // Bun reference: Spessasus, spessasynth_core 4a6935c3 (Apache-2.0).
    // Non-default patches exercise fractional holds, radio, record clicks and both noise clocks.
    @Test func referenceFrames() {
        func check(_ type: UInt16, _ rate: Double, _ patch: [UInt8], _ expected: [SIMD2<Float>]) {
            let unit = GSInsertLoFi()
            unit.configure(sampleRate: rate)
            unit.setType(type)
            for (i, value) in patch.enumerated() { unit.setParameter(i, value: value) }
            let frames = [17, 178, 1057, 28809, 99999]
            var next = 0
            for i in 0...99999 {
                let y = unit.process(left: Float(i % 31 - 15) / 32, right: Float(i % 17 - 8) / 16)
                if i == frames[next] {
                    let delta = SIMD2(y.left, y.right) - expected[next]
                    #expect(max(abs(delta.x), abs(delta.y)) < 1e-7, "\(rate) Hz, frame \(i)")
                    next += 1
                }
            }
        }
        check(0x0172, 44100, [4,8,5,0,0,0,0,0,0,0,0,0,0,0,0,65,71,56,33,117], [
            SIMD2(-0.0155498702, -0.0138163976), SIMD2(-0.0430573039, 0.0497090928),
            SIMD2(0.140642807, 0.0629703179), SIMD2(-0.146306232, 0.00190204207),
            SIMD2(0.0301026721, 0.0289949514),
        ])
        check(0x0173, 32000, [5,2,67,127,96,0,92,112,3,93,127,1,100,72,0,101,66,55,89,120], [
            SIMD2(-0.00638689892, 0.076691322), SIMD2(0.01682554, 0.00761310942),
            SIMD2(-0.0711499676, -0.09853594), SIMD2(-0.00370879262, -0.0204882938),
            SIMD2(-0.00318594789, -0.0222493745),
        ])
        check(0x0173, 48000, [3,0,0,125,43,1,62,95,2,127,127,0,117,96,1,77,60,70,63,127], [
            SIMD2(0.0795160159, -0.719837666), SIMD2(0.184749082, 0.0437552109),
            SIMD2(-0.239116594, -0.176310569), SIMD2(-0.0790242776, 0.151919708),
            SIMD2(0.199452728, -0.0737656057),
        ])
    }

    @Test(arguments: [UInt16(0x0172), 0x0173])
    func resetKeepsPatchAndRestartsClocks(type: UInt16) {
        let unit = GSInsertLoFi()
        unit.configure(sampleRate: 44100)
        func render() -> [SIMD2<Float>] {
            (0..<512).map { _ in
                let y = unit.process(left: 0.25, right: -0.125)
                return SIMD2(y.left, y.right)
            }
        }
        unit.setType(type)
        let defaults = render()
        unit.reset()
        unit.setParameter(0, value: 4)
        unit.setParameter(3, value: 127)
        unit.setParameter(7, value: 96)
        let custom = render()
        #expect(custom != defaults)
        unit.reset()
        unit.setParameter(0, value: 6)
        unit.setParameter(1, value: 9)
        unit.setParameter(20, value: 0)
        unit.setParameter(19, value: 128)
        #expect(render() == custom)
        unit.setType(type)
        #expect(render() == defaults)
    }

    @Test func renderAndSwitchWithoutAllocations() {
        let unit = GSInsertLoFi()
        unit.configure(sampleRate: 48000)
        RTAllocHook_begin()
        unit.setType(0x0172)
        unit.setParameter(1, value: 8)
        for i in 0..<512 {
            if i == 256 {
                unit.setType(0x0173)
                unit.setParameter(3, value: 127)
                unit.setParameter(7, value: 72)
            }
            _ = unit.process(left: 0.125, right: -0.25)
        }
        unit.reset()
        let count = RTAllocHook_end()
        #expect(RTAllocHook_patchedSlots() > 0)
        #expect(count == 0)
    }
}
