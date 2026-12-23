// SPDX-License-Identifier: GPL-3.0-or-later

import CRTAllocHook
import MidiCompat
import Testing

@testable import MidiBackends

@Suite struct XGSystemFXTests {
    private func unit() -> XGSystemFX {
        let fx = XGSystemFX()
        fx.configure(sampleRate: 32_000)
        return fx
    }

    private func impulse(_ p: XGEffectParameters, chorus: Bool = false) -> [SIMD2<Float>] {
        let fx = unit()
        fx.update(p)
        return (0..<8192).map { i in
            let input = SIMD2<Float>(repeating: i == 0 ? 1 : 0)
            return fx.process(reverb: chorus ? .zero : input, chorus: chorus ? input : .zero)
        }
    }

    @Test func untouchedAndInsertionUseNativeButSystemVariationCanFeedBothBuses() {
        let fx = unit()
        var p = XGEffectParameters()
        p[0x58] = 64; p[0x59] = 64; p[0x5A] = 0
        fx.update(p)
        #expect(!fx.replaceReverb && !fx.replaceChorus)
        p[0x5A] = 1
        fx.update(p)
        #expect(fx.replaceReverb && fx.replaceChorus)
        p[0x58] = 0
        fx.update(p)
        #expect(!fx.replaceReverb && fx.replaceChorus)
        fx.reset()
        #expect(!fx.replaceReverb && !fx.replaceChorus)
    }

    @Test func noEffectAndUnknownLSBReplaceWithSilenceInsteadOfAnotherPreset() {
        let fx = unit()
        var p = XGEffectParameters()
        p[0] = 1; p[0x20] = 0x41
        fx.update(p)
        #expect(!fx.replaceReverb && !fx.replaceChorus)
        for unknown in [true, false] {
            p[0] = unknown ? 1 : 0; p[1] = unknown ? 2 : 0
            p[0x20] = unknown ? 0x41 : 0; p[0x21] = unknown ? 9 : 0
            p[0x2E] = 127
            fx.update(p)
            #expect(fx.replaceReverb && fx.replaceChorus)
            let signal = SIMD2<Float>(repeating: 0.5)
            #expect(fx.process(reverb: signal, chorus: signal) == .zero)
            #expect(impulse(p).allSatisfy { $0 == .zero })
            #expect(impulse(p, chorus: true).allSatisfy { $0 == .zero })
        }
    }

    @Test func independentReturnsAndPreReturnChorusSend() {
        var p = XGEffectParameters()
        p[0x2C] = 0; p[0x0D] = 1
        #expect(impulse(p, chorus: true).allSatisfy { $0 == .zero })
        p[0x2E] = 64
        let left = impulse(p, chorus: true)
        #expect(left.contains { $0.x != 0 })
        #expect(left.allSatisfy { $0.y == 0 })
        p[0x0C] = 32
        #expect(impulse(p, chorus: true) == left.map { $0 * 0.5 })
        p[0x0C] = 0; p[0x2C] = 64; p[0x2D] = 127
        let right = impulse(p, chorus: true)
        #expect(right.contains { $0.y != 0 })
        #expect(right.allSatisfy { $0.x == 0 })
    }

    @Test func programAndCommonControlsChangeWetImpulse() {
        var p = XGEffectParameters()
        p[0] = 2; p[1] = 0; p[0x20] = 0x41; p[0x21] = 0
        let room = impulse(p), chorus = impulse(p, chorus: true)
        #expect(room.first == .zero && chorus.first == .zero)
        #expect(room.contains { $0 != .zero } && chorus.contains { $0 != .zero })
        for address in [1, 2, 4, 5, 6, 0x13] {
            var changed = p
            changed[address] = address == 6 ? 60 : 1
            #expect(impulse(changed) != room, "reverb address \(address)")
        }
        for address in 0x21...0x25 {
            var changed = p
            changed[address] = 1
            #expect(impulse(changed, chorus: true) != chorus, "chorus address \(address)")
        }
    }

    @Test func renderUpdateAndResetDoNotAllocate() {
        let fx = unit()
        var p = XGEffectParameters()
        p[0x2E] = 64
        fx.update(p)
        let signal = SIMD2<Float>(repeating: 0.25)
        _ = fx.process(reverb: signal, chorus: signal)
        fx.reset()
        var peak: Float = 0
        RTAllocHook_begin()
        for i in 0..<4096 {
            if i % 1024 == 0 { p[0x23] = UInt8(i / 32); fx.update(p) }
            let wet = fx.process(reverb: signal, chorus: signal)
            peak = max(peak, abs(wet.x))
        }
        fx.reset()
        let count = RTAllocHook_end()
        #expect(RTAllocHook_patchedSlots() > 0)
        #expect(count == 0)
        #expect(peak > 0 && peak.isFinite)
    }
}
