// SPDX-License-Identifier: GPL-3.0-or-later
// E15: per-port effects + smoothed gain acceptance (§5.2 §7.2, §9.2).
//
// NOTE (test placement): this file lives in MidiCompatTests per
// IMPLEMENTATION_PLAN E15 (it imports MidiBackends; see Package.swift).

import Foundation
import MidiBackends
import MidiCompat
import MidiEngineCore
import Testing

private let rate = 48_000.0
private let block = 512

private func makeUnit() -> PortEffectsUnit {
    let unit = PortEffectsUnit()
    unit.configure(sampleRate: rate, maxBlockFrames: 4096)
    return unit
}

private func params(
    reverb: EffectParameters.ReverbType = .off,
    reverbLevel: Float = 0,
    reverbTime: Float = 0.7,
    chorusLevel: Float = 0,
    chorusRateHz: Float = 0.9,
    chorusDepthMs: Float = 1.8,
    delayLevel: Float = 0,
    delayTimeMs: Float = 300,
    delayFeedback: Float = 0.35
) -> EffectParameters {
    EffectParameters(
        reverbType: reverb, reverbLevel: reverbLevel, reverbTime: reverbTime,
        chorusLevel: chorusLevel, chorusRateHz: chorusRateHz, chorusDepthMs: chorusDepthMs,
        delayLevel: delayLevel, delayTimeMs: delayTimeMs, delayFeedback: delayFeedback
    )
}

/// Feeds stereo dry on one channel and mixes; returns the stereo out.
private func renderBlock(
    unit: PortEffectsUnit, channel: UInt8 = 0, left: [Float], right: [Float]
) -> (outL: [Float], outR: [Float]) {
    precondition(left.count == right.count)
    var outL = [Float](repeating: 0, count: left.count)
    var outR = [Float](repeating: 0, count: left.count)
    left.withUnsafeBufferPointer { l in
        right.withUnsafeBufferPointer { r in
            unit.addChannelDry(
                channel: channel, left: l.baseAddress!, right: r.baseAddress!, count: left.count
            )
        }
    }
    outL.withUnsafeMutableBufferPointer { l in
        outR.withUnsafeMutableBufferPointer { r in
            unit.mix(intoLeft: l.baseAddress!, intoRight: r.baseAddress!, count: left.count)
        }
    }
    return (outL, outR)
}

/// Mixes with no new input (tails ring from the lines).
private func renderTail(unit: PortEffectsUnit, count: Int = block) -> (outL: [Float], outR: [Float])
{
    var outL = [Float](repeating: 0, count: count)
    var outR = [Float](repeating: 0, count: count)
    outL.withUnsafeMutableBufferPointer { l in
        outR.withUnsafeMutableBufferPointer { r in
            unit.mix(intoLeft: l.baseAddress!, intoRight: r.baseAddress!, count: count)
        }
    }
    return (outL, outR)
}

@Suite struct PortEffectsUnitTests {
    /// 5 ms 1.0→0.0 ramp: bounded, monotonic, settled, stepless — including a
    /// mid-ramp retrigger (no jump from the current value).
    @Test func smoothedGainRampsWithoutSteps() {
        var gain = LinearSmoothedGain(value: 1.0, sampleRate: rate)
        gain.setTarget(0)
        var values: [Float] = []
        for _ in 0..<300 { values.append(gain.next()) }
        #expect(values.allSatisfy { $0 >= 0 && $0 <= 1 })
        for i in 1..<values.count {
            #expect(values[i] <= values[i - 1])  // monotonic (never increases)
        }
        #expect(abs(values[239]) < 1e-6)  // settled after 240 samples (5 ms)
        #expect(gain.isSettled)
        var maxDelta: Float = 0
        for i in 1..<values.count {
            maxDelta = max(maxDelta, abs(values[i] - values[i - 1]))
        }
        #expect(maxDelta < 0.01)  // steps ≈ 1/240; a jump would be ~1.0
        // Retrigger mid-ramp: continuity preserved, ends exactly at target.
        var gain2 = LinearSmoothedGain(value: 1.0, sampleRate: rate)
        gain2.setTarget(0)
        for _ in 0..<100 { _ = gain2.next() }
        gain2.setTarget(1.0)
        var values2: [Float] = []
        for _ in 0..<300 { values2.append(gain2.next()) }
        var maxDelta2: Float = 0
        for i in 1..<values2.count {
            maxDelta2 = max(maxDelta2, abs(values2[i] - values2[i - 1]))
        }
        #expect(maxDelta2 < 0.01)
        #expect(abs(values2.last! - 1.0) < 1e-6)
        #expect(values2.allSatisfy { $0 >= 0 && $0 <= 1 })
        // Chunk advance matches sample stepping (within float rounding).
        var stepped = LinearSmoothedGain(value: 0, sampleRate: rate)
        var chunked = LinearSmoothedGain(value: 0, sampleRate: rate)
        stepped.setTarget(1.0)
        chunked.setTarget(1.0)
        for _ in 0..<100 { _ = stepped.next() }
        chunked.advance(by: 100)
        #expect(abs(stepped.current - chunked.current) < 1e-6)
    }

