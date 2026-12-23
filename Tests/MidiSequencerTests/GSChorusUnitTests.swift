// SPDX-License-Identifier: GPL-3.0-or-later

import CRTAllocHook
import Testing

@testable import MidiBackends

@Suite struct GSChorusUnitTests {
    private func impulse(_ unit: GSChorusUnit, count: Int) -> [SIMD2<Float>] {
        (0..<count).map { i in
            let input: Float = i == 0 ? 1 : 0
            let wet = unit.process(left: input, right: input)
            return SIMD2(wet.left, wet.right)
        }
    }

    @Test func noSendAndResetAreSilentAndMacroSwitchesDiscardOldTails() {
        let unit = GSChorusUnit()
        unit.configure(sampleRate: 48_000)
        for macro in UInt8(4)...7 {
            unit.setMacro(macro)
            let count = 2 * unit.maxDelayFrames
            let silent = (0..<count).allSatisfy { _ in unit.process(left: 0, right: 0) == (0, 0) }
            #expect(silent)
            unit.reset()
            let first = impulse(unit, count: count)
            #expect(first[0] == .zero)  // No dry leak.
            #expect(first.contains { $0 != .zero })
            unit.reset()
            #expect(impulse(unit, count: count) == first)  // Reset includes the LFO phase.
            _ = unit.process(left: 1, right: 0)  // Pending echo must not cross the next switch.
        }
        unit.setMacro(3)
        #expect(impulse(unit, count: 2 * unit.maxDelayFrames).allSatisfy { $0 == .zero })
    }

    // Float32 impulse samples recorded from spessasus/spessasynth_core 4a6935c3
    // DefaultGSChorus at 48 kHz, level 64, mono input 1. Frames are zero-based.
    @Test func gsStaticDelaysUseLongTapOnBothSides() {
        let unit = GSChorusUnit()
        unit.configure(sampleRate: 48_000)
        for macro: UInt8 in [6, 7] {
            unit.setMacro(macro, rateHz: 0, depthMs: 20, soundCanvas: true)
            let explicit = impulse(unit, count: 2200)
            #expect(explicit[1143].x > 0.9)
            unit.reset()
            unit.setMacro(macro, rateHz: 0, depthMs: 40, soundCanvas: true)
            let wet = impulse(unit, count: 4400)
            #expect(wet.firstIndex { $0 != .zero } == 2103)
            #expect(wet.allSatisfy { $0.x == $0.y })
            #expect((wet[4207].x > 0.5) == (macro == 7))
        }
    }

    @Test func macrosMatchReferenceTapsAndFeedbackWithMapperDefaults() {
        let unit = GSChorusUnit()
        unit.configure(sampleRate: 48_000)
        let references: [(UInt8, Float, Float, Int, Float, Int, Float, Int, Float)] = [
            // Macro, GM2 rate/depth, left frame/value, right frame/value, left repeat frame/value.
            (4, 0.244, 7.8125, 1145, 0.81312048, 1327, 0.03291615, 2293, 0.25378203),
            (5, 0.122, 1.875, 1143, 0.73719996, 1187, 0.27155828, 2287, 0.30711642),
            (6, 0, 40, 1143, 0.99870056, 2103, 0.99870056, 2287, -0.00013257),
            (7, 0, 40, 1143, 0.99870056, 2103, 0.99870056, 2287, 0.62405527),
        ]
        for (macro, rate, depth, l, lv, r, rv, echo, ev) in references {
            unit.setMacro(macro)
            let wet = impulse(unit, count: 3300)
            #expect(wet.firstIndex { $0.x != 0 } == l)
            #expect(wet.firstIndex { $0.y != 0 } == r)
            #expect(abs(wet[l].x - lv) < 1e-6)
            #expect(abs(wet[r].y - rv) < 1e-6)
            #expect(abs(wet[echo].x - ev) < 1e-6)
            unit.reset()
            unit.setMacro(macro, rateHz: rate, depthMs: depth)
            #expect(impulse(unit, count: wet.count) == wet)
        }
    }

    @Test func triangleReversesAfterHalfACycleWithoutRestartingOnParameterRefresh() {
        let unit = GSChorusUnit()
        unit.configure(sampleRate: 32_000)
        unit.setMacro(4)
        // At 32 kHz and rate 2 the phase turns around at frame 65,536.
        for _ in 0..<81_920 { _ = unit.process(left: 0, right: 0) }
        unit.setMacro(4, rateHz: 0.244, depthMs: 7.8125)
        let wet = impulse(unit, count: 1800)
        #expect(abs(wet[854].x - 0.87906736) < 1e-6)
        #expect(abs(wet[794].y - 0.23320268) < 1e-6)
        #expect(abs(wet[1651].y - 0.26316819) < 1e-6)
    }

