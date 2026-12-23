// SPDX-License-Identifier: GPL-3.0-or-later

import CRTAllocHook
import MidiCompat
import Testing

@testable import MidiBackends

@Suite struct XGVariationTests {
    private func system(_ type: UInt8) -> XGEffectParameters {
        var p = XGEffectParameters()
        p[0x40] = type; p[0x5A] = 1
        return p
    }

    private func set(_ number: Int, _ value: Int, in p: inout XGEffectParameters) {
        p[0x40 + 2 * number] = UInt8(value >> 7)
        p[0x41 + 2 * number] = UInt8(value & 127)
    }

    @Test func defaultIsUnassignedAndUnknownProgramsBypass() {
        let fx = XGVariation()
        fx.configure(sampleRate: 48_000)
        var p = XGEffectParameters()
        fx.update(p)
        #expect(!fx.active && fx.insertionPart == nil)
        #expect(fx.process(.one) == .zero)
        p[0x5B] = 16; fx.update(p)
        #expect(!fx.active)
        p[0x5A] = 1; fx.update(p)
        #expect(fx.active && fx.insertionPart == nil) // XG reset program 05 00.
        for msb: UInt8 in [0, 0x40, 0x7F] {
            p[0x40] = msb; fx.update(p)
            #expect(!fx.active)
        }
        p[0x40] = 0x41; p[0x41] = 0x7F; fx.update(p)
        #expect(!fx.active)
        p[0x41] = 8; fx.update(p)
        #expect(fx.active)
        fx.reset()
        #expect(!fx.active && fx.process(.one) == .zero && fx.sendOutput == .zero)
    }

    @Test func lcrAndDualFeedbackUseIndependentTapTimes() {
        let fx = XGVariation()
        fx.configure(sampleRate: 40_000)
        for type: UInt8 in [5, 6] {
            var p = system(type)
            set(1, 10, in: &p); set(2, 20, in: &p)
            set(3, 30, in: &p); set(4, 50, in: &p)
            set(5, 96, in: &p); set(6, type == 5 ? 127 : 10, in: &p)
            fx.update(p)
            var samples = [SIMD2<Float>]()
            for i in 0...240 { samples.append(fx.process(i == 0 ? .one : .zero)) }
            #expect(samples[0] == .zero)
            #expect(samples[40] == SIMD2(1, 0))
            #expect(samples[80] == SIMD2(0, 1))
            #expect(samples[120] == (type == 5 ? .one : .zero))
            #expect(samples[160].x == (type == 5 ? 0 : 0.25))
            #expect(samples[240].x == (type == 5 ? 0.5 : 0.25))
        }
    }

    @Test func echoUsesBothBytesAndLiveMixDoesNotEraseHistory() {
        let fx = XGVariation()
        fx.configure(sampleRate: 40_000)
        var p = system(7)
        set(1, 150, in: &p); set(2, 32, in: &p); set(3, 225, in: &p)
        set(8, 0, in: &p); set(10, 1, in: &p) // Dry/Wet ignored in System.
        p[0x56] = 0; p[0x58] = 64; p[0x59] = 32
        fx.update(p)
        #expect(fx.toReverb == 1 && fx.toChorus == 0.5)
        #expect(fx.process(.one) == .zero)
        for _ in 1..<600 { _ = fx.process(.zero) }
        #expect(fx.process(.zero) == .zero)
        #expect(fx.sendOutput == SIMD2(1, 0)) // Return muted, send still audible.
        p[0x56] = 32; p[0x57] = 1; fx.update(p)
        for _ in 601..<900 { _ = fx.process(.zero) }
        #expect(fx.process(.zero) == .zero)
        #expect(fx.sendOutput == SIMD2(0, 1)) // Hard left affects only the return.
        for _ in 901..<1200 { _ = fx.process(.zero) }
        #expect(fx.process(.zero) == SIMD2(-0.25, 0))
    }

    @Test func insertionCrossFeedbackAndPartChanges() {
        let fx = XGVariation()
        fx.configure(sampleRate: 40_000)
        var p = XGEffectParameters()
        p[0x40] = 8; p[0x5B] = 15; p[0x56] = 0; p[0x58] = 64
        set(1, 10, in: &p); set(2, 20, in: &p); set(3, 96, in: &p)
        set(4, 0, in: &p); set(10, 1, in: &p)
        fx.update(p)
        #expect(fx.insertionPart == 15 && fx.toReverb == 0)
        #expect(fx.process(.one) == .one)
        set(10, 127, in: &p); fx.update(p)
        for _ in 1..<40 { _ = fx.process(.zero) }
        #expect(fx.process(.zero) == SIMD2(0, 1))
        #expect(fx.sendOutput == .zero)
        for _ in 41..<120 { _ = fx.process(.zero) }
        #expect(fx.process(.zero) == SIMD2(0.5, 0))
        p[0x5B] = 0; fx.update(p)
        #expect(fx.insertionPart == 0)
        for _ in 0..<160 { #expect(fx.process(.zero) == .zero) }
        p[0x5B] = 127; fx.update(p)
        #expect(!fx.active && fx.insertionPart == nil)
    }

    @Test func extraParameterAdjustsDelayEQ() {
        let fx = XGVariation()
        fx.configure(sampleRate: 40_000)
        var p = system(7)
        set(1, 10, in: &p); set(8, 0, in: &p)
        fx.update(p)
        _ = fx.process(.one)
        p[0x75] = 76 // Parameter 16, High Gain +12 dB, after the initial impulse.
        fx.update(p)
        for _ in 1..<40 { _ = fx.process(.zero) }
        #expect(fx.process(.zero).x > 1)
    }

    @Test func stereoDriveKeepsChannelsIndependentAndHonorsLiveOutputLevel() {
        let fx = XGVariation()
        fx.configure(sampleRate: 48_000)
        var p = system(0x49)
        p[0x41] = 8
        fx.update(p)
        var peak: Float = 0
        for _ in 0..<96 {
            let y = fx.process(SIMD2(0.5, 0))
            peak = max(peak, abs(y.x))
            #expect(y.y == 0)
        }
        #expect(peak > 0)
        set(5, 0, in: &p); fx.update(p)
        #expect(fx.process(.one) == .zero)
    }

    @Test func patchChangesAndProcessingAllocateNothingAfterConfigure() {
        let fx = XGVariation()
        fx.configure(sampleRate: 44_100)
        var p = system(5)
        var finite = true
        RTAllocHook_begin()
        for type in UInt8(0)...0x52 {
            p[0x40] = type
            for i in 0..<96 {
                p[0x43] = UInt8(i)
                fx.update(p)
                let y = fx.process(SIMD2(0.1, -0.05))
                finite = finite && y.x.isFinite && y.y.isFinite
            }
            fx.reset()
        }
        let allocations = RTAllocHook_end()
        #expect(RTAllocHook_patchedSlots() > 0)
        #expect(allocations == 0)
        #expect(finite)
    }
}
