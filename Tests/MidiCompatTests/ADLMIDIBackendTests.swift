// SPDX-License-Identifier: GPL-3.0-or-later
// E22: ADLMIDI backend acceptance (ENGINE_SPEC §7.2 item 2, §9.2/§9.3).
//
// Fixtures: embedded open banks (S01 builds with embedded banks ON) +
// adlmidi-test.wopl (copied from libADLMIDI's own test.wopl, GPL-3.0 —
// the app is GPL-3.0-or-later, see /LICENSE).

import Foundation
import MidiCompat
import MidiEngineCore
import Testing

@testable import MidiBackends

private func adlTimed(
    _ event: BackendEvent, channel: UInt8 = 0
) -> TimedBackendEvent {
    TimedBackendEvent(sampleOffset: 0, port: 0, channel: channel, event: event)
}

private func adlSend(_ backend: ADLMIDIBackend, _ events: [TimedBackendEvent]) {
    events.withUnsafeBufferPointer { backend.send($0) }
}

private func adlSelect(
    _ backend: ADLMIDIBackend, program: UInt8, channel: UInt8 = 0
) {
    // Native path: raw bank + program, exactly as E09 sends them.
    adlSend(
        backend,
        [
            adlTimed(.controlChange(controller: 0, value: 0), channel: channel),
            adlTimed(.controlChange(controller: 32, value: 0), channel: channel),
            adlTimed(.programChange(program), channel: channel),
        ]
    )
}

private func adlRender(
    _ backend: ADLMIDIBackend, seconds: Double, blockSize: Int = 512
) -> (l: [Float], r: [Float]) {
    let frames = Int(48_000 * seconds)
    var l = [Float](repeating: 0, count: frames)
    var r = [Float](repeating: 0, count: frames)
    var done = 0
    while done < frames {
        let n = min(blockSize, frames - done)
        l.withUnsafeMutableBufferPointer { lp in
            r.withUnsafeMutableBufferPointer { rp in
                backend.render(
                    left: lp.baseAddress! + done, right: rp.baseAddress! + done,
                    frameCount: n
                )
            }
        }
        done += n
    }
    return (l, r)
}

private func adlRMS(_ s: [Float]) -> Float {
    guard !s.isEmpty else { return 0 }
    var sum: Float = 0
    for v in s { sum += v * v }
    return (sum / Float(s.count)).squareRoot()
}

private func adlPeak(_ s: [Float]) -> Float {
    s.reduce(0) { max($0, abs($1)) }
}

/// Spectral centroid (Hz) over up to 4096 frames from `start` (Hann + naive
/// DFT, test-only — mirrors the E16 spectrum helper).
private func adlCentroid(_ s: [Float], start: Int) -> Double {
    let lo = max(0, min(s.count - 1, start))
    let n = min(4096, s.count - lo)
    guard n >= 1024 else { return 0 }
    var magSum = 0.0
    var weighted = 0.0
    for k in 1..<n / 2 {
        var re = 0.0
        var im = 0.0
        for i in 0..<n {
            let w = 0.5 * (1 - cos(2 * Double.pi * Double(i) / Double(n - 1)))
            let sample = Double(s[lo + i]) * w
            let phase = 2 * Double.pi * Double(k) * Double(i) / Double(n)
            re += sample * cos(phase)
            im -= sample * sin(phase)
        }
        let mag = (re * re + im * im).squareRoot()
        magSum += mag
        weighted += mag * Double(k) * 48_000 / Double(n)
    }
    guard magSum > 0 else { return 0 }
    return weighted / magSum
}

