// SPDX-License-Identifier: GPL-3.0-or-later

import CRTAllocHook
import Testing

@testable import MidiBackends

@Suite struct GSSystemDelayUnitTests {
    // Float32 impulse measurements: Bun, spessasus/spessasynth_core
    // 4a6935c3fedc48eb47b378d462e4bd26529c7779, setDelayMacro + DefaultGSDelay.process.
    private func impulse(
        _ unit: GSSystemDelayUnit, through end: Int, left: Float = 1, right: Float = 1
    ) -> [SIMD2<Float>]
    {
        (0...end).map { i in
            let wet = unit.process(left: i == 0 ? left : 0, right: i == 0 ? right : 0)
            return SIMD2(wet.left, wet.right)
        }
    }

    @Test func gsPresetTapTimingAndExplicitOverrides() {
        let unit = GSSystemDelayUnit()
        unit.configure(sampleRate: 48_000)
        unit.setMacro(8, soundCanvas: true)
        let wet = impulse(unit, through: 16_632)
        #expect(wet.firstIndex { $0.x != 0 } == 16_632)
        let preset = unit.reverbOutput
        unit.reset()
        unit.setParameter(0x53, value: 12)
        unit.setParameter(0x5A, value: 36)
        let custom = impulse(unit, through: 16_800)
        #expect(custom.firstIndex { $0.x != 0 } == 16_800)
        #expect(abs(unit.reverbOutput - 4 * preset) < 1e-6)
    }

    @Test func defaultIsWetOnlyAt340msAndFeedbackUsesThePreviousCenter() {
        let unit = GSSystemDelayUnit()
        let reference: [(rate: Int, first: Float, next: Float, second: Float, third: Float)] = [
            (44_100, 0.99078435, -0.002802351, 0.23995559, 0.05811424),
            (48_000, 0.99089819, -0.002575251, 0.23998316, 0.05812092),
            (96_000, 0.99154240, -0.001289300, 0.24013919, 0.05815871),
        ]
        for row in reference {
            unit.configure(sampleRate: Double(row.rate))
            let delay = row.rate * 340 / 1000
            let wet = impulse(unit, through: 3 * delay + 2)
            #expect(wet.firstIndex { $0 != .zero } == delay)
            #expect(wet.allSatisfy { $0.x == $0.y })
            #expect(abs(wet[delay].x - row.first) < 1e-6)
            #expect(abs(wet[delay + 1].x - row.next) < 1e-6)  // DC blocker
            #expect(abs(wet[2 * delay].x) < 1e-6)
            #expect(abs(wet[2 * delay + 1].x - row.second) < 1e-6)
            #expect(abs(wet[3 * delay + 2].x - row.third) < 1e-6)
        }
    }

    @Test func bothInputsFeedTheSameMonoDelay() {
        let unit = GSSystemDelayUnit()
        unit.configure(sampleRate: 8_000)
        let left = impulse(unit, through: 3_000, right: 0)
        unit.reset()
        let right = impulse(unit, through: 3_000, left: 0)
        #expect(left == right)
        #expect(left[2720].x == left[2720].y)
        #expect(abs(left[2720].x - 0.49225074) < 1e-6)
        unit.reset()
        #expect(impulse(unit, through: 3_000, right: -1).allSatisfy { $0 == .zero })
    }