    /// §9.2: impulse on channel A (delay send 1.0) + impulse on channel B
    /// (send 0) — the 100 ms echo carries ONLY A (1.0, not 2.0); both drys
    /// sum at sample 0 (2.0).
    @Test func delayWetReflectsOnlySendingChannel() {
        let unit = makeUnit()
        unit.updateParameters(
            params(delayLevel: 1.0, delayTimeMs: 100, delayFeedback: 0)
        )
        unit.setChannelSend(channel: 0, reverb: 0, chorus: 0, delay: 1.0)  // A
        unit.setChannelSend(channel: 1, reverb: 0, chorus: 0, delay: 0)  // B
        var impulse = [Float](repeating: 0, count: block)
        impulse[0] = 1.0
        var out: [Float] = []
        impulse.withUnsafeBufferPointer { l in
            impulse.withUnsafeBufferPointer { r in
                unit.addChannelDry(
                    channel: 0, left: l.baseAddress!, right: r.baseAddress!, count: block
                )
                unit.addChannelDry(
                    channel: 1, left: l.baseAddress!, right: r.baseAddress!, count: block
                )
            }
        }
        var first = [Float](repeating: 0, count: block)
        var firstR = [Float](repeating: 0, count: block)
        first.withUnsafeMutableBufferPointer { l in
            firstR.withUnsafeMutableBufferPointer { r in
                unit.mix(intoLeft: l.baseAddress!, intoRight: r.baseAddress!, count: block)
            }
        }
        out.append(contentsOf: first)
        for _ in 1..<12 {
            out.append(contentsOf: renderTail(unit: unit).outL)
        }
        #expect(abs(out[0] - 2.0) < 1e-6)  // both drys, no wet yet
        #expect(abs(out[4800] - 1.0) < 1e-4)  // A's echo only (B never entered)
    }

    @Test(arguments: [UInt8(6), 7])
    func gsReverbDelayEchoesOnlyCC91WithoutStealingSystemDelay(macro: UInt8) {
        let unit = makeUnit()
        let mapper = EffectMacroMapper()
        var effect = params(
            reverb: .hall, reverbLevel: 1, delayLevel: 1, delayTimeMs: 100, delayFeedback: 0)
        unit.snapParameters(effect)
        unit.snapChannelSend(channel: 0, reverb: 1, chorus: 0, delay: 0)  // CC91 only
        unit.snapChannelSend(channel: 1, reverb: 0, chorus: 0, delay: 1)  // CC94 only
        _ = renderTail(unit: unit)
        effect = mapper.apply(.gsReverbMacro(macro), onto: effect).0
        effect = mapper.apply(.gsReverbLevel(32), onto: effect).0
        unit.updateParameters(effect)

        var impulse = [Float](repeating: 0, count: block)
        impulse[0] = 1
        var out = renderBlock(unit: unit, channel: 0, left: impulse, right: impulse).outL
        impulse[0] = 0.25
        out += renderBlock(unit: unit, channel: 1, left: impulse, right: impulse).outL
        let reverbEcho = 5_396  // full tap of 6 and early left tap of 7 at 48 kHz
        while out.count <= block + reverbEcho {
            out += renderTail(unit: unit).outL
        }
        #expect(out[1..<block].allSatisfy { abs($0) < 1e-6 })
        #expect(abs(out[4_800]) < 1e-6)  // CC91 must not feed the System Delay
        #expect(abs(out[block + 4_800] - 0.25) < 1e-4)
        #expect(abs(out[reverbEcho] - 0.49935028) < 1e-6)  // Level 32, after the DC blocker
        #expect(abs(out[block + reverbEcho] + 0.00034330825) < 1e-7)  // filter tail only, no CC94
    }