private let adlWoplPath: String = {
    let here = URL(fileURLWithPath: #filePath)
    return
        here.deletingLastPathComponent()
        .appendingPathComponent("Fixtures/adlmidi-test.wopl").path
}()

@Suite(.serialized) struct ADLMIDIBackendTests {
    @Test func nukedSoundsAndReportsConfig() throws {
        let backend = ADLMIDIBackend()
        try backend.configure(sampleRate: 48_000)
        #expect(backend.capabilities.contains(.masterVolume))
        #expect(backend.supportedPortCount == 1)
        #expect(!backend.capabilities.contains(.presetSelection))
        let emu = backend.emulatorNameForTesting()
        print("E22 emulator=\(emu) chips=\(backend.numChipsForTesting())")
        #expect(emu.localizedCaseInsensitiveContains("nuked"))
        #expect(backend.numChipsForTesting() == 4)  // default chip count
        backend.reset(port: 0, standard: .gm1)
        adlSelect(backend, program: 0)
        adlSend(backend, [adlTimed(.noteOn(note: 60, velocity: 100))])
        let out = adlRender(backend, seconds: 0.5)
        let rms = adlRMS(out.l)
        let peak = adlPeak(out.l)
        print("E22 nuked rms=\(rms) peak=\(peak)")
        #expect(rms > 0.003 && peak > 0.01)  // clearly sounding FM voice
        #expect(peak <= 1.0)  // sane levels, no blowup
        // Peaks: active channel reports, idle/gated ones stay silent.
        #expect(backend.peak(port: 0, channel: 0).l > 0)
        #expect(backend.peak(port: 0, channel: 5) == (0, 0))
        #expect(backend.peak(port: 1, channel: 0) == (0, 0))
        adlSend(backend, [adlTimed(.noteOff(note: 60, velocity: 64))])
    }

    @Test func chipCountClampsTo1Through6() throws {
        let backend = ADLMIDIBackend()
        try backend.configure(sampleRate: 48_000)
        backend.setNumChips(0)
        #expect(backend.numChipsForTesting() == 1)
        backend.setNumChips(99)
        #expect(backend.numChipsForTesting() == 6)
        backend.setNumChips(2)
        #expect(backend.numChipsForTesting() == 2)
        // Still sounds after chip re-init.
        backend.reset(port: 0, standard: .gm1)
        adlSelect(backend, program: 0)
        adlSend(backend, [adlTimed(.noteOn(note: 60, velocity: 100))])
        #expect(adlRMS(adlRender(backend, seconds: 0.3).l) > 0.003)
        adlSend(backend, [adlTimed(.noteOff(note: 60, velocity: 64))])
    }

    @Test func bankSwitchChangesTimbre() throws {
        let backend = ADLMIDIBackend()
        try backend.configure(sampleRate: 48_000)
        let count = backend.bankCountForTesting()
        let names = backend.bankNamesForTesting()
        print("E22 banks=\(count) names=\(names.prefix(4))")
        // S01 builds with embedded banks ON; fewer than 2 means the build
        // regressed — fail loudly, never silently skip.
        #expect(count >= 2)
        #expect(names.count == count && !names[0].isEmpty)

        func renderProgram(_ program: UInt8, bank: Int) -> [Float] {
            backend.setBank(bank)
            backend.reset(port: 0, standard: .gm1)
            adlSelect(backend, program: program)
            adlSend(backend, [adlTimed(.noteOn(note: 60, velocity: 100))])
            let out = adlRender(backend, seconds: 0.4).l
            adlSend(backend, [adlTimed(.noteOff(note: 60, velocity: 64))])
            _ = adlRender(backend, seconds: 0.1)  // release tail out
            return out
        }
        // Two distinct banks must differ somewhere across the GM range;
        // bank 0 must sound on several programs (audibility anchor).
        var audible = 0
        var differed = 0
        for program: UInt8 in [0, 32, 64, 96] {
            let a = renderProgram(program, bank: 0)
            let b = renderProgram(program, bank: 1)
            let rmsA = adlRMS(a)
            let rmsB = adlRMS(b)
            if rmsA > 0.003 { audible += 1 }
            let rmsDiff = abs(rmsA - rmsB) / max(rmsA, rmsB, 1e-9)
            let centDiff = abs(adlCentroid(a, start: 4000) - adlCentroid(b, start: 4000))
            print(
                "E22 prog=\(program) rmsA=\(rmsA) rmsB=\(rmsB) diff=\(rmsDiff) centDiff=\(centDiff)"
            )
            if rmsDiff > 0.1 || centDiff > 100 { differed += 1 }
        }
        #expect(audible >= 2)
        #expect(differed >= 1)
    }

    /// Seek-back Chase on a never-selected channel (StateChaser `.none`):
    /// CC0=0, CC32=0, Program 0 must return a channel that a later song part
    /// switched to another timbre back to the default voice.
    @Test func chaseNeverSelectedRestoresDefaultProgram() throws {
        func note(_ prepare: (ADLMIDIBackend) -> Void) throws -> [Float] {
            let backend = ADLMIDIBackend()
            try backend.configure(sampleRate: 48_000)
            backend.reset(port: 0, standard: .gm1)
            prepare(backend)
            adlSend(backend, [adlTimed(.noteOn(note: 60, velocity: 100))])
            return adlRender(backend, seconds: 0.4).l
        }
        let fresh = try note { _ in }
        let switched = try note { adlSelect($0, program: 40) }
        let chased = try note { backend in
            adlSelect(backend, program: 40)  // "later part of the song"
            adlSend(  // seek back: Chase for a never-selected channel
                backend,
                [
                    adlTimed(.controlChange(controller: 0, value: 0)),
                    adlTimed(.controlChange(controller: 32, value: 0)),
                    adlTimed(.programChange(0)),
                ]
            )
        }
        let cFresh = adlCentroid(fresh, start: 4000)
        let cSwitched = adlCentroid(switched, start: 4000)
        let cChased = adlCentroid(chased, start: 4000)
        print("seekback adl fresh=\(cFresh) switched=\(cSwitched) chased=\(cChased)")
        #expect(abs(cFresh - cSwitched) > 50)  // the premise: PC 40 is audibly different
        #expect(abs(cChased - cFresh) < 5)
        #expect(abs(adlRMS(chased) - adlRMS(fresh)) < adlRMS(fresh) * 0.02)
    }

    @Test func customWoplBankLoadsAndSounds() throws {
        let backend = ADLMIDIBackend()
        try backend.configure(sampleRate: 48_000)
        // From disk.
        try backend.openBankFile(adlWoplPath)
        backend.reset(port: 0, standard: .gm1)
        adlSelect(backend, program: 0)
        adlSend(backend, [adlTimed(.noteOn(note: 60, velocity: 100))])
        let fileRMS = adlRMS(adlRender(backend, seconds: 0.4).l)
        print("E22 woplFile rms=\(fileRMS)")
        #expect(fileRMS > 0.003)
        adlSend(backend, [adlTimed(.noteOff(note: 60, velocity: 64))])
        // From memory (same bytes, must also work).
        let data = try Data(contentsOf: URL(fileURLWithPath: adlWoplPath))
        try backend.openBankData(data)
        backend.reset(port: 0, standard: .gm1)
        adlSelect(backend, program: 0)
        adlSend(backend, [adlTimed(.noteOn(note: 60, velocity: 100))])
        let memRMS = adlRMS(adlRender(backend, seconds: 0.4).l)
        print("E22 woplMem rms=\(memRMS)")
        #expect(memRMS > 0.003)
        adlSend(backend, [adlTimed(.noteOff(note: 60, velocity: 64))])
        // Garbage is refused, not crashed on.
        do {
            try backend.openBankData(Data([0, 1, 2, 3, 4, 5, 6, 7]))
            Issue.record("garbage bank data must be refused")
        } catch {
            #expect(error is EngineError)
        }
    }

    @Test func masterVolumeFadeHasNoClicks() throws {
        let backend = ADLMIDIBackend()
        try backend.configure(sampleRate: 48_000)
        backend.reset(port: 0, standard: .gm1)
        adlSelect(backend, program: 0)
        adlSend(backend, [adlTimed(.noteOn(note: 60, velocity: 100))])
        // Steady baseline (no fade): content's own jumpiness.
        let steady = adlRender(backend, seconds: 0.3).l
        var steadyJump: Float = 0
        for i in 1..<steady.count {
            steadyJump = max(steadyJump, abs(steady[i] - steady[i - 1]))
        }
        // Fade to silence mid-note (5 ms ramp inside).
        backend.setMasterVolume(port: 0, 0.0)
        let faded = adlRender(backend, seconds: 0.5).l
        var fadeJump: Float = 0
        for i in 1..<faded.count {
            fadeJump = max(fadeJump, abs(faded[i] - faded[i - 1]))
        }
        let tail = adlRMS(Array(faded.suffix(4800)))  // last 100 ms
        // Envelope decay over 25 ms windows (monotone within tolerance).
        var windows: [Float] = []
        for start in stride(from: 0, to: faded.count - 1200, by: 1200) {
            windows.append(adlRMS(Array(faded[start..<start + 1200])))
        }
        print(
            "E22 steadyJump=\(steadyJump) fadeJump=\(fadeJump) tail=\(tail) windows=\(windows)"
        )
        #expect(tail < 0.002)  // ends silent
        #expect(windows.first! > 0.002)  // starts sounding
        for i in 1..<windows.count {
            #expect(windows[i] <= windows[i - 1] * 1.05 + 0.0005)
        }
        // The fade adds no jumps beyond the content's own (5 ms ramp).
        #expect(fadeJump <= steadyJump * 1.2 + 0.005)
        adlSend(backend, [adlTimed(.noteOff(note: 60, velocity: 64))])
    }

    @Test func resetAndSilenceControls() throws {
        let backend = ADLMIDIBackend()
        try backend.configure(sampleRate: 48_000)
        backend.reset(port: 0, standard: .gm1)
        adlSelect(backend, program: 0)
        adlSend(backend, [adlTimed(.noteOn(note: 60, velocity: 100))])
        let body = adlRMS(adlRender(backend, seconds: 0.3).l)
        #expect(body > 0.003)
        // allNotesOff: OPL release tails ring, then settle (bank-0 piano
        // release is slow — assert decay dynamics, not instant silence).
        backend.allNotesOff(port: 0)
        let relA = adlRMS(adlRender(backend, seconds: 0.4).l)
        let relB = adlRMS(adlRender(backend, seconds: 0.4).l)
        print("E22 body=\(body) relA=\(relA) relB=\(relB)")
        #expect(relB < relA * 0.5)  // clearly decaying, not stuck
        #expect(relB < body * 0.15)  // nearly settled
        // allSoundOff (panic): forced key-offs, tails settle like above.
        adlSend(backend, [adlTimed(.noteOn(note: 64, velocity: 100))])
        _ = adlRender(backend, seconds: 0.2)
        backend.allSoundOff(port: nil)
        let killA = adlRMS(adlRender(backend, seconds: 0.3).l)
        let killB = adlRMS(adlRender(backend, seconds: 0.3).l)
        print("E22 killA=\(killA) killB=\(killB)")
        #expect(killB < killA * 0.5)
        #expect(killB < 0.002)
        // reset(): panic + §5.5 defaults + master gain snapped back to 1.
        backend.setMasterVolume(port: 0, 0.0)
        adlSend(backend, [adlTimed(.noteOn(note: 67, velocity: 100))])
        _ = adlRender(backend, seconds: 0.1)
        backend.reset(port: 0, standard: .gm1)
        adlSelect(backend, program: 0)
        adlSend(backend, [adlTimed(.noteOn(note: 67, velocity: 100))])
        let afterReset = adlRMS(adlRender(backend, seconds: 0.3).l)
        print("E22 afterReset=\(afterReset)")
        #expect(afterReset > body * 0.5)  // gain restored, voices fresh
        // Velocity-0 noteOn behaves as noteOff (same decay dynamics).
        adlSend(backend, [adlTimed(.noteOn(note: 67, velocity: 0))])
        let velA = adlRMS(adlRender(backend, seconds: 0.4).l)
        let velB = adlRMS(adlRender(backend, seconds: 0.4).l)
        #expect(velB < velA * 0.5)
        #expect(velB < body * 0.15)
        adlSend(backend, [adlTimed(.noteOff(note: 67, velocity: 64))])
    }

    // MARK: - Upstream-mode alignment (reset SysEx / GS drum parts)

    private func cc(_ controller: UInt8, _ value: UInt8, channel: UInt8 = 0)
        -> TimedBackendEvent
    {
        adlTimed(.controlChange(controller: controller, value: value), channel: channel)
    }

    /// Reset to `standard`, optionally send the XG/NRPN vibrato-depth write
    /// (NRPN 01 09 = 127) with modulation up, then render one note. libADLMIDI
    /// applies that NRPN only in XG synth mode.
    private func vibratoNote(
        standard: MIDIStandard, withNRPN: Bool, resetAgain: Bool = false
    ) throws -> [Float] {
        let backend = ADLMIDIBackend()
        try backend.configure(sampleRate: 48_000)
        backend.reset(port: 0, standard: standard)
        if withNRPN {
            adlSend(
                backend,
                [cc(99, 1), cc(98, 9), cc(6, 127), cc(101, 127), cc(100, 127)]
            )
        }
        if resetAgain { backend.reset(port: 0, standard: standard) }
        adlSelect(backend, program: 0)
        adlSend(backend, [cc(1, 127), adlTimed(.noteOn(note: 60, velocity: 100))])
        return adlRender(backend, seconds: 0.6).l
    }

    private func maxDiff(_ a: [Float], _ b: [Float]) -> Float {
        zip(a, b).reduce(0) { max($0, abs($1.0 - $1.1)) }
    }

    @Test func xgVibratoNRPNIgnoredOutsideXGMode() throws {
        for standard: MIDIStandard in [.gm1, .gm2, .gs] {
            let plain = try vibratoNote(standard: standard, withNRPN: false)
            let nrpn = try vibratoNote(standard: standard, withNRPN: true)
            let d = maxDiff(plain, nrpn)
            print("adl nrpn \(standard) maxDiff=\(d) rms=\(adlRMS(plain))")
            #expect(adlRMS(plain) > 0.003)
            #expect(d == 0)  // upstream gates the NRPN on Mode_XG
        }
    }

    @Test func xgVibratoNRPNAppliesInXGModeAndResetClearsIt() throws {
        let plain = try vibratoNote(standard: .xg, withNRPN: false)
        let nrpn = try vibratoNote(standard: .xg, withNRPN: true)
        let d = maxDiff(plain, nrpn)
        print("adl nrpn xg maxDiff=\(d)")
        #expect(d > 0.005)  // deeper vibrato changes the waveform
        // A later XG reset (upstream ResetState) restores default vibrato.
        let cleared = try vibratoNote(standard: .xg, withNRPN: true, resetAgain: true)
        #expect(maxDiff(plain, cleared) == 0)
    }

    @Test func gsDrumPartAssignmentTurnsMelodicChannelIntoDrums() throws {
        func note(
            channel: UInt8, program: UInt8, drum: Bool?, standard: MIDIStandard = .gs
        ) throws -> [Float] {
            let backend = ADLMIDIBackend()
            try backend.configure(sampleRate: 48_000)
            backend.reset(port: 0, standard: standard)
            if let drum {
                adlSend(backend, [adlTimed(.setDrumChannel(drum), channel: channel)])
            }
            adlSelect(backend, program: program, channel: channel)
            adlSend(
                backend, [adlTimed(.noteOn(note: 38, velocity: 100), channel: channel)]
            )
            return adlRender(backend, seconds: 0.4).l
        }
        let melodic = try note(channel: 3, program: 0, drum: nil)
        let drumOnCh4 = try note(channel: 3, program: 0, drum: true)
        let ch10Drum = try note(channel: 9, program: 0, drum: nil)
        print(
            "adl drum melodic=\(adlCentroid(melodic, start: 2000)) ch4drum=\(adlCentroid(drumOnCh4, start: 2000)) ch10=\(adlCentroid(ch10Drum, start: 2000))"
        )
        #expect(adlPeak(drumOnCh4) > 0.001 && adlPeak(ch10Drum) > 0.001)  // short snare: peak, not RMS
        // Became drums: differs from the melodic voice, tracks the ch10 kit.
        #expect(maxDiff(melodic, drumOnCh4) > 0.01)
        #expect(
            maxDiff(drumOnCh4, ch10Drum) <= adlPeak(ch10Drum) * 0.1)
        // Switching the part back to melodic restores the melodic voice.
        let backend = ADLMIDIBackend()
        try backend.configure(sampleRate: 48_000)
        backend.reset(port: 0, standard: .gs)
        adlSend(
            backend,
            [
                adlTimed(.setDrumChannel(true), channel: 3),
                adlTimed(.setDrumChannel(false), channel: 3),
            ]
        )
        adlSelect(backend, program: 0, channel: 3)
        adlSend(backend, [adlTimed(.noteOn(note: 38, velocity: 100), channel: 3)])
        let back = adlRender(backend, seconds: 0.4).l
        #expect(maxDiff(melodic, back) == 0)
    }

    // MARK: - XG Part Mode (08 pp 07) on ADLMIDI (P2-5)

    /// Upstream libADLMIDI has no `43 10 4C 08 pp 07` handler (doYamahaSysEx
    /// only knows XG System On), and ADLMIDI declares no `rawSysEx`, so the
    /// XG Part Mode flag reaches it through the GS `40 1p 15` rhythm switch
    /// (the only drum switch upstream honours, in any synth mode). Upstream
    /// then re-derives that flag from every Bank Select CC outside GS mode
    /// (`isXgPercChannel`: MSB 0x7E/0x7F only); this is NOT overridden here.
    @Test func xgPartModeDrumOnAdlmidiSurvivesProgramChangeButNotMelodicBankSelect() throws {
        func note(_ events: [TimedBackendEvent], channel: UInt8 = 3) throws -> [Float] {
            let backend = ADLMIDIBackend()
            try backend.configure(sampleRate: 48_000)
            backend.reset(port: 0, standard: .xg)
            adlSend(backend, events)
            adlSend(backend, [adlTimed(.noteOn(note: 38, velocity: 100), channel: channel)])
            return adlRender(backend, seconds: 0.4).l
        }
        let pc = adlTimed(.programChange(0), channel: 3)
        let melodic = try note([pc])
        let ch10 = try note([adlTimed(.programChange(0), channel: 9)], channel: 9)
        // Part Mode drum then a bare Program Change: drum kit, same as ch10.
        let partDrum = try note([adlTimed(.setDrumChannel(true), channel: 3), pc])
        print("adl xg part-mode drum vs melodic maxDiff=\(maxDiff(melodic, partDrum))")
        #expect(maxDiff(melodic, partDrum) > 0.01)
        #expect(maxDiff(partDrum, ch10) <= adlPeak(ch10) * 0.1)
        // Native XG kit bank (MSB 127) is a drum part with no Part Mode at all.
        let kitBank = try note([cc(0, 127, channel: 3), cc(32, 0, channel: 3), pc])
        #expect(maxDiff(kitBank, partDrum) <= adlPeak(partDrum) * 0.1)
        // Part Mode drum followed by a melodic Bank Select (MSB 0): upstream
        // re-derives the flag -> melodic again. Documented limitation.
        let bankAfter = try note([
            adlTimed(.setDrumChannel(true), channel: 3),
            cc(0, 0, channel: 3), cc(32, 0, channel: 3), pc,
        ])
        #expect(maxDiff(bankAfter, melodic) == 0)
    }
}