    @Test func allMacrosMatchReferencePeaksThroughTheFirstRepeat() {
        let unit = GSSystemDelayUnit()
        unit.configure(sampleRate: 8_000)
        // Frame, left and right: include the first feedback peak, omit the DC filter tail.
        let peaks: [[(Int, Float, Float)]] = [
            [(2720, 0.9845015, 0.9845015), (5441, 0.2384340, 0.2384340)],
            [(4400, 0.9845015, 0.9845015), (8801, 0.2384340, 0.2384340)],
            [(8000, 0.9845015, 0.9845015), (16001, 0.1192170, 0.1192170)],
            [(1040, 0.9845015, 0.9845015), (2081, 0.1192170, 0.1192170)],
            [(2000, 0.9689975, 0), (4000, 0, 0.4651188), (6001, 0.1466744, 0)],
            [(2800, 0.9689975, 0), (5600, 0, 0.4651188), (8401, 0.1026721, 0)],
            [(4000, 0.9302377, 0), (8000, 0, 0.4961267), (12001, 0.1267267, 0)],
            [(1040, 0.9302377, 0), (2080, 0, 0.4961267), (3121, 0.1126460, 0)],
            [(2800, 0.8837258, 0), (5600, 0, 0.4651188), (8401, -0.0401301, 0)],
            [(5250, 0.9845015, 0), (6000, 0.7519420, 0.7519421), (8000, 0, 0.5193827),
             (11251, -0.3576509, 0)],
        ]
        for (macro, expected) in peaks.enumerated() {
            unit.reset()
            unit.setMacro(UInt8(macro))
            #expect(unit.reverbSend == (macro == 8 ? Float(36) / 128 : 0))
            let wet = impulse(unit, through: expected.last!.0)
            let frames = wet.indices.filter { max(abs(wet[$0].x), abs(wet[$0].y)) > 0.025 }
            #expect(frames == expected.map { $0.0 })
            for (frame, left, right) in expected {
                #expect(abs(wet[frame].x - left) < 1e-6)
                #expect(abs(wet[frame].y - right) < 1e-6)
            }
            #expect(abs(unit.reverbOutput - (macro == 8 ? -0.0112866 : 0)) < 1e-6)
        }
    }

    @Test func centerTimeCodesFollowAllSegmentsAndInvalidWritesAreIgnored() {
        let unit = GSSystemDelayUnit()
        unit.configure(sampleRate: 10_000)
        let times: [(UInt8, Int)] = [
            (1, 1), (0x14, 20), (0x23, 50), (0x2D, 100), (0x37, 200),
            (0x46, 500), (0x50, 1000), (0x5A, 2000), (0x61, 3400),
            (0x69, 5000), (0x73, 10_000),
        ]
        for (code, frames) in times {
            unit.reset()
            unit.setParameter(0x52, value: code)
            unit.setParameter(0x52, value: 0)
            unit.setParameter(0x52, value: 0x74)
            unit.setMacro(10)
            let wet = impulse(unit, through: frames)
            #expect(wet.firstIndex { $0 != .zero } == frames)
        }
    }

    @Test func ratiosAreIn24thsCappedAtOneSecondAndFeedbackUsesTheMutedCenter() {
        let unit = GSSystemDelayUnit()
        unit.configure(sampleRate: 8_000)
        unit.setParameter(0x52, value: 0x5C)  // 240 ms
        unit.setParameter(0x53, value: 1)  // 10 ms
        unit.setParameter(0x54, value: 120)  // 1200 ms → 1000 ms
        unit.setParameter(0x55, value: 0)
        unit.setParameter(0x56, value: 127)
        unit.setParameter(0x57, value: 64)
        unit.setParameter(0x58, value: 127)
        unit.setParameter(0x59, value: 32)  // -32, inverted
        unit.setParameter(0x5A, value: 127)
        let wet = impulse(unit, through: unit.maxDelayFrames)
        #expect(unit.reverbSend == Float(127) / 128)
        #expect(abs(wet[80].x - 1.9536202) < 1e-6)
        #expect(abs(wet[1920].x) < 1e-6)
        #expect(abs(wet[2001].x + 0.9462848) < 1e-6)
        #expect(wet.firstIndex { $0.y != 0 } == 8000)
        #expect(abs(wet[8000].y - 0.9845015) < 1e-6)
        #expect(abs(unit.reverbOutput - 0.4922295) < 1e-6)
        unit.reset()
        unit.setParameter(0x59, value: 64)
        let oneShot = impulse(unit, through: 10_000)
        let peaks = oneShot.indices.filter { max(abs(oneShot[$0].x), abs(oneShot[$0].y)) > 0.04 }
        #expect(peaks == [80, 8000])
    }

