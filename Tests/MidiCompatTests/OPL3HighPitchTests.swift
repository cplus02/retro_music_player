// SPDX-License-Identifier: GPL-3.0-or-later
// High-pitch octave fold for OPL3RegisterPlan: notes above the
// block-7/fnum-1023 ceiling (~MIDI 114.8) fold down by octaves and
// each operator multiplier doubles physically where representable,
// so pitch is kept; saturated (15x-capped) operators are mistuned,
// not pitch-preserved. Pure-helper contract for the backend below,
// plus rendered-audio acceptance through YMF262Backend: notes above
// the ceiling must sound at the requested pitch, and bending back
// across the boundary must restore the unfolded pitch (fold state
// is derived from the current effective note, never stuck).
// Saturated operators are mistuned by design and are not asserted
// at the audio level — the 1x-multiplier synth fixture's
// fundamental is exactly representable at every fold used.

import Foundation
import MidiCompat
import MidiEngineCore
import Testing

@testable import MidiBackends

private func hardwareFreq(block: Int, fnum: Int) -> Double {
    Double(fnum) * pow(2.0, Double(block)) * 14_318_180 / (288.0 * 1_048_576.0)
}

private func targetFreq(_ midiNote: Double) -> Double {
    440.0 * pow(2.0, (midiNote - 69) / 12)
}

// MARK: - Rendered-audio acceptance (consumer level)

private func hpTimed(_ event: BackendEvent, channel: UInt8 = 0) -> TimedBackendEvent {
    TimedBackendEvent(sampleOffset: 0, port: 0, channel: channel, event: event)
}

private func hpSend(_ backend: YMF262Backend, _ events: [TimedBackendEvent]) {
    events.withUnsafeBufferPointer { backend.send($0) }
}

private func hpRender(
    _ backend: YMF262Backend, seconds: Double, rate: Int = 48_000
) -> [Float] {
    let frames = Int(Double(rate) * seconds)
    var l = [Float](repeating: 0, count: frames)
    var r = [Float](repeating: 0, count: frames)
    var done = 0
    while done < frames {
        let n = min(512, frames - done)
        l.withUnsafeMutableBufferPointer { lp in
            r.withUnsafeMutableBufferPointer { rp in
                backend.render(
                    left: lp.baseAddress! + done, right: rp.baseAddress! + done,
                    frameCount: n)
            }
        }
        done += n
    }
    return l
}

private func hpMeasuredHz(_ audio: [Float], skipSeconds: Double = 0.1) -> Double {
    let start = min(Int(48_000 * skipSeconds), max(0, audio.count - 2))
    var crossings = 0
    for i in (start + 1)..<audio.count where audio[i - 1] < 0 && audio[i] >= 0 {
        crossings += 1
    }
    guard audio.count > start else { return 0 }
    return Double(crossings) / (Double(audio.count - start) / 48_000)
}

private func hpTargetHz(_ midiNote: Double) -> Double {
    440.0 * pow(2.0, (midiNote - 69) / 12)
}

/// Minimal v2 WOPL: one melodic bank of identical pure-sine 2-op
/// instruments (modulator silent, carrier TL 0, multiplier 1x), so
/// the fundamental is exactly the folded operator pitch.
private func hpSynthWOPL() -> Data {
    var out = Data("WOPL3-BANK".utf8)
    out.append(0)
    out.append(contentsOf: [UInt8(2), 0])
    out.append(contentsOf: [0, 1])
    out.append(contentsOf: [0, 0])
    out.append(0)
    out.append(1)
    out.append(contentsOf: [UInt8](repeating: 0, count: 32))
    out.append(contentsOf: [0, 0])
    for _ in 0..<128 {
        var inst = [UInt8](repeating: 0, count: 62)
        for i in 0..<4 {
            let base = 42 + i * 5
            inst[base] = 0x01  // multiple 1
            inst[base + 1] = i % 2 == 1 ? 0x3F : 0x00  // TL
            inst[base + 2] = 0xF0  // attack 15, decay 0
            inst[base + 3] = 0x77  // sustain 7, release 7
        }
        out.append(contentsOf: inst)
    }
    return out
}

