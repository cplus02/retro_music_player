// SPDX-License-Identifier: GPL-3.0-or-later

import CRTAllocHook
import Testing

@testable import MidiBackends

@Suite struct GSInsertModulationTests {
    private func sample(_ fx: GSInsertModulation, _ i: Int) -> SIMD2<Float> {
        let l = Float((i * 37 + 1) % 127 - 63) / 128
        let r = Float((i * 53 + 7) % 109 - 54) / 128
        let y = fx.process(left: l, right: r)
        return SIMD2(y.left, y.right)
    }

    // Reference: spessasus/spessasynth_core 4a6935c3 (Apache-2.0). A second
    // pre-delay change and a depth change arrive during the first 10 ms fade.
    @Test func referenceWithLiveEdits() {
        let fx = GSInsertModulation()
        fx.configure(sampleRate: 44_100)
        func check(_ type: UInt16, _ expected: [SIMD2<Float>]) {
            fx.setType(type)
            let stereo = type == 0x0123 || type == 0x0142
            var next = 0
            for (frame, reference) in zip([893, 1485, 1819, 3189, 13333], expected) {
                for i in next..<frame {
                    switch i {
                    case 900:
                        if stereo { fx.setParameter(0, value: 1); fx.setParameter(1, value: 80) }
                        fx.setParameter(16, value: 57); fx.setParameter(17, value: 69)
                    case 1111, 1222: fx.setParameter(stereo ? 2 : 0, value: i == 1111 ? 37 : 12)
                    case 1377: fx.setParameter(stereo ? 4 : 2, value: 43)
                    case 2255 where stereo: fx.setParameter(0, value: 2); fx.setParameter(1, value: 48)
                    default: break
                    }
                    _ = sample(fx, i)
                }
                let error = sample(fx, frame) - reference
                #expect(max(abs(error.x), abs(error.y)) < 1e-7, "type \(type), frame \(frame)")
                next = frame + 1
            }
        }
        check(0x0123, [
            SIMD2(-0.121567011, -0.0232522972), SIMD2(0.251537144, -0.248255342),
            SIMD2(0.495558441, 0.0720468834), SIMD2(-0.207703993, -0.0316073336), SIMD2(-0.173850119, 0.0210415199),
        ])
        check(0x0142, [
            SIMD2(-0.517562449, -0.293356329), SIMD2(0.169297516, -0.183928892),
            SIMD2(0.473737925, 0.147465050), SIMD2(-0.948816359, 0.461949378), SIMD2(0.297218353, -0.448568285),
        ])
        check(0x0124, [
            SIMD2(-0.264441520, -0.0722884908), SIMD2(-0.173487872, 0.0863660425),
            SIMD2(0.669499516, 0.171980202), SIMD2(-0.0847770870, 0.514897943), SIMD2(0.198911726, -0.238673702),
        ])
        check(0x0143, [
            SIMD2(-0.388768792, -0.255893022), SIMD2(0.303987622, -0.184108466),
            SIMD2(0.106633551, -0.142950132), SIMD2(-0.605661333, 0.140001044), SIMD2(-0.407265961, -0.00337636215),
        ])
        check(0x0140, [
            SIMD2(-0.136394113, -0.130130932), SIMD2(0.161427096, -0.370449007),
            SIMD2(0.406030327, 0.138642818), SIMD2(-0.859023452, 0.233368546), SIMD2(-0.0163251068, -0.577710450),
        ])
        check(0x0141, [
            SIMD2(-0.0660433844, -0.202752963), SIMD2(0.254195809, -0.0921292752),
            SIMD2(-0.129844591, -0.0422708951), SIMD2(-0.399719566, -0.200933054), SIMD2(0.179186180, -0.249966636),
        ])
    }

    @Test(arguments: [UInt16(0x0123), 0x0124, 0x0140, 0x0141, 0x0142, 0x0143])
    func resetKeepsEditsAndTypeRestoresDefaults(type: UInt16) {
        let fx = GSInsertModulation()
        fx.configure(sampleRate: 48_000)
        func render() -> [SIMD2<Float>] { (0..<2048).map { sample(fx, $0) } }
        fx.setType(type)
        let preset = render()
        fx.setParameter(19, value: 71)
        fx.reset()
        let edited = render()
        #expect(edited != preset)
        fx.reset()
        fx.setParameter(-1, value: 0); fx.setParameter(20, value: 0); fx.setParameter(19, value: 128)
        if type == 0x0140 { fx.setParameter(3, value: 21); fx.setParameter(4, value: 43); fx.setParameter(5, value: 21) }
        if type == 0x0123 || type == 0x0142 { fx.setParameter(0, value: 3) }
        #expect(render() == edited)
        fx.setType(type)
        #expect(render() == preset)

        RTAllocHook_begin()
        fx.setType(type)
        for i in 0..<1024 {
            fx.setParameter(2, value: UInt8(i % 128))
            _ = fx.process(left: 0.3, right: -0.2)
        }
        fx.reset()
        let allocations = RTAllocHook_end()
        #expect(RTAllocHook_patchedSlots() > 0)
        #expect(allocations == 0)
    }
}