    @Test func feedbackEndpointsStayBelowUnity() {
        let unit = GSSystemDelayUnit()
        unit.configure(sampleRate: 8_000)
        let cases: [(UInt8, Float)] = [(0, -0.9537358), (64, 0), (127, 0.9388337)]
        for (value, peak) in cases {
            unit.reset()
            unit.setParameter(0x59, value: value)
            let wet = impulse(unit, through: 5441)
            #expect(abs(wet[5441].x - peak) < 1e-6)
        }
    }

    @Test func reverbTakesBothSidesAndCenterOnceBeforeDelayLevel() {
        let unit = GSSystemDelayUnit()
        unit.configure(sampleRate: 8_000)
        unit.setParameter(0x53, value: 24)
        unit.setParameter(0x54, value: 24)
        unit.setParameter(0x56, value: 96)
        unit.setParameter(0x57, value: 48)
        unit.setParameter(0x58, value: 0)
        unit.setParameter(0x5A, value: 100)
        let wet = impulse(unit, through: 2720)
        #expect(wet.allSatisfy { $0 == .zero })
        #expect(abs(unit.reverbOutput - 1.6412396) < 1e-6)
        _ = unit.process(left: 0, right: 0)
        #expect(abs(unit.reverbOutput + 0.02542785) < 1e-6)
        unit.setParameter(0x5A, value: 0)
        _ = unit.process(left: 0, right: 0)
        #expect(unit.reverbOutput == 0)
    }

    @Test func onlyChangingCenterTimeClearsTheDelayLine() {
        let unit = GSSystemDelayUnit()
        unit.configure(sampleRate: 8_000)
        unit.setMacro(5)
        _ = impulse(unit, through: 100)
        unit.setMacro(8)  // Same center time, new gains.
        unit.setParameter(0x52, value: 109)
        for _ in 101..<2800 { _ = unit.process(left: 0, right: 0) }
        #expect(abs(unit.process(left: 0, right: 0).left - 0.8837258) < 1e-6)
        unit.setParameter(0x52, value: 115)
        let noOldEcho = (0..<4_000).allSatisfy { _ in
            unit.process(left: 0, right: 0) == (0, 0)
        }
        #expect(noOldEcho)
    }

    @Test func resetClearsFilterAndRingButPreservesControls() {
        let unit = GSSystemDelayUnit()
        unit.configure(sampleRate: 48_000)
        unit.setParameter(0x50, value: 8)
        unit.setParameter(0x51, value: 7)
        let first = impulse(unit, through: 16_802)
        #expect(abs(first[16_800].x - 0.09462421) < 1e-6)
        #expect(abs(first[16_801].x - 0.06740033) < 1e-6)
        #expect(abs(first[16_802].x - 0.06146803) < 1e-6)
        _ = unit.process(left: 1, right: 1)
        unit.reset()
        #expect(unit.reverbSend == Float(36) / 128)
        #expect(unit.reverbOutput == 0)
        let silent = (0...unit.maxDelayFrames).allSatisfy { _ in
            unit.process(left: 0, right: 0) == (0, 0)
        }
        #expect(silent)
        #expect(impulse(unit, through: 16_802) == first)
    }

    @Test func macroAndParameterChangesRenderAndResetAllocateNothing() {
        let unit = GSSystemDelayUnit()
        unit.configure(sampleRate: 8_000)
        var energy: Float = 0
        RTAllocHook_begin()
        for macro in UInt8(0)...9 {
            unit.setMacro(macro)
            unit.setParameter(0x51, value: 3)
            for frame in 0...2 * unit.maxDelayFrames {
                let wet = unit.process(left: frame == 0 ? 1 : 0, right: 0)
                energy += wet.left * wet.left + wet.right * wet.right
                energy += unit.reverbOutput * unit.reverbOutput
            }
            unit.reset()
        }
        let allocations = RTAllocHook_end()
        #expect(RTAllocHook_patchedSlots() > 0)
        #expect(allocations == 0)
        #expect(energy.isFinite && energy > 0)
    }
}