private func hpBackend() throws -> YMF262Backend {
    let backend = YMF262Backend()
    try backend.loadBank(hpSynthWOPL())
    try backend.configure(sampleRate: 48_000)
    return backend
}

@Suite struct OPL3HighPitchTests {
    @Test func operatorMultiplierPhysicalTable() {
        // ymfm ymfm_opl.cpp:307-312 (0xc2aa): physical multipliers
        // are 0.5, 1..10, 10, 12, 12, 15, 15 -- not linear (11 and
        // 13 duplicate 10 and 12; 14 and 15 are both 15).
        let expected: [Double] = [0.5, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 10, 12, 12, 15, 15]
        for code in 0...15 {
            #expect(OPL3RegisterPlan.operatorMultiplier(code: UInt8(code)) == expected[code])
        }
        #expect(OPL3RegisterPlan.operatorMultiplier(code: 0x1F) == 15)  // masked to low nibble
        #expect(OPL3RegisterPlan.operatorMultiplier(code: 0x1B) == 10)  // code 11 duplicates 10x
        #expect(OPL3RegisterPlan.operatorMultiplier(code: 0x1D) == 12)  // code 13 duplicates 12x
        #expect(OPL3RegisterPlan.operatorMultiplier(code: 0xA0) == 0.5)
    }

    @Test func foldedPitchPreservesRepresentableRange() {
        // Fold 0 must be identical to the existing pitch() API.
        for note in [0.0, 24, 60, 69, 108, 114, 114.5] {
            let folded = OPL3RegisterPlan.foldedPitch(midiNote: note)
            let plain = OPL3RegisterPlan.pitch(midiNote: note)
            #expect(folded.octaveFold == 0)
            #expect(folded.block == plain.block && folded.fnum == plain.fnum)
        }
        // Non-finite and below-zero behave like pitch(): (0, 0), no fold.
        for note in [Double.nan, Double.infinity, -Double.infinity] {
            let folded = OPL3RegisterPlan.foldedPitch(midiNote: note)
            #expect(folded.block == 0 && folded.fnum == 0 && folded.octaveFold == 0)
        }
        let low = OPL3RegisterPlan.foldedPitch(midiNote: -5)
        let atZero = OPL3RegisterPlan.pitch(midiNote: 0)
        #expect(low.octaveFold == 0 && low.block == atZero.block && low.fnum == atZero.fnum)
    }

    @Test func foldedPitchFoldsAboveCeiling() {
        // Boundaries at the default clock: 114 fits, 115 needs one octave.
        let cases: [(note: Double, fold: Int, foldedNote: Double)] = [
            (115, 1, 103), (120, 1, 108), (126, 1, 114),
            (127, 2, 103),  // 127 - 12 = 115 still saturates, so fold twice
            (139, 3, 103),  // bend/offset overshoot folds from true value
            (115.5, 1, 103.5),
        ]
        for c in cases {
            let folded = OPL3RegisterPlan.foldedPitch(midiNote: c.note)
            let plain = OPL3RegisterPlan.pitch(midiNote: c.foldedNote)
            #expect(folded.octaveFold == c.fold, "MIDI \(c.note)")
            #expect(folded.block == plain.block && folded.fnum == plain.fnum, "MIDI \(c.note)")
            #expect(folded.fnum <= 1023 && folded.block <= 7)
        }
        // The old pitch() saturates at (7, 1023) for 115; fold must not.
        let p115 = OPL3RegisterPlan.foldedPitch(midiNote: 115)
        #expect(!(p115.block == 7 && p115.fnum == 1023))
    }

