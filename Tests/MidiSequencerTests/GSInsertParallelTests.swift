// SPDX-License-Identifier: GPL-3.0-or-later

import CRTAllocHook
import Testing

@testable import MidiBackends

@Suite struct GSInsertParallelTests {
    private func sample(_ fx: GSInsertParallel, _ i: Int) -> SIMD2<Float> {
        let l = Float((i * 37 + 1) % 127 - 63) / 128
        let r = Float((i * 53 + 7) % 109 - 54) / 128
        let y = fx.process(left: l, right: r)
        return SIMD2(y.left, y.right)
    }

    // Bun / SpessaSynth Core 4a6935c3 (Apache-2.0). Cross-pan both paths, change
    // the rotor speed or sweep, and switch the drive / amp back in after bypass.
    @Test func matchesReferenceAcrossLiveChanges() {
        let fx = GSInsertParallel()
        fx.configure(sampleRate: 44_100)
        func check(_ type: UInt16, _ patch: [UInt8], _ expected: [SIMD2<Float>]) {
            fx.setType(type)
            var next = 0
            for (frame, target) in zip([1023, 1024, 2047, 2048, 8191], expected) {
                for i in next..<frame { _ = sample(fx, i) }
                if frame == 1024 {
                    for (i, v) in patch.enumerated() { fx.setParameter(i, value: v) }
                } else if frame == 2048 {
                    if type == 0x0300 { fx.setParameter(1, value: 1) }
                    if (0x1103...0x1106).contains(type) { fx.setParameter(3, value: 1) }
                    if type == 0x1103 { fx.setParameter(8, value: 1) }
                }
                let error = sample(fx, frame) - target
                #expect(max(abs(error.x), abs(error.y)) < 1e-7, "type \(type), frame \(frame)")
                next = frame + 1
            }
        }
        let drive: [UInt8] = [1, 63, 3, 0, 0], phaser: [UInt8] = [88, 98, 45, 84, 79]
        let rotary: [UInt8] = [24, 113, 95, 92, 42, 118, 115, 78, 114, 127]
        let wah: [UInt8] = [0, 92, 88, 104, 110, 104, 0, 0, 0, 0]
        let pans: [UInt8] = [32, 88, 95, 111, 106]
        check(0x0300, [68, 0, 70, 84, 3, 56, 60] + rotary, [
            SIMD2(0.0263799764, 0.0174416024), SIMD2(0.0230614431, 0.0122618927),
            SIMD2(-0.00450790348, -0.0179923736), SIMD2(-0.0355729572, -0.00329534709), SIMD2(0.00629970292, 0.00477399537),
        ])
        check(0x1103, drive + [0, 71, 2, 0, 0, 0, 0, 0, 0, 0] + pans, [
            SIMD2(-0.00218081730, -0.0263982080), SIMD2(-0.00566024426, -0.0255641025),
            SIMD2(0.0351388380, 0.0395719707), SIMD2(0.0229734555, 0.0435510054), SIMD2(0.0347938687, 0.0656640753),
        ])
        check(0x1104, drive + rotary + pans, [
            SIMD2(-0.00218081730, 0.0855792686), SIMD2(0.0443163477, 0.0659482554),
            SIMD2(0.0320861414, -0.0702412352), SIMD2(-0.0418127924, -0.0704599991), SIMD2(0.0572731271, 0.0295070559),
        ])
        check(0x1105, drive + [77, 85, 87, 66, 96, 0, 0, 0, 0, 0] + pans, [
            SIMD2(-0.00218081730, 0.319471061), SIMD2(0.145093933, -0.299563438),
            SIMD2(-0.0771918595, -0.00393667957), SIMD2(0.177736282, -0.00845006108), SIMD2(0.154373690, 0.172727793),
        ])
        check(0x1106, drive + wah + pans, [
            SIMD2(-0.00218081730, -0.132725060), SIMD2(-0.0201527141, -0.0879175887),
            SIMD2(0.126987696, 0.194775134), SIMD2(0.109413542, 0.201876670), SIMD2(0.00474773813, 0.0120019093),
        ])
        check(0x1107, phaser + rotary + pans, [
            SIMD2(0.157452017, 0.0855792686), SIMD2(-0.104103267, 0.0859427750),
            SIMD2(-0.0435364060, -0.0657252595), SIMD2(-0.291879177, -0.0321065262), SIMD2(-0.0140418373, 0.0389585122),
        ])
        check(0x1108, phaser + wah + pans, [
            SIMD2(0.157452017, -0.132725060), SIMD2(-0.168572336, -0.0679230690),
            SIMD2(0.0513651520, 0.199291110), SIMD2(-0.140652850, 0.240230143), SIMD2(-0.0665672272, 0.0214533638),
        ])
    }

    @Test(arguments: [UInt16(0x0300), 0x1103, 0x1104, 0x1105, 0x1106, 0x1107, 0x1108])
    func resetPreservesEditsAndReselectionRestoresDefaults(type: UInt16) {
        let fx = GSInsertParallel()
        fx.configure(sampleRate: 48_000)
        fx.setType(type)
        func render() -> [SIMD2<Float>] { (0..<2048).map { sample(fx, $0) } }
        let defaults = render()
        fx.setParameter(19, value: 71)
        fx.reset()
        let edited = render()
        #expect(edited != defaults)
        fx.setParameter(19, value: 128)
        fx.setParameter(-1, value: 1)
        fx.setParameter(20, value: 1)
        if type == 0x0300 { fx.setParameter(1, value: 2); fx.setParameter(4, value: 5) }
        if (0x1103...0x1106).contains(type) { fx.setParameter(2, value: 4); fx.setParameter(3, value: 2) }
        if type == 0x1103 { fx.setParameter(5, value: 2); fx.setParameter(8, value: 2) }
        if type == 0x1106 || type == 0x1108 { fx.setParameter(5, value: 2); fx.setParameter(11, value: 2) }
        fx.reset()
        #expect(render() == edited)
        fx.setType(type)
        #expect(render() == defaults)
    }

    @Test func selectionEditsRenderingAndResetAllocateNothing() {
        let fx = GSInsertParallel()
        fx.configure(sampleRate: 44_100)
        let types: InlineArray<7, UInt16> = [0x0300, 0x1103, 0x1104, 0x1105, 0x1106, 0x1107, 0x1108]
        RTAllocHook_begin()
        for t in types.indices {
            fx.setType(types[t])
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