    @Test func shortDelayUsesMonoInputAndKeepsTailAcrossUnrelatedUpdates() {
        let unit = GSChorusUnit()
        let references: [(Double, Int, Int, Float)] = [
            (32_000, 762, 1402, 0.99805206), (44_100, 1050, 1932, 0.86752141),
            (48_000, 1143, 2103, 0.99870056), (96_000, 2286, 4206, 0.99934983),
        ]
        for (rate, l, r, value) in references {
            unit.configure(sampleRate: rate)
            unit.setMacro(7)
            #expect(r <= unit.maxDelayFrames)
            for i in 0...r {
                if i == l / 2 { unit.setMacro(7) }
                let wet = unit.process(left: 0, right: i == 0 ? 1 : 0)
                if i == l { #expect(abs(wet.left - value / 2) < 1e-6) }
                if i == r { #expect(abs(wet.right - value / 2) < 1e-6) }
            }
            unit.reset()
            _ = unit.process(left: 1, right: -1)
            let silent = (0...r).allSatisfy { _ in unit.process(left: 0, right: 0) == (0, 0) }
            #expect(silent)
        }
    }

    @Test func conventionalMacrosUseGSWhenExplicitlyOverridden() {
        let unit = GSChorusUnit()
        unit.configure(sampleRate: 48_000)
        let references: [(UInt8, UInt8, Int, Float, Int, Float)] = [
            (0, 0, 1008, 0.30677554, 1052, 0.72209817),
            (1, 5, 724, 0.02179172, 864, 0.93826282),
            (2, 8, 721, 0.34702161, 868, 0.98769802),
            (3, 16, 579, 0.61403871, 699, 0.58477992),
        ]
        for (macro, feedback, l, lv, r, rv) in references {
            unit.setMacro(macro, feedback: feedback)
            let wet = impulse(unit, count: 1100)
            #expect(abs(wet[l].x - lv) < 1e-6)
            #expect(abs(wet[r].y - rv) < 1e-6)
            unit.setMacro(macro, feedback: 0xFF, delay: 0xFF, preLPF: 0xFF)
            #expect(impulse(unit, count: 1100).allSatisfy { $0 == .zero })
        }
    }

    @Test func parameterOverridesMatchReferenceIncludingZeroDelayAndLeftOnlyFeedback() {
        let unit = GSChorusUnit()
        unit.configure(sampleRate: 48_000)
        unit.setMacro(1, feedback: 115, delay: 0, preLPF: 7)
        let immediate = impulse(unit, count: 151)
        #expect(abs(immediate[0].x - 0.10551521) < 1e-6)
        #expect(abs(immediate[1].x - 0.16959430) < 1e-6)
        #expect(abs(immediate[149].y - 0.10816965) < 1e-6)

        unit.setMacro(6, rateHz: 127 * 0.122, depthMs: 44 / 3.2, feedback: 22, delay: 57, preLPF: 2)
        let sweep = impulse(unit, count: 1500)
        #expect(abs(sweep[652].x - 0.57287604) < 1e-6)
        #expect(abs(sweep[695].y - 0.51290357) < 1e-6)
        #expect(abs(sweep[1233].y - 0.09652352) < 1e-6)

        unit.setMacro(7, feedback: 0)
        let noEcho = impulse(unit, count: 3300)
        unit.setMacro(6)
        #expect(impulse(unit, count: 3300) == noEcho)
        unit.reset()
        unit.setMacro(6, feedback: 64)
        let echoes = impulse(unit, count: 3300)
        #expect(abs(echoes[2287].x - 0.49921772) < 1e-6)
        #expect(echoes[3247].y == echoes[2287].x)
    }

    @Test func renderMacroChangesAndResetAllocateNothing() {
        let unit = GSChorusUnit()
        unit.configure(sampleRate: 48_000)
        unit.setMacro(4)
        _ = impulse(unit, count: unit.maxDelayFrames)
        var energy: Float = 0
        RTAllocHook_begin()
        for macro in UInt8(0)...7 {
            unit.setMacro(macro, rateHz: 127 * 0.122, depthMs: 40, feedback: 127, delay: 127, preLPF: 7)
            for i in 0..<8 * unit.maxDelayFrames {
                let wet = unit.process(left: i % 128 == 0 ? 1 : 0, right: 0)
                energy += wet.left * wet.left
            }
            unit.reset()
        }
        let allocations = RTAllocHook_end()
        #expect(RTAllocHook_patchedSlots() > 0)
        #expect(allocations == 0)
        #expect(energy.isFinite && energy > 0)
    }
}