    @Test func foldedPitchHandlesExtremeInputsWithoutTrapping() {
        // Former crash: a WOPL noteOffset (Int16) added to MIDI 127
        // made pow() overflow to inf and Int(inf) trap. The note is
        // now octave-reduced before pow, pitch class preserved:
        // 32894 - 12 * 2732 == 110 at the default clock.
        let int16MaxPlus127 = Double(Int16.max) + 127
        let huge = OPL3RegisterPlan.foldedPitch(midiNote: int16MaxPlus127)
        let at110 = OPL3RegisterPlan.pitch(midiNote: 110)
        #expect(huge.octaveFold == 2732)
        #expect(int16MaxPlus127 - 12 * Double(huge.octaveFold) == 110)
        #expect(huge.block == at110.block && huge.fnum == at110.fnum)
        #expect(huge.fnum <= 1023 && huge.block <= 7)

        // A merely huge (but Int-representable) finite note keeps
        // its true fold and pitch class end to end.
        for note in [1_000_000.5, 123_456.25] {
            let folded = OPL3RegisterPlan.foldedPitch(midiNote: note)
            let reconstructed = note - 12 * Double(folded.octaveFold)
            let plain = OPL3RegisterPlan.pitch(midiNote: reconstructed)
            #expect(folded.octaveFold > 0, "MIDI \(note)")
            #expect(reconstructed > 102 && reconstructed < 115, "MIDI \(note)")
            #expect(folded.block == plain.block && folded.fnum == plain.fnum, "MIDI \(note)")
            // Any fold >= 5 saturates every operator multiplier.
            #expect(OPL3RegisterPlan.foldedAvekf(0, octaveFold: folded.octaveFold) == 0x0E)
        }

        // Extreme finite notes beyond an Int-representable octave
        // count: fold saturates at Int.max (foldedAvekf saturates
        // for fold >= 5, so sounding result is unchanged), block/
        // fnum stay in range from the pitch-class remainder, and
        // nothing traps or overflows.
        for note in [1e308, Double.greatestFiniteMagnitude] {
            let folded = OPL3RegisterPlan.foldedPitch(midiNote: note)
            #expect(folded.octaveFold == Int.max, "MIDI \(note)")
            #expect(folded.block == 7, "MIDI \(note)")
            #expect(folded.fnum >= 512 && folded.fnum <= 1023, "MIDI \(note)")
            #expect(OPL3RegisterPlan.foldedAvekf(0x30, octaveFold: folded.octaveFold) == 0x3E)
        }

        // Negative extremes clamp to MIDI 0 with fold 0, exactly
        // like pitch(0); non-finite maps to (0, 0, 0).
        let atZero = OPL3RegisterPlan.pitch(midiNote: 0)
        for note in [Double(Int16.min) - 127, -1e308, -Double.greatestFiniteMagnitude] {
            let folded = OPL3RegisterPlan.foldedPitch(midiNote: note)
            #expect(folded.octaveFold == 0, "MIDI \(note)")
            #expect(folded.block == atZero.block && folded.fnum == atZero.fnum, "MIDI \(note)")
        }
        for note in [Double.nan, Double.infinity, -Double.infinity] {
            let folded = OPL3RegisterPlan.foldedPitch(midiNote: note)
            #expect(folded.block == 0 && folded.fnum == 0 && folded.octaveFold == 0)
        }
    }

