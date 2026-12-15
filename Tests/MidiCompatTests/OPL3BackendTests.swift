// In-house OPL3 backend. The engine is MIT. These tests use the Fat Man
// bank already bundled with the player (the same bank libADLMIDI ships).

import COPL3
import Foundation
import MidiCompat
import MidiEngineCore
import Testing

@testable import MidiBackends

private func oplTimed(
    _ event: BackendEvent, channel: UInt8 = 0
) -> TimedBackendEvent {
    TimedBackendEvent(sampleOffset: 0, port: 0, channel: channel, event: event)
}

private func oplSend(_ backend: OPL3Backend, _ events: [TimedBackendEvent]) {
    events.withUnsafeBufferPointer { backend.send($0) }
}

private func oplRender(
    _ backend: OPL3Backend, seconds: Double, rate: Double = 48_000, blockSize: Int = 512
) -> (l: [Float], r: [Float]) {
    let frames = max(1, Int(rate * seconds))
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

private func oplRMS(_ s: [Float]) -> Float {
    guard !s.isEmpty else { return 0 }
    var sum: Float = 0
    for v in s { sum += v * v }
    return (sum / Float(s.count)).squareRoot()
}

private func oplPeak(_ s: [Float]) -> Float {
    s.reduce(0) { max($0, abs($1)) }
}

private func oplFinite(_ s: [Float]) -> Bool {
    s.allSatisfy { $0.isFinite && abs($0) <= 1 }
}

@Suite(.serialized) struct OPL3BackendTests {
    @Test func soundsAndChangesProgram() throws {
        let made = OPL3Backend.make(sampleRate: 48_000)
        #expect(made.fellBack == false)
        let backend = try #require(made.backend as? OPL3Backend)
        #expect(backend.id == "opl3")
        #expect(backend.numChipsForTesting() == 4)
        backend.reset(port: 0, standard: .gm1)
        oplSend(backend, [oplTimed(.programChange(0)), oplTimed(.noteOn(note: 60, velocity: 100))])
        let piano = oplRender(backend, seconds: 0.35)
        #expect(oplRMS(piano.l) > 0.001)
        #expect(oplFinite(piano.l) && oplFinite(piano.r))
        backend.allSoundOff(port: nil)
        _ = oplRender(backend, seconds: 0.05)
        oplSend(
            backend, [oplTimed(.programChange(14)), oplTimed(.noteOn(note: 60, velocity: 100))])
        let bells = oplRender(backend, seconds: 0.35)
        #expect(oplRMS(bells.l) > 0.001)
        #expect(oplFinite(bells.l) && oplFinite(bells.r))
        var differ = false
        let n = min(piano.l.count, bells.l.count)
        for i in 0..<n where piano.l[i] != bells.l[i] {
            differ = true
            break
        }
        #expect(differ)
    }

    @Test func panicIsImmediateSilence() throws {
        let backend = try #require(OPL3Backend.make().backend as? OPL3Backend)
        backend.reset(port: 0, standard: .gm1)
        oplSend(backend, [oplTimed(.programChange(0)), oplTimed(.noteOn(note: 60, velocity: 110))])
        let sounding = oplRender(backend, seconds: 0.2)
        #expect(oplPeak(sounding.l) > 0.01)
        backend.allSoundOff(port: 0)
        let after = oplRender(backend, seconds: 0.2)
        #expect(oplPeak(after.l) == 0)
        #expect(oplPeak(after.r) == 0)
    }

    @Test func sampleRateChangeStillSounds() throws {
        let backend = OPL3Backend()
        try backend.configure(sampleRate: 44_100)
        #expect(backend.sampleRate == 44_100)
        backend.reset(port: 0, standard: .gm1)
        oplSend(backend, [oplTimed(.noteOn(note: 64, velocity: 100))])
        let low = oplRender(backend, seconds: 0.25, rate: 44_100)
        #expect(oplRMS(low.l) > 0.001)
        #expect(oplFinite(low.l) && oplFinite(low.r))
        try backend.configure(sampleRate: 96_000)
        #expect(backend.sampleRate == 96_000)
        backend.reset(port: 0, standard: .gm1)
        oplSend(backend, [oplTimed(.noteOn(note: 64, velocity: 100))])
        let high = oplRender(backend, seconds: 0.25, rate: 96_000)
        #expect(oplRMS(high.l) > 0.001)
        #expect(oplFinite(high.l) && oplFinite(high.r))
    }

    @Test func emptyBankFallsBackToADLMIDI() {
        let made = OPL3Backend.make(bank: Data())
        #expect(made.fellBack)
        #expect(made.backend.id == "adlmidi")
    }

    /// The Swift output is the raw engine times the fixed level-match gain.
    /// Master volume stays at 1, so the 5 ms smoother contributes exactly 1.
    @Test func levelMatchScalesTheOutput() throws {
        #expect(OPL3Backend.levelMatchDB == -7.9)
        let gain = OPL3Backend.levelMatchGain
        #expect(gain > 0.40 && gain < 0.41)
        let made = OPL3Backend.make(sampleRate: 48_000)
        #expect(made.fellBack == false)
        let backend = try #require(made.backend as? OPL3Backend)
        let bank = try OPL3Backend.fatManBankForTesting()
        let raw = try #require(opl_new(48_000))
        defer { opl_free(raw) }
        let loaded: Int32 = bank.withUnsafeBytes { bytes in
            guard let base = bytes.baseAddress, bytes.count > 0 else { return -1 }
            return opl_load_wopl(raw, base.assumingMemoryBound(to: UInt8.self), bytes.count)
        }
        #expect(loaded == 0)
        #expect(opl_select_bank(raw, 0) == 1)
        opl_set_chips(raw, 4)
        opl_set_smart_clarity(raw, 0)
        opl_set_honky_trim(raw, 1)
        opl_set_mod_tremolo_trim(raw, 1)
        opl_reset(raw, 2)
        oplSend(backend, [oplTimed(.programChange(0)), oplTimed(.noteOn(note: 60, velocity: 108))])
        opl_program(raw, 0, 0)
        opl_note_on(raw, 0, 60, 108)
        let seconds = 0.2
        let block = 128
        let heard = oplRender(backend, seconds: seconds, blockSize: block)
        var rawL = [Float](repeating: 0, count: heard.l.count)
        var rawR = [Float](repeating: 0, count: heard.r.count)
        var done = 0
        while done < heard.l.count {
            let n = min(block, heard.l.count - done)
            rawL.withUnsafeMutableBufferPointer { lp in
                rawR.withUnsafeMutableBufferPointer { rp in
                    opl_render(raw, lp.baseAddress! + done, rp.baseAddress! + done, n)
                }
            }
            done += n
        }
        var worst: Float = 0
        for i in 0..<heard.l.count {
            worst = max(worst, abs(heard.l[i] - rawL[i] * gain))
            worst = max(worst, abs(heard.r[i] - rawR[i] * gain))
        }
        #expect(worst == 0)
        // Fat Man uses the Apogee law and the channel volume stays at the MIDI
        // default of 100, so one piano sits near 0.037. Still well above silence.
        #expect(oplPeak(rawL) > 0.02)
        #expect(oplPeak(heard.l) < oplPeak(rawL))
        #expect(oplFinite(heard.l) && oplFinite(heard.r))
    }

    /// The generic parameter entry point drives the same live trims as the
    /// direct setters (and ignores unknown keys), sample for sample.
    @Test func backendParameterKeysMatchDirectSetters() throws {
        let direct = try #require(OPL3Backend.make().backend as? OPL3Backend)
        let generic = try #require(OPL3Backend.make().backend as? OPL3Backend)
        for backend in [direct, generic] {
            backend.reset(port: 0, standard: .gm1)
            oplSend(
                backend, [oplTimed(.programChange(0)), oplTimed(.noteOn(note: 60, velocity: 108))])
        }
        direct.setSmartClarity(0.5)
        direct.setHonkyTrim(false)
        direct.setModTremoloTrim(false)
        generic.setBackendParameter(key: OPL3Backend.smartClarityParameterKey, value: 0.5)
        generic.setBackendParameter(key: OPL3Backend.honkyTrimParameterKey, value: 0)
        generic.setBackendParameter(key: OPL3Backend.modTremoloTrimParameterKey, value: 0)
        generic.setBackendParameter(key: 99, value: 1)
        let heardDirect = oplRender(direct, seconds: 0.2, blockSize: 128)
        let heardGeneric = oplRender(generic, seconds: 0.2, blockSize: 128)
        #expect(oplRMS(heardDirect.l) > 0.001)
        #expect(heardGeneric.l == heardDirect.l)
        #expect(heardGeneric.r == heardDirect.r)
    }
}