    @Test(arguments: [UInt8(6), 7])
    func gsDelayImpulseStaysCenteredOrAlternatesAcrossSilentBlocks(macro: UInt8) {
        let unit = makeUnit()
        let mapper = EffectMacroMapper()
        let fx = mapper.apply(.gsReverbMacro(macro), onto: .powerOnDefault).0
        unit.snapParameters(fx)
        unit.snapChannelSend(channel: 0, reverb: 1, chorus: 0, delay: 0)
        _ = renderBlock(unit: unit, left: [1], right: [1])
        // Disconnect new input and change the return, without cutting the tail.
        unit.setChannelSend(channel: 0, reverb: 0, chorus: 0, delay: 0)
        unit.updateParameters(mapper.apply(.gsReverbLevel(32), onto: fx).0)

        let period = macro == 6 ? 5_396 : 10_772
        var left: [Float] = [0]
        var right: [Float] = [0]
        while left.count <= 3 * period {
            let tail = renderTail(unit: unit)
            left += tail.outL
            right += tail.outR
        }
        #expect(left[..<5_396].allSatisfy { $0 == 0 })
        #expect(right[..<period].allSatisfy { $0 == 0 })
        if macro == 6 { #expect(left == right) }
        // Unit-impulse peaks from DefaultGSReverb after setReverbMacro, scaled to Level 32.
        let peaks: [Float] = macro == 6
            ? [0.99870056, -0.30714005, 0.09445775] : [0.99870056, -0.24571204, 0.06045296]
        for (i, peak) in peaks.enumerated() {
            #expect(abs(left[5_396 + i * period] - peak / 2) < 1e-6)
            #expect(abs(right[(i + 1) * period] - peak / 2) < 1e-6)
        }
    }

    @Test func gsDelayScalesEachTapAtTheHostRate() {
        // Offline Bun: spessasus/spessasynth_core 4a6935c3, processor.ts + reverb.ts.
        let measured: [(Double, Int, Int, Float, Float)] = [
            (32_000, 3_597, 7_181, 0.99805206, -0.00388824),
            (44_100, 4_957, 9_896, 0.99858582, -0.00282442),
            (96_000, 10_791, 21_543, 0.99934983, -0.00129945),
        ]
        for (sampleRate, left, right, first, second) in measured {
            let unit = PortEffectsUnit()
            unit.configure(sampleRate: sampleRate, maxBlockFrames: right + 2)
            let fx = EffectMacroMapper().apply(.gsReverbMacro(7), onto: .powerOnDefault).0
            unit.snapParameters(fx)
            unit.snapChannelSend(channel: 0, reverb: 1, chorus: 0, delay: 0)
            _ = renderBlock(unit: unit, left: [1], right: [1])
            let tail = renderTail(unit: unit, count: right + 1)
            #expect(tail.outL.firstIndex(where: { $0 != 0 }) == left - 1)
            #expect(tail.outR.firstIndex(where: { $0 != 0 }) == right - 1)
            #expect(abs(tail.outL[left - 1] - first) < 1e-6)
            #expect(abs(tail.outR[right - 1] - first) < 1e-6)
            #expect(abs(tail.outL[left] - second) < 1e-7)
        }
    }

    @Test func gsReverbPreLPFFiltersInputNotFeedback() {
        // SpessaSynth Core 4a6935c3 DefaultGSReverb: Character 6, Time 0, Feedback 40, Pre-LPF 7.
        let measured: [(Double, Int, Float, Float, Float)] = [
            (32_000, 13, 0.12475651, 0.10867592, -0.01948792),
            (44_100, 18, 0.10957805, 0.08173260, -0.02014793),
            (48_000, 20, 0.10624474, 0.07567757, -0.02075796),
            (96_000, 39, 0.08689999, 0.03955874, -0.02044460),
        ]
        for (rate, tap, first, second, repeatTap) in measured {
            let unit = PortEffectsUnit()
            unit.configure(sampleRate: rate, maxBlockFrames: block)
            var fx = EffectMacroMapper().apply(.gsReverbMacro(6), onto: .fluidSynthDefault).0
            fx.gsReverbTime = 0
            fx.gsReverbPreLPF = 7
            unit.snapParameters(fx)
            unit.snapChannelSend(channel: 0, reverb: 1, chorus: 0, delay: 0)
            let dry = renderBlock(unit: unit, left: [1], right: [1])
            #expect(dry.outL == [1] && dry.outR == [1])
            unit.updateParameters(fx)  // A repeated write must not clear the filter tail.
            let tail = renderTail(unit: unit).outL
            #expect(abs(tail[tap - 1] - first) < 1e-6)
            #expect(abs(tail[tap] - second) < 1e-6)
            #expect(abs(tail[2 * tap - 1] - repeatTap) < 1e-6)
        }
    }

    @Test func gsPlatePreLPFLeavesDryUntouchedAndResetsHistory() throws {
        let unit = makeUnit()
        var fx = params(reverb: .plate, reverbLevel: 1)
        func impulse(_ lpf: UInt8) -> [Float] {
            unit.reset()
            fx.gsReverbPreLPF = lpf
            unit.snapParameters(fx)
            unit.snapChannelSend(channel: 0, reverb: 1, chorus: 0, delay: 0)
            let dry = renderBlock(unit: unit, left: [0.75], right: [0.25])
            #expect(dry.outL == [0.75] && dry.outR == [0.25])
            return renderTail(unit: unit, count: 2048).outL
        }
        let plain = impulse(0)
        let filtered = impulse(7)
        let onset = try #require(plain.firstIndex { $0 != 0 })
        #expect(abs(filtered[onset] / plain[onset] - 5.0 / 47) < 1e-6)
        _ = renderBlock(unit: unit, left: [1], right: [1])
        #expect(impulse(7) == filtered)
    }

    @Test func gsTimeAndFeedbackRetargetTheRingingLine() {
        let unit = makeUnit()
        let mapper = EffectMacroMapper()
        var fx = mapper.apply(.gsReverbMacro(7), onto: .fluidSynthDefault).0
        unit.snapParameters(fx)
        unit.snapChannelSend(channel: 0, reverb: 1, chorus: 0, delay: 0)
        _ = renderBlock(unit: unit, left: [1], right: [1])
        fx = mapper.apply(.gsReverbTime(127), onto: fx).0
        fx = mapper.apply(.gsReverbDelayFeedback(127), onto: fx).0
        unit.updateParameters(fx)
        var left: [Float] = [0], right: [Float] = [0]
        while right.count <= 3 * 21_356 {
            let tail = renderTail(unit: unit)
            left += tail.outL
            right += tail.outR
        }
        #expect(left.firstIndex(where: { $0 != 0 }) == 10_688)
        #expect(right.firstIndex(where: { $0 != 0 }) == 21_356)
        #expect(abs(right[42_712] + 0.72945762) < 1e-6)
        #expect(abs(right[64_068] - 0.53280079) < 1e-6)
    }

    @Test func gsMinimumTimeAndZeroFeedbackKeepTheInputFilterTail() {
        let unit = makeUnit()
        let mapper = EffectMacroMapper()
        var fx = mapper.apply(.gsReverbMacro(6), onto: .fluidSynthDefault).0
        fx = mapper.apply(.gsReverbTime(0), onto: fx).0
        fx = mapper.apply(.gsReverbDelayFeedback(0), onto: fx).0
        fx = mapper.apply(.gsReverbLevel(127), onto: fx).0
        unit.snapParameters(fx)
        unit.snapChannelSend(channel: 0, reverb: 1, chorus: 0, delay: 0)
        _ = renderBlock(unit: unit, left: [1], right: [1])
        let tail = renderTail(unit: unit)
        #expect(tail.outL.firstIndex(where: { $0 != 0 }) == 19)
        #expect(abs(tail.outL[19] - 1.98179638) < 1e-6)
        #expect(abs(tail.outL[39] + 0.0024703175 * 127 / 64) < 1e-7)
        _ = renderTail(unit: unit)
        #expect(renderTail(unit: unit).outL[0] < -0.0001)
    }

    @Test func manualDelayKeepsIndependentPositiveDampedFeedback() {
        let unit = makeUnit()
        var fx = params(reverb: .delay, reverbLevel: 1)
        fx.reverbDelayTimeMs = 2
        fx.reverbDelayFeedback = 0.5
        unit.snapParameters(fx)
        unit.snapChannelSend(channel: 0, reverb: 1, chorus: 0, delay: 0)
        _ = renderBlock(unit: unit, left: [1], right: [1])
        let tail = renderTail(unit: unit)
        #expect(tail.outL == tail.outR)
        #expect(tail.outL[95] == 1 && tail.outL[96] == 0)
        #expect(abs(tail.outL[191] - 0.15) < 1e-6)
    }

    @Test func gsPanningDelaySwitchAndResetDiscardBothPendingEchoes() {
        let mapper = EffectMacroMapper()
        var panning = mapper.apply(.gsReverbMacro(7), onto: .powerOnDefault).0
        panning = mapper.apply(.gsReverbTime(1), onto: panning).0  // L 104, R 188 frames
        let centered = mapper.apply(.gsReverbCharacter(6), onto: panning).0
        let unit = makeUnit()
        for reset in [false, true] {
            unit.snapParameters(panning)
            unit.snapChannelSend(channel: 0, reverb: 1, chorus: 0, delay: 0)
            var pulse = [Float](repeating: 0, count: 105)
            pulse[0] = 1
            pulse[48] = 1
            let first = renderBlock(unit: unit, left: pulse, right: pulse)
            #expect(abs(first.outL[104] - 0.99870056) < 1e-6 && first.outR[104] == 0)
            // The first pulse still has a right tap pending; the second has both.
            if reset {
                unit.reset()
            } else {
                unit.updateParameters(centered)
            }
            unit.updateParameters(panning)
            let next = renderBlock(unit: unit, left: [0], right: [0])
            #expect(next.outL == [0] && next.outR == [0])
            let tail = renderTail(unit: unit)
            #expect(tail.outL.allSatisfy { $0 == 0 } && tail.outR.allSatisfy { $0 == 0 })
        }
    }

    /// §9.2: two units with different reverb types neither share state nor
    /// sound alike — room decays markedly faster than hall.
    @Test func reverbTypesAreIndependent() {
        func tail(type: EffectParameters.ReverbType) -> [Float] {
            let unit = makeUnit()
            unit.updateParameters(params(reverb: type, reverbLevel: 1.0))
            unit.setChannelSend(channel: 0, reverb: 1.0, chorus: 0, delay: 0)
            var impulse = [Float](repeating: 0, count: block)
            impulse[0] = 1.0
            var out = renderBlock(unit: unit, left: impulse, right: impulse).outL
            for _ in 1..<141 {  // ~1.5 s total
                out.append(contentsOf: renderTail(unit: unit).outL)
            }
            return out
        }
        let room = tail(type: .room)
        let hall = tail(type: .hall)
        func energy(_ s: [Float], from: Int, to: Int) -> Float {
            s[from..<to].reduce(0) { $0 + $1 * $1 }
        }
        let roomLate = energy(room, from: 24000, to: 48000)
        let hallLate = energy(hall, from: 24000, to: 48000)
        #expect(roomLate > 0)  // both ring…
        #expect(hallLate > 0)
        #expect(roomLate < hallLate * 0.5)  // …but room dies markedly faster
        #expect(room != hall)  // independent state + params (never identical)
    }

    @Test func selectingEffectsWithoutSendsStaysDryAcrossReset() {
        let unit = makeUnit()
        let fx = params(reverb: .hall, reverbLevel: 1, chorusLevel: 1, delayLevel: 1, delayTimeMs: 20)
        let left = [Float](repeating: 0.5, count: block)
        let right = [Float](repeating: -0.125, count: block)
        for _ in 0..<2 {
            unit.snapParameters(fx)
            for channel in UInt8(0)..<16 {
                let audio = renderBlock(unit: unit, channel: channel, left: left, right: right)
                #expect(audio.outL == left && audio.outR == right)
            }
            for _ in 0..<8 {
                let tail = renderTail(unit: unit)
                #expect(tail.outL.allSatisfy { $0 == 0 } && tail.outR.allSatisfy { $0 == 0 })
            }
            unit.snapChannelSend(channel: 15, reverb: 1, chorus: 1, delay: 1)
            _ = renderBlock(unit: unit, channel: 15, left: left, right: right)
            unit.reset()
        }
    }

    @Test func disabledEffectsDoNotStoreEarlierNotes() {
        let unit = makeUnit()
        unit.snapParameters(params())
        unit.setChannelSend(channel: 0, reverb: 1, chorus: 1, delay: 1)
        let signal = [Float](repeating: 0.25, count: block)
        _ = renderBlock(unit: unit, left: signal, right: signal)
        unit.updateParameters(
            params(reverb: .hall, reverbLevel: 1, chorusLevel: 1, delayLevel: 1, delayTimeMs: 20)
        )
        var peak: Float = 0
        for _ in 0..<10 {
            let tail = renderTail(unit: unit)
            peak = max(peak, tail.outL.map(abs).max()!, tail.outR.map(abs).max()!)
        }
        #expect(peak == 0)
    }

    @Test func zeroSendImmediatelyRejectsNewNotesButKeepsOldEcho() {
        let unit = makeUnit()
        unit.snapParameters(params(delayLevel: 1, delayTimeMs: 20, delayFeedback: 0))
        unit.setChannelSend(channel: 0, reverb: 0, chorus: 0, delay: 1)
        var pulse = [Float](repeating: 0, count: block)
        pulse[0] = 1
        _ = renderBlock(unit: unit, left: pulse, right: pulse)
        unit.setChannelSend(channel: 0, reverb: 0, chorus: 0, delay: 0)
        let next = renderBlock(unit: unit, left: pulse, right: pulse)
        #expect(next.outL[0] == 1)
        #expect(abs(next.outL[960 - block] - 1) < 0.001)
        let tail = renderTail(unit: unit)
        #expect(tail.outL[960 - block] == 0)
    }

    @Test func resetThenSilenceMatchesFreshParameterRamps() {
        let reused = makeUnit()
        let fx = params(delayLevel: 1, delayTimeMs: 1, delayFeedback: 0)
        reused.snapParameters(fx)
        reused.reset()
        func response(_ unit: PortEffectsUnit) -> [Float] {
            _ = renderTail(unit: unit)
            unit.updateParameters(fx)
            unit.snapChannelSend(channel: 0, reverb: 0, chorus: 0, delay: 1)
            var pulse = [Float](repeating: 0, count: block)
            pulse[0] = 1
            return renderBlock(unit: unit, left: pulse, right: pulse).outL
        }
        let actual = response(reused)
        let fresh = response(makeUnit())
        #expect(actual == fresh)
    }

    @Test func tailAdvancesReturnFadeOnlyOnce() {
        let unit = makeUnit()
        var fx = params(delayLevel: 1, delayTimeMs: 12, delayFeedback: 0)
        unit.snapParameters(fx)
        unit.snapChannelSend(channel: 0, reverb: 0, chorus: 0, delay: 1)
        var pulse = [Float](repeating: 0, count: block)
        pulse[0] = 1
        _ = renderBlock(unit: unit, left: pulse, right: pulse)
        fx.delayLevel = 0
        unit.updateParameters(fx)
        let tail = renderTail(unit: unit)
        // 12 ms = 576 samples; the echo lands on step 65 of the 240-step fade.
        #expect(abs(tail.outL[64] - (1 - Float(65) / 240)) < 0.0001)
    }

    @Test func feedbackFadeKeepsEchoWrittenDuringRamp() {
        let unit = makeUnit()
        var fx = params(reverb: .delay, delayLevel: 1, delayTimeMs: 20, delayFeedback: 0.8)
        fx.reverbDelayTimeMs = 1
        fx.reverbDelayFeedback = 0
        unit.snapParameters(fx)
        unit.snapChannelSend(channel: 0, reverb: 0, chorus: 0, delay: 1)
        var pulse = [Float](repeating: 0, count: 64)
        pulse[0] = 1
        _ = renderBlock(unit: unit, left: pulse, right: pulse)
        for _ in 1..<15 { _ = renderTail(unit: unit, count: 64) }
        fx.delayFeedback = 0
        unit.updateParameters(fx)
        let first = renderTail(unit: unit, count: 64)
        #expect(abs(first.outL[0] - 1) < 0.001)
        for _ in 16..<30 { _ = renderTail(unit: unit, count: 64) }
        let second = renderTail(unit: unit, count: 64)
        // First ramp step: 0.3 damping × 0.8 feedback × 239/240.
        #expect(abs(second.outL[0] - 0.239) < 0.001)
    }

    @Test func shortEchoSettingsDoNotTruncateChorus() {
        let unit = makeUnit()
        var fx = params(
            reverb: .delay, chorusLevel: 1, chorusDepthMs: 0, delayTimeMs: 1, delayFeedback: 0)
        fx.reverbDelayTimeMs = 1
        fx.reverbDelayFeedback = 0
        unit.snapParameters(fx)
        unit.snapChannelSend(channel: 0, reverb: 0, chorus: 1, delay: 0)
        var pulse = [Float](repeating: 0, count: 64)
        pulse[0] = 1
        _ = renderBlock(unit: unit, left: pulse, right: pulse)
        for _ in 0..<4 { _ = renderTail(unit: unit, count: 64) }
        let tail = renderTail(unit: unit, count: 64)
        #expect(abs(tail.outL[336 - 320] - 1) < 0.001)
    }

    @Test func idleTailCleanupPreservesExplicitSends() {
        let unit = makeUnit()
        unit.updateParameters(params(reverbTime: 0, delayLevel: 1, delayTimeMs: 20, delayFeedback: 0))
        unit.setChannelSend(channel: 0, reverb: 0, chorus: 0, delay: 1)
        var impulse = [Float](repeating: 0, count: block)
        impulse[0] = 1
        _ = renderBlock(unit: unit, left: impulse, right: impulse)
        for _ in 0..<80 { _ = renderTail(unit: unit, count: 4096) }
        _ = renderBlock(unit: unit, left: impulse, right: impulse)
        let echo = renderTail(unit: unit)
        #expect(abs(echo.outL[960 - block] - 1) < 0.001)
    }

    /// A system reset ends the previous song's tails immediately.
    @Test func resetClearsTails() {
        let unit = makeUnit()
        unit.updateParameters(params(reverb: .hall, reverbLevel: 1.0))
        unit.setChannelSend(channel: 0, reverb: 1.0, chorus: 0, delay: 0)
        var impulse = [Float](repeating: 0, count: block)
        impulse[0] = 1.0
        _ = renderBlock(unit: unit, left: impulse, right: impulse)
        var ringing: Float = 0
        for _ in 0..<10 {
            let tail = renderTail(unit: unit).outL
            ringing = max(ringing, tail.map { abs($0) }.max() ?? 0)
        }
        #expect(ringing > 0.001)  // tail was genuinely ringing
        unit.reset()
        let cleared = renderTail(unit: unit).outL
        #expect(cleared.allSatisfy { abs($0) < 1e-6 })  // immediate silence
    }

    /// Chorus LFO modulates over time: a 440 Hz sine renders differently at
    /// LFO-opposed instants (same dry phase 220 cycles apart, wet differs).
    /// FX-off rendering is bit-transparent (dry passes untouched).
    @Test func chorusModulatesOverTime() {
        let omega: Float = 2 * Float.pi * 440 / Float(rate)
        func sine(phase0: Float, count: Int) -> [Float] {
            var out: [Float] = []
            out.reserveCapacity(count)
            for i in 0..<count {
                out.append(0.5 * sin(phase0 + omega * Float(i)))
            }
            return out
        }
        let unit = makeUnit()
        unit.updateParameters(params(chorusLevel: 1.0, chorusRateHz: 1.0, chorusDepthMs: 2.0))
        unit.setChannelSend(channel: 0, reverb: 0, chorus: 1.0, delay: 0)
        var out: [Float] = []
        var phase: Float = 0
        for _ in 0..<50 {
            let s = sine(phase0: phase, count: block)
            phase += 2 * Float.pi * 440 * Float(block) / Float(rate)
            out.append(contentsOf: renderBlock(unit: unit, left: s, right: s).outL)
        }
        // Sample 0 vs 24000: same sine phase (220 cycles), opposed LFO (π).
        let dry0: Float = 0.5 * sin(0)
        let dry24000: Float = 0.5 * sin(2 * Float.pi * 440 * 24000 / Float(rate))
        // Float arg-reduction on 2π×220 leaves ~1e-4 rad error; 1e-3 still proves
        // phase alignment (one sample step is ~0.03).
        #expect(abs(dry0 - dry24000) < 1e-3)  // test-signal sanity
        let wet0 = out[0] - dry0
        let wet24000 = out[24000] - dry24000
        #expect(abs(wet0 - wet24000) > 0.01)  // vibrato moved the wet tap
        // FX-off transparency on a separate unit.
        let dry = makeUnit()
        dry.updateParameters(params())
        dry.setChannelSend(channel: 0, reverb: 0, chorus: 0, delay: 0)
        let s = sine(phase0: 0, count: block)
        let rendered = renderBlock(unit: dry, left: s, right: s).outL
        for i in 0..<block {
            #expect(abs(rendered[i] - s[i]) < 1e-6)
        }
    }
}