    @Test func foldedPitchSoundsAtTargetForWholeRange() {
        // Physical operator frequency for every note 0...127 in
        // half-semitone steps, within fnum rounding (< ~2 cents at
        // fnum >= 512). The (block, fnum) base alone sits
        // octaveFold octaves below the target above the ceiling;
        // the sounding pitch uses the folded code-1 operator
        // (original multiplier 1x), whose physical multiplier
        // foldedAvekf(1, octaveFold) doubles per fold. Ignoring
        // octaveFold would falsely report folded notes an octave
        // or more flat.
        var note = 0.0
        while note <= 127 {
            let f = OPL3RegisterPlan.foldedPitch(midiNote: note)
            let foldedCode1 = OPL3RegisterPlan.foldedAvekf(1, octaveFold: f.octaveFold)
            let operatorHz =
                hardwareFreq(block: f.block, fnum: f.fnum)
                * OPL3RegisterPlan.operatorMultiplier(code: foldedCode1)
            let targetHz =
                targetFreq(note) * OPL3RegisterPlan.operatorMultiplier(code: 1)
            let cents = abs(1200 * log2(operatorHz / targetHz))
            #expect(cents < 10, "MIDI \(note): \(cents) cents off")
            note += 0.5
        }
    }
    @Test func foldedAvekfDoublesPhysicalMultiplier() {
        // Exact doublings: code -> code for fold 1 / 2 / 3 / 4.
        // Physical, not encoding arithmetic: 2->4 and 3->6, not
        // 2->3 / 3->4; duplicates resolve to the first code with
        // that multiplier (10x -> code 10, 12x -> code 12).
        let fold1: [UInt8: UInt8] = [0: 1, 1: 2, 2: 4, 3: 6, 4: 8, 5: 10, 6: 12]
        for (code, want) in fold1 {
            #expect(OPL3RegisterPlan.foldedAvekf(code, octaveFold: 1) == want, "code \(code)")
        }
        let fold2: [UInt8: UInt8] = [0: 2, 1: 4, 2: 8, 3: 12]
        for (code, want) in fold2 {
            #expect(OPL3RegisterPlan.foldedAvekf(code, octaveFold: 2) == want, "code \(code)")
        }
        let fold3: [UInt8: UInt8] = [0: 4, 1: 8]
        for (code, want) in fold3 {
            #expect(OPL3RegisterPlan.foldedAvekf(code, octaveFold: 3) == want, "code \(code)")
        }
        #expect(OPL3RegisterPlan.foldedAvekf(0, octaveFold: 4) == 8)
        // Detune high nibble is preserved per operator and independent.
        #expect(OPL3RegisterPlan.foldedAvekf(0xA3, octaveFold: 1) == 0xA6)
        #expect(OPL3RegisterPlan.foldedAvekf(0x50, octaveFold: 2) == 0x52)
        #expect(OPL3RegisterPlan.foldedAvekf(0x0F, octaveFold: 0) == 0x0F)
        #expect(OPL3RegisterPlan.foldedAvekf(0x0F, octaveFold: -1) == 0x0F)
    }

    @Test func foldedAvekfSaturatesAndIsMistuned() {
        // No exact code: nearest representable is code 14 (first
        // 15x code). Saturation does NOT preserve pitch -- the
        // operator partial is sharp or flat as asserted below.
        for code: UInt8 in 7...15 {  // fold 1: 7x->14x target (15x, sharp), >=8x targets > 15x
            #expect(OPL3RegisterPlan.foldedAvekf(code, octaveFold: 1) == 14, "code \(code)")
        }
        for code: UInt8 in 4...15 {
            #expect(OPL3RegisterPlan.foldedAvekf(code, octaveFold: 2) == 14, "code \(code)")
        }
        for code: UInt8 in 2...15 {
            #expect(OPL3RegisterPlan.foldedAvekf(code, octaveFold: 3) == 14, "code \(code)")
        }
        for code: UInt8 in 1...15 {
            #expect(OPL3RegisterPlan.foldedAvekf(code, octaveFold: 4) == 14, "code \(code)")
        }
        // Code 8 / fold 1: 15x achieved vs 16x target -> flat, not in tune.
        let flat8 = OPL3RegisterPlan.operatorMultiplier(
            code: OPL3RegisterPlan.foldedAvekf(8, octaveFold: 1))
        #expect(flat8 != 16)
        #expect(abs(1200 * log2(flat8 / 16)) < 112.5 && abs(1200 * log2(flat8 / 16)) > 111)
        // Code 7 / fold 1: 15x achieved vs 14x target -> sharp, not in tune.
        let sharp7 = OPL3RegisterPlan.operatorMultiplier(
            code: OPL3RegisterPlan.foldedAvekf(7, octaveFold: 1))
        #expect(sharp7 != 14)
        #expect(abs(1200 * log2(sharp7 / 14)) < 120 && abs(1200 * log2(sharp7 / 14)) > 118)
        // Code 15 / fold 1: 15x achieved vs 30x target -> a full octave flat.
        let flat15 = OPL3RegisterPlan.operatorMultiplier(
            code: OPL3RegisterPlan.foldedAvekf(15, octaveFold: 1))
        #expect(flat15 != 30)
        #expect(abs(abs(1200 * log2(flat15 / 30)) - 1200) < 0.01)
        // Huge folds still clamp to the first 15x code, no overflow.
        #expect(OPL3RegisterPlan.foldedAvekf(0x00, octaveFold: 100) == 0x0E)
        #expect(OPL3RegisterPlan.foldedAvekf(0x30, octaveFold: 100) == 0x3E)
    }

