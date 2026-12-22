// SPDX-License-Identifier: GPL-3.0-or-later

import CRTAllocHook
import Testing

@testable import MidiBackends

@Suite struct GSInsertComboTests {
    private func sample(_ fx: GSInsertCombo, _ i: Int) -> SIMD2<Float> {
        let l = Float((i * 7) % 47 - 23) / 64, r = Float((i * 13) % 37 - 18) / 64
        let y = fx.process(left: l, right: r)
        return SIMD2(y.left, y.right)
    }

    // Bun, spessasus/spessasynth_core 4a6935c3 (Apache-2.0). Change pre-delay
    // and feedback at frame 365; compare during and after the 10 ms tap fade.
    @Test func referenceWithLiveEdits() {
        let fx = GSInsertCombo()
        fx.configure(sampleRate: 44_100)
        func check(_ type: UInt16, _ during: SIMD2<Float>, _ after: SIMD2<Float>) {
            fx.setType(type)
            if type <= 0x0205 {
                fx.setParameter(2, value: 3); fx.setParameter(3, value: 1); fx.setParameter(1, value: 93)
            }
            if type >= 0x1100 {
                fx.setParameter(15, value: 33); fx.setParameter(17, value: 76)
            }
            fx.setParameter(5, value: 13); fx.setParameter(6, value: 41)
            fx.setParameter(7, value: 76); fx.setParameter(9, value: 71)
            for i in 0..<1024 {
                if i == 365 { fx.setParameter(5, value: 31); fx.setParameter(8, value: 44) }
                let y = sample(fx, i)
                if i == 571 || i == 1023 {
                    let error = y - (i == 571 ? during : after)
                    #expect(max(abs(error.x), abs(error.y)) < 1e-7, "type \(type), frame \(i)")
                }
            }
        }
        check(0x0200, SIMD2(0.00802380592, -0.0209295526), SIMD2(-0.0281949863, -0.0461915880))
        check(0x0201, SIMD2(0.000145720958, -0.0316529945), SIMD2(0.0138567826, -0.0274857413))
        check(0x0202, SIMD2(-0.00817635842, -0.0346149988), SIMD2(0.000727323524, -0.0283426680))
        check(0x0203, SIMD2(0.0177409649, -0.0279845875), SIMD2(-0.00622961856, -0.0612013489))
        check(0x0204, SIMD2(0.0198548641, -0.0117339073), SIMD2(0.0334245004, -0.00192140532))
        check(0x0205, SIMD2(0.00889459439, -0.0229893420), SIMD2(0.0124950400, -0.0228623096))
        check(0x0206, SIMD2(-0.716172278, 0.0370906182), SIMD2(0.129461810, -0.0802032202))
        check(0x0207, SIMD2(-0.749298275, 0.0736565590), SIMD2(0.248309627, -0.0168678332))
        check(0x0208, SIMD2(-0.781736612, 0.328943104), SIMD2(0.104022451, 0.285033464))
        check(0x0209, SIMD2(-0.311138391, 0.111679696), SIMD2(-0.119303718, 0.0353225470))
        check(0x020a, SIMD2(-0.279805005, -0.0198244136), SIMD2(-0.0508928224, 0.0363050327))
        check(0x020b, SIMD2(-0.183672711, 0.0564061999), SIMD2(-0.0530035496, 0.0144237466))
        check(0x1100, SIMD2(0.266990036, 0.0155778835), SIMD2(-0.190152749, 0.136600077))
        check(0x1101, SIMD2(0.119600251, -0.0122029390), SIMD2(-0.210683808, 0.110382058))
        check(0x1102, SIMD2(0.161678821, 0.0651916489), SIMD2(-0.244657904, 0.103479326))
    }

    @Test(arguments: Array(UInt16(0x0200)...0x020b) + Array(UInt16(0x1100)...0x1102))
    func resetKeepsPatchAndReselectRestoresDefaults(type: UInt16) {
        let fx = GSInsertCombo()
        fx.configure(sampleRate: 32_000)
        func render() -> [SIMD2<Float>] { (0..<1024).map { sample(fx, $0) } }
        fx.setType(type)
        let preset = render()
        fx.setParameter(5, value: 13); fx.setParameter(9, value: 96)
        if type <= 0x0205 { fx.setParameter(3, value: 1) }
        fx.reset()
        let edited = render()
        #expect(edited != preset)
        fx.reset()
        fx.setParameter(-1, value: 0); fx.setParameter(20, value: 0); fx.setParameter(19, value: 128)
        if type <= 0x0205 { fx.setParameter(2, value: 4); fx.setParameter(3, value: 2) }
        #expect(render() == edited)
        fx.setType(type)
        #expect(render() == preset)
    }

    @Test func typeChangesAndLiveProcessingAllocateNothing() {
        let fx = GSInsertCombo()
        fx.configure(sampleRate: 44_100)
        let types = Array(UInt16(0x0200)...0x020b) + Array(UInt16(0x1100)...0x1102)
        RTAllocHook_begin()
        for type in types {
            fx.setType(type)
            for i in 0..<1024 {
                fx.setParameter(i % 20, value: UInt8(i % 128))
                _ = sample(fx, i)
            }
            fx.reset()
        }
        let allocations = RTAllocHook_end()
        #expect(RTAllocHook_patchedSlots() > 0)
        #expect(allocations == 0)
    }
}