    @Test func bendAcrossBoundaryRestoresOriginalTimbre() {
        // Backend contract: always fold the ORIGINAL avekf with the fold
        // of the current effective note. Leaving the folded zone (fold 0)
        // must restore the original byte exactly.
        let original: [UInt8] = [0xA3, 0x01, 0x52, 0x69]  // mixed detunes/codes
        func foldedOps(_ effectiveNote: Double) -> [UInt8] {
            let fold = OPL3RegisterPlan.foldedPitch(midiNote: effectiveNote).octaveFold
            return original.map { OPL3RegisterPlan.foldedAvekf($0, octaveFold: fold) }
        }
        #expect(foldedOps(114) == original)
        #expect(foldedOps(60) == original)
        #expect(foldedOps(117) != original)  // bent above the ceiling
        #expect(foldedOps(114) == original)  // bent back: timbre restored
        #expect(foldedOps(126) == foldedOps(115))  // same fold-1 derivation
    }

    @Test func foldedOperatorPitchMatchesTargetWhenRepresentable() {
        // End-to-end arithmetic for the exactly representable cases:
        // folded fundamental x folded physical multiplier == target
        // fundamental x original multiplier. Saturated cases are
        // mistuned by design (asserted above) and skipped here.
        for noteValue in stride(from: 0.0, through: 127.0, by: 1.0) {
            let f = OPL3RegisterPlan.foldedPitch(midiNote: noteValue)
            let base = hardwareFreq(block: f.block, fnum: f.fnum)
            for code: UInt8 in 0...15 {
                let foldedCode = OPL3RegisterPlan.foldedAvekf(code, octaveFold: f.octaveFold)
                let mult = OPL3RegisterPlan.operatorMultiplier(code: foldedCode)
                let want =
                    OPL3RegisterPlan.operatorMultiplier(code: code) * pow(2.0, Double(f.octaveFold))
                guard mult == want else { continue }  // unrepresentable: saturated case above
                let operatorHz = base * mult
                let targetHz =
                    targetFreq(noteValue) * OPL3RegisterPlan.operatorMultiplier(code: code)
                let cents = abs(1200 * log2(operatorHz / targetHz))
                #expect(cents < 10, "note \(noteValue) code \(code)")
            }
        }
    }

    @Test func highNotesSoundAtTargetPitch() throws {
        // 115/120/126 fold once, 127 folds twice (127-12=115 still
        // saturates). Each must sound at its requested fundamental,
        // not an octave or more flat at the block-7 ceiling.
        for note: UInt8 in [115, 120, 126, 127] {
            let backend = try hpBackend()
            hpSend(backend, [hpTimed(.noteOn(note: note, velocity: 127))])
            _ = hpRender(backend, seconds: 0.1)
            let audio = hpRender(backend, seconds: 0.5)
            let measured = hpMeasuredHz(audio)
            let target = hpTargetHz(Double(note))
            #expect(
                abs(measured - target) / target < 0.025,
                "MIDI \(note): measured \(measured) Hz, want \(target) Hz")
        }
    }

    @Test func pitchAcrossRepresentableRangeStaysInTune() throws {
        // Spot-check the whole range including both sides of the
        // fold ceiling (114 fits unfolded, 115 needs one octave).
        // Render length adapts to the note: zero-crossing pitch
        // quantizes to ±1 crossing, so low notes need ~80 cycles
        // in the measurement window to resolve <43 cents.
        for note: UInt8 in [0, 12, 24, 36, 48, 60, 69, 84, 96, 108, 114, 115, 120, 127] {
            let backend = try hpBackend()
            hpSend(backend, [hpTimed(.noteOn(note: note, velocity: 127))])
            _ = hpRender(backend, seconds: 0.1)
            let target = hpTargetHz(Double(note))
            let seconds = min(6.0, max(0.5, 80.0 / target))
            let audio = hpRender(backend, seconds: seconds)
            let measured = hpMeasuredHz(audio)
            let cents = abs(1200 * log2(max(measured, 1e-9) / target))
            #expect(cents < 43, "MIDI \(note): \(cents) cents off (\(measured) vs \(target) Hz)")
        }
    }

    @Test func bendAcrossFoldBoundaryRestoresPitchAndTimbre() throws {
        // Bend 108 -> 120 crosses the fold boundary (fold 0 -> 1);
        // bending back to center must restore the unfolded pitch.
        // (Timbre restoration follows the same stateless derivation:
        // every pitch rewrite re-derives folded bytes from the
        // patch's original operator bytes.)
        let backend = try hpBackend()
        hpSend(
            backend,
            [
                hpTimed(.pitchBendRange(semitones: 12, cents: 0)),
                hpTimed(.noteOn(note: 108, velocity: 127)),
            ])
        _ = hpRender(backend, seconds: 0.1)
        func hz() -> Double {
            hpMeasuredHz(hpRender(backend, seconds: 0.3), skipSeconds: 0.05)
        }
        #expect(abs(hz() - hpTargetHz(108)) / hpTargetHz(108) < 0.025, "MIDI 108 base")
        hpSend(backend, [hpTimed(.pitchBend(value: 16_383))])
        _ = hpRender(backend, seconds: 0.05)
        #expect(
            abs(hz() - hpTargetHz(120)) / hpTargetHz(120) < 0.025, "bent to MIDI 120 across fold")
        hpSend(backend, [hpTimed(.pitchBend(value: 8192))])
        _ = hpRender(backend, seconds: 0.05)
        #expect(
            abs(hz() - hpTargetHz(108)) / hpTargetHz(108) < 0.025,
            "bend center must restore MIDI 108")
    }

    @Test func extremeFixedPitchWrapDoesNotTrapAndSounds() throws {
        // A fixed-pitch instrument whose resolved note overshoots
        // the fold machinery (fixedNote 200 -> 72 after one
        // 128-wrap) must sound at the wrapped pitch and never trap.
        var out = Data("WOPL3-BANK".utf8)
        out.append(0)
        out.append(contentsOf: [UInt8(2), 0])
        out.append(contentsOf: [0, 1])
        out.append(contentsOf: [0, 0])
        out.append(0)
        out.append(1)
        out.append(contentsOf: [UInt8](repeating: 0, count: 32))
        out.append(contentsOf: [0, 0])
        for _ in 0..<128 {
            var inst = [UInt8](repeating: 0, count: 62)
            inst[38] = 200  // fixedNote
            inst[39] = 0x40  // fixed pitch flag
            for i in 0..<4 {
                let base = 42 + i * 5
                inst[base] = 0x01
                inst[base + 1] = i % 2 == 1 ? 0x3F : 0x00
                inst[base + 2] = 0xF0
                inst[base + 3] = 0x77
            }
            out.append(contentsOf: inst)
        }
        let backend = YMF262Backend()
        try backend.loadBank(out)
        try backend.configure(sampleRate: 48_000)
        hpSend(backend, [hpTimed(.noteOn(note: 127, velocity: 127))])
        _ = hpRender(backend, seconds: 0.1)
        let audio = hpRender(backend, seconds: 0.3)
        let measured = hpMeasuredHz(audio, skipSeconds: 0.05)
        #expect(
            abs(measured - hpTargetHz(72)) / hpTargetHz(72) < 0.025,
            "fixed 200 must sound as MIDI 72, got \(measured) Hz")
    }
}
