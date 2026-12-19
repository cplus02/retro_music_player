// SPDX-License-Identifier: GPL-3.0-or-later
// WP2b-1: YMF262Backend shell acceptance (sound, pitch through the
// resampler, pan law, velocity, stealing, 4-op register order,
// allNotesOff/allSoundOff, determinism, unconfigured safety).

import Foundation
import MidiCompat
import MidiEngineCore
import Testing

@testable import MidiBackends

private func ymfTimed(_ event: BackendEvent, channel: UInt8 = 0) -> TimedBackendEvent {
    TimedBackendEvent(sampleOffset: 0, port: 0, channel: channel, event: event)
}

private func ymfSend(_ backend: YMF262Backend, _ events: [TimedBackendEvent]) {
    events.withUnsafeBufferPointer { backend.send($0) }
}

private func ymfRender(
    _ backend: YMF262Backend, seconds: Double, rate: Int, blockSize: Int = 512
) -> (l: [Float], r: [Float]) {
    let frames = Int(Double(rate) * seconds)
    var l = [Float](repeating: 0, count: frames)
    var r = [Float](repeating: 0, count: frames)
    var done = 0
    while done < frames {
        let n = min(blockSize, frames - done)
        l.withUnsafeMutableBufferPointer { lp in
            r.withUnsafeMutableBufferPointer { rp in
                backend.render(
                    left: lp.baseAddress! + done, right: rp.baseAddress! + done,
                    frameCount: n)
            }
        }
        done += n
    }
    return (l, r)
}

private func ymfRMS(_ s: ArraySlice<Float>) -> Float {
    guard !s.isEmpty else { return 0 }
    var sum: Float = 0
    for v in s { sum += v * v }
    return (sum / Float(s.count)).squareRoot()
}

private func ymfPeak(_ s: ArraySlice<Float>) -> Float {
    s.reduce(0) { max($0, abs($1)) }
}

private func makeBackend(rate: Double = 48_000) throws -> YMF262Backend {
    let backend = YMF262Backend()
    try backend.configure(sampleRate: rate)
    return backend
}

/// Minimal v2 WOPL: one melodic bank, 128 identical pure-sine instruments
/// (modulator TL 63 silent, carrier TL 0) unless `fourOperator`.
private func makeSynthWOPL(
    fourOperator: Bool = false, operatorAVEKF: UInt8 = 0x01,
    percussionBanks: Int = 0, percussionFixedNote: UInt8 = 0, percussionFlags: UInt8 = 0
) -> Data {
    var out = Data("WOPL3-BANK".utf8)
    out.append(0)
    out.append(contentsOf: [2, 0])  // version 2 LE
    out.append(contentsOf: [0, 1])  // melodic count BE = 1
    out.append(contentsOf: [0, UInt8(percussionBanks)])  // percussion count BE
    out.append(0)  // flags
    out.append(1)  // volume model
    // All bank headers first (layout per wopl_file.c), then instruments.
    for _ in 0..<(1 + percussionBanks) {
        out.append(contentsOf: [UInt8](repeating: 0, count: 32))  // bank name
        out.append(contentsOf: [0, 0])  // lsb, msb
    }
    for _ in 0..<128 {
        var inst = [UInt8](repeating: 0, count: 62)
        inst[39] = fourOperator ? 0x01 : 0x00  // flags: four-operator
        // ops start at 42, 5 bytes each: modulator TL 0x3F for odd indices.
        for i in 0..<4 {
            let base = 42 + i * 5
            inst[base] = operatorAVEKF  // multiple 1 (+AM/VIB enables if set)
            inst[base + 1] = i % 2 == 1 ? 0x3F : 0x00  // TL
            inst[base + 2] = 0xF0  // attack 15, decay 0
            inst[base + 3] = 0x77  // sustain 7, release 7
            inst[base + 4] = 0x00
        }
        out.append(contentsOf: inst)
    }
    for _ in 0..<percussionBanks {
        for _ in 0..<128 {
            var inst = [UInt8](repeating: 0, count: 62)
            inst[38] = percussionFixedNote
            inst[39] = percussionFlags
            for i in 0..<4 {
                let base = 42 + i * 5
                inst[base] = operatorAVEKF
                inst[base + 1] = i % 2 == 1 ? 0x3F : 0x00
                inst[base + 2] = 0xF0
                inst[base + 3] = 0x77
                inst[base + 4] = 0x00
            }
            out.append(contentsOf: inst)
        }
    }
    return out
}

@Test func silentBeforeNoteOnSoundAfter() throws {
    let backend = try makeBackend()
    let before = ymfRender(backend, seconds: 0.1, rate: 48_000)
    #expect(before.l.allSatisfy { $0 == 0 } && before.r.allSatisfy { $0 == 0 })
    ymfSend(backend, [ymfTimed(.noteOn(note: 60, velocity: 100))])
    let sounding = ymfRender(backend, seconds: 0.2, rate: 48_000)
    #expect(ymfRMS(sounding.l[...]) > 0)
    ymfSend(backend, [ymfTimed(.noteOff(note: 60, velocity: 0))])
    // Release decays to digital zero within 5 s (poll 0.25 s blocks).
    var decayed = false
    for _ in 0..<20 {
        let block = ymfRender(backend, seconds: 0.25, rate: 48_000)
        if block.l.allSatisfy({ $0 == 0 }) && block.r.allSatisfy({ $0 == 0 }) {
            decayed = true
            break
        }
    }
    #expect(decayed)
}

@Test func pitchThroughResamplerAtDeviceRates() throws {
    let backend = YMF262Backend()
    try backend.loadBank(makeSynthWOPL())
    for rate in [44_100.0, 48_000, 96_000, 192_000] {
        try backend.configure(sampleRate: rate)
        ymfSend(backend, [ymfTimed(.noteOn(note: 69, velocity: 127))])
        let audio = ymfRender(backend, seconds: 1.0, rate: Int(rate))
        ymfSend(backend, [ymfTimed(.noteOff(note: 69, velocity: 0))])
        let skip = Int(rate * 0.4)
        var crossings = 0
        for i in (skip + 1)..<audio.l.count where audio.l[i - 1] < 0 && audio.l[i] >= 0 {
            crossings += 1
        }
        let measured = Double(crossings) / (Double(audio.l.count - skip) / rate)
        #expect(abs(measured - 440) / 440 < 0.025, "rate \(rate): measured \(measured) Hz")
    }
}

@Test func panThreeStateLaw() throws {
    let backend = try makeBackend()
    let cases: [(pan: UInt8, expectLeft: Bool, expectRight: Bool)] = [
        (0, true, false), (47, true, false), (48, true, true),
        (64, true, true), (79, true, true), (80, false, true), (127, false, true),
    ]
    var key: UInt8 = 60
    for c in cases {
        ymfSend(
            backend,
            [
                ymfTimed(.controlChange(controller: 10, value: c.pan)),
                ymfTimed(.noteOn(note: key, velocity: 100)),
            ])
        let audio = ymfRender(backend, seconds: 0.1, rate: 48_000)
        #expect((ymfRMS(audio.l[...]) > 0) == c.expectLeft, "pan \(c.pan) left")
        #expect((ymfRMS(audio.r[...]) > 0) == c.expectRight, "pan \(c.pan) right")
        backend.allSoundOff(port: 0)
        _ = ymfRender(backend, seconds: 0.05, rate: 48_000)
        key += 1
    }
}

@Test func velocityIsMonotonic() throws {
    var peaks: [Float] = []
    for velocity: UInt8 in [127, 64, 16] {
        let backend = try makeBackend()
        ymfSend(backend, [ymfTimed(.noteOn(note: 60, velocity: velocity))])
        let audio = ymfRender(backend, seconds: 0.2, rate: 48_000)
        peaks.append(ymfPeak(audio.l[...]))
    }
    #expect(peaks[0] > peaks[1] && peaks[1] > peaks[2] && peaks[2] > 0)
}

@Test func seventyThirdNoteStealsAndAllSoundOffSilences() throws {
    let backend = try makeBackend()
    for key in 0..<73 {
        ymfSend(backend, [ymfTimed(.noteOn(note: UInt8(key), velocity: 100))])
    }
    #expect(backend.lastAllocationOutcomeForTesting().contains(.stolen))
    let sounding = ymfRender(backend, seconds: 0.1, rate: 48_000)
    #expect(ymfRMS(sounding.l[...]) > 0)
    backend.allSoundOff(port: 0)
    let silenced = ymfRender(backend, seconds: 0.05, rate: 48_000)
    #expect(silenced.l.allSatisfy { $0 == 0 } && silenced.r.allSatisfy { $0 == 0 })
}

@Test func fourOperatorBytePreservedAcrossAllocations() throws {
    let backend = YMF262Backend()
    try backend.loadBank(makeSynthWOPL(fourOperator: true))
    try backend.configure(sampleRate: 48_000)
    backend.setRegisterRecordingEnabled(true)
    ymfSend(backend, [ymfTimed(.noteOn(note: 60, velocity: 100))])  // channel 0 pair
    ymfSend(backend, [ymfTimed(.noteOn(note: 61, velocity: 100), channel: 1)])  // channel 1 pair
    let writes = backend.recordedRegisterWrites()
    let fouropWrites = writes.enumerated().filter { $0.element.address == 0x104 }
    #expect(fouropWrites.count >= 2)
    if fouropWrites.count >= 2 {
        #expect(fouropWrites[0].element.data == 0x01)
        #expect(fouropWrites[1].element.data == 0x03)  // first pair's bit preserved
    }
    // Both channels of each pair keyed on (B0 for masters, B3/B4 partners).
    let keyAddrs = writes.filter { $0.address & 0xF0 == 0xB0 && $0.data & 0x20 != 0 }.map(\.address)
    #expect(keyAddrs.contains(0xB0) && keyAddrs.contains(0xB3))
    #expect(keyAddrs.contains(0xB1) && keyAddrs.contains(0xB4))
    // 0x104 write precedes the first operator register write.
    if let firstFour = fouropWrites.first?.offset,
        let firstOp = writes.firstIndex(where: {
            (0x20...0x35).contains($0.address) || (0x40...0x55).contains($0.address)
                || (0x120...0x135).contains($0.address)
        })
    {
        #expect(firstFour < firstOp)
    }
}

@Test func allNotesOffLeavesTailAllSoundOffIsInstant() throws {
    let backend = try makeBackend()
    ymfSend(backend, [ymfTimed(.noteOn(note: 60, velocity: 100))])
    _ = ymfRender(backend, seconds: 0.1, rate: 48_000)
    backend.allNotesOff(port: 0)
    let tail = ymfRender(backend, seconds: 0.05, rate: 48_000)
    #expect(tail.l.contains { $0 != 0 })  // release tail still ringing
    backend.allSoundOff(port: 0)
    let cut = ymfRender(backend, seconds: 0.05, rate: 48_000)
    #expect(cut.l.allSatisfy { $0 == 0 } && cut.r.allSatisfy { $0 == 0 })
}

@Test func deterministicAcrossInstances() throws {
    func renderOnce() throws -> [Float] {
        let backend = try makeBackend()
        ymfSend(
            backend,
            [
                ymfTimed(.noteOn(note: 60, velocity: 100)),
                ymfTimed(.noteOn(note: 64, velocity: 90), channel: 1),
                ymfTimed(.controlChange(controller: 10, value: 32)),
            ])
        return ymfRender(backend, seconds: 1.0, rate: 48_000).l
    }
    #expect(try renderOnce() == renderOnce())
}

@Test func unconfiguredRendersSilenceAndToleratesSend() {
    let backend = YMF262Backend()
    ymfSend(
        backend,
        [
            ymfTimed(.noteOn(note: 60, velocity: 100)),
            ymfTimed(.controlChange(controller: 7, value: 10)),
        ])
    let audio = ymfRender(backend, seconds: 0.05, rate: 48_000)
    #expect(audio.l.allSatisfy { $0 == 0 } && audio.r.allSatisfy { $0 == 0 })
    backend.allNotesOff(port: 0)
    backend.allSoundOff(port: 0)
    backend.reset(port: 0, standard: .gm1)
}

@Test func growingChipsKeepsSoundingVoices() throws {
    let backend = YMF262Backend()
    backend.setNumChips(1)
    try backend.configure(sampleRate: 48_000)
    for key in 48..<66 {
        ymfSend(backend, [ymfTimed(.noteOn(note: UInt8(key), velocity: 100))])
    }
    let before = ymfRender(backend, seconds: 0.1, rate: 48_000)
    #expect(ymfPeak(before.l[...]) > 0)
    backend.setNumChips(6)
    let after = ymfRender(backend, seconds: 0.05, rate: 48_000)
    #expect(ymfPeak(after.l[...]) > 0)  // held voices still sounding
    // 90 more distinct notes fill the remaining slots without stealing.
    for ch in 1...5 {
        for key in 48..<66 {
            ymfSend(
                backend,
                [ymfTimed(.noteOn(note: UInt8(key), velocity: 100), channel: UInt8(ch))])
        }
    }
    #expect(!backend.lastAllocationOutcomeForTesting().contains(.stolen))
    let full = ymfRender(backend, seconds: 0.05, rate: 48_000)
    #expect(ymfPeak(full.l[...]) > 0)
}

@Test func shrinkingChipsSilencesAndRebuilds() throws {
    let backend = YMF262Backend()
    backend.setNumChips(6)
    try backend.configure(sampleRate: 48_000)
    for key in 48..<67 {
        ymfSend(backend, [ymfTimed(.noteOn(note: UInt8(key), velocity: 100))])
    }
    let before = ymfRender(backend, seconds: 0.1, rate: 48_000)
    #expect(ymfPeak(before.l[...]) > 0)
    backend.setNumChips(1)
    let silenced = ymfRender(backend, seconds: 0.05, rate: 48_000)
    #expect(silenced.l.allSatisfy { $0 == 0 } && silenced.r.allSatisfy { $0 == 0 })
    for key in 48..<66 {
        ymfSend(backend, [ymfTimed(.noteOn(note: UInt8(key), velocity: 100))])
    }
    let after = ymfRender(backend, seconds: 0.1, rate: 48_000)
    #expect(ymfPeak(after.l[...]) > 0)
}

@Test func shrinkWhileSilentKeepsPitch() throws {
    let backend = YMF262Backend()
    try backend.loadBank(makeSynthWOPL())
    backend.setNumChips(6)
    try backend.configure(sampleRate: 48_000)
    backend.setNumChips(2)
    ymfSend(backend, [ymfTimed(.noteOn(note: 69, velocity: 127))])
    let audio = ymfRender(backend, seconds: 1.0, rate: 48_000)
    let skip = Int(48_000 * 0.4)
    var crossings = 0
    for i in (skip + 1)..<audio.l.count where audio.l[i - 1] < 0 && audio.l[i] >= 0 {
        crossings += 1
    }
    let measured = Double(crossings) / (Double(audio.l.count - skip) / 48_000)
    #expect(abs(measured - 440) / 440 < 0.025, "measured \(measured) Hz")
}

@Test func droppedVoiceCounterStaysZeroWhileStealingIsPossible() throws {
    // The allocator always finds a voice to steal, so the dropped-note
    // counter stays at zero even past capacity (73 notes on 4 chips = 72
    // voices); it only counts a nil allocation.
    let backend = try makeBackend()
    #expect(backend.consumeDroppedVoiceCount() == 0)
    for key in 0..<73 {
        ymfSend(backend, [ymfTimed(.noteOn(note: UInt8(key), velocity: 100))])
    }
    #expect(backend.consumeDroppedVoiceCount() == 0)
    backend.allSoundOff(port: 0)
    ymfSend(backend, [ymfTimed(.noteOn(note: 60, velocity: 100))])
    #expect(backend.consumeDroppedVoiceCount() == 0)
}

@Test func concurrentRenderAndSendDoesNotCrash() throws {
    // Render thread + send thread hammering the same backend (TSan
    // evidence for WP2b-2): must not crash and must stay finite.
    let backend = try makeBackend()
    let group = DispatchGroup()
    let renderQueue = DispatchQueue(label: "ymf262-test-render")
    let sendQueue = DispatchQueue(label: "ymf262-test-send")
    group.enter()
    renderQueue.async {
        for _ in 0..<200 {
            var left = [Float](repeating: 0, count: 512)
            var right = [Float](repeating: 0, count: 512)
            left.withUnsafeMutableBufferPointer { lp in
                right.withUnsafeMutableBufferPointer { rp in
                    backend.render(left: lp.baseAddress!, right: rp.baseAddress!, frameCount: 512)
                }
            }
        }
        group.leave()
    }
    group.enter()
    sendQueue.async {
        for i in 0..<200 {
            let note = UInt8(48 + (i % 24))
            if i % 2 == 0 {
                ymfSend(backend, [ymfTimed(.noteOn(note: note, velocity: 100))])
            } else {
                ymfSend(backend, [ymfTimed(.noteOff(note: note, velocity: 0))])
            }
        }
        group.leave()
    }
    let finished = group.wait(timeout: .now() + 600) == .success
    #expect(finished)
    guard finished else { return }  // never render alongside the bg thread
    let audio = ymfRender(backend, seconds: 0.05, rate: 48_000)
    #expect(audio.l.allSatisfy { $0.isFinite } && audio.r.allSatisfy { $0.isFinite })
}

@Test func calibrationGainIsChipCountInvariant() throws {
    // Same moderate-density pattern on 1 vs 6 chips: summed output RMS
    // must match (the gain law has no chip-count term).
    func renderPattern(chips: Int) throws -> Float {
        let backend = YMF262Backend()
        backend.setNumChips(chips)
        try backend.configure(sampleRate: 48_000)
        for ch in 0..<4 {
            for key in [48, 55, 62, 67] {
                ymfSend(
                    backend,
                    [ymfTimed(.noteOn(note: UInt8(key), velocity: 90), channel: UInt8(ch))])
            }
        }
        let audio = ymfRender(backend, seconds: 0.5, rate: 48_000)
        return ymfRMS(audio.l[...])
    }
    let one = try renderPattern(chips: 1)
    let six = try renderPattern(chips: 6)
    #expect(one > 0 && six > 0)
    let db = abs(20 * Foundation.log10(one / six))
    #expect(db < 1.0, "1-chip vs 6-chip RMS diff \(db) dB")
}

@Test func pitchBendShiftsSoundingNote() throws {
    let backend = YMF262Backend()
    try backend.loadBank(makeSynthWOPL())
    try backend.configure(sampleRate: 48_000)
    func measuredHz() -> Double {
        let audio = ymfRender(backend, seconds: 0.3, rate: 48_000)
        var crossings = 0
        for i in 1..<audio.l.count where audio.l[i - 1] < 0 && audio.l[i] >= 0 {
            crossings += 1
        }
        return Double(crossings) / (Double(audio.l.count) / 48_000)
    }
    ymfSend(backend, [ymfTimed(.noteOn(note: 69, velocity: 127))])
    _ = ymfRender(backend, seconds: 0.2, rate: 48_000)  // settle attack
    #expect(abs(measuredHz() - 440) / 440 < 0.025)
    // Full bend at default range 2 semitones -> B4 (493.88 Hz).
    ymfSend(backend, [ymfTimed(.pitchBend(value: 16_383))])
    _ = ymfRender(backend, seconds: 0.05, rate: 48_000)
    #expect(abs(measuredHz() - 493.88) / 493.88 < 0.025)
    // Center bend restores pitch.
    ymfSend(backend, [ymfTimed(.pitchBend(value: 8192))])
    _ = ymfRender(backend, seconds: 0.05, rate: 48_000)
    #expect(abs(measuredHz() - 440) / 440 < 0.025)
    // Range 12 semitones: full bend -> A5 (880 Hz).
    ymfSend(
        backend,
        [
            ymfTimed(.pitchBendRange(semitones: 12, cents: 0)),
            ymfTimed(.pitchBend(value: 16_383)),
        ])
    _ = ymfRender(backend, seconds: 0.05, rate: 48_000)
    #expect(abs(measuredHz() - 880) / 880 < 0.025)
}

@Test func sustainPedalHoldsReleasedNotes() throws {
    let backend = YMF262Backend()
    try backend.loadBank(makeSynthWOPL())
    try backend.configure(sampleRate: 48_000)
    ymfSend(backend, [ymfTimed(.noteOn(note: 69, velocity: 127))])
    _ = ymfRender(backend, seconds: 0.15, rate: 48_000)
    // Pedal down, then note-off: note must keep sounding.
    ymfSend(
        backend,
        [
            ymfTimed(.controlChange(controller: 64, value: 127)),
            ymfTimed(.noteOff(note: 69, velocity: 0)),
        ])
    let held = ymfRender(backend, seconds: 0.3, rate: 48_000)
    #expect(ymfRMS(held.l[7200...]) > 0.001)
    // Pedal up releases the held note; it decays to zero.
    ymfSend(backend, [ymfTimed(.controlChange(controller: 64, value: 0))])
    var decayed = false
    for _ in 0..<12 {
        let block = ymfRender(backend, seconds: 0.25, rate: 48_000)
        if block.l.allSatisfy({ $0 == 0 }) && block.r.allSatisfy({ $0 == 0 }) {
            decayed = true
            break
        }
    }
    #expect(decayed)
}

@Test func modWheelAddsAudibleVibratoTremolo() throws {
    let backend = YMF262Backend()
    try backend.loadBank(makeSynthWOPL(operatorAVEKF: 0xC1))
    try backend.configure(sampleRate: 48_000)
    func windowRMSVariation() -> Double {
        // Coefficient of variation of 50 ms window RMS over 1.5 s.
        let audio = ymfRender(backend, seconds: 1.5, rate: 48_000)
        let win = 2400
        var rmsValues: [Double] = []
        for start in stride(from: 0, to: audio.l.count - win, by: win) {
            rmsValues.append(Double(ymfRMS(audio.l[start..<(start + win)])))
        }
        let mean = rmsValues.reduce(0, +) / Double(rmsValues.count)
        let variance =
            rmsValues.reduce(0) { $0 + ($1 - mean) * ($1 - mean) }
            / Double(rmsValues.count)
        return variance.squareRoot() / mean
    }
    backend.setRegisterRecordingEnabled(true)
    ymfSend(backend, [ymfTimed(.noteOn(note: 69, velocity: 127))])
    _ = ymfRender(backend, seconds: 1.5, rate: 48_000)  // settle gain law
    let calm = windowRMSVariation()
    ymfSend(backend, [ymfTimed(.controlChange(controller: 1, value: 127))])
    let wobbly = windowRMSVariation()
    #expect(calm < 0.08, "steady tone CV \(calm)")
    #expect(wobbly > calm * 2, "mod wheel wobble CV \(wobbly) vs calm \(calm)")
    let bdWrites = backend.recordedRegisterWrites().filter { $0.address == 0xBD }
    #expect(bdWrites.contains { ($0.data & 0xC0) == 0xC0 })
}

@Test func channelVolumeAndExpressionUpdateSoundingVoices() throws {
    let backend = YMF262Backend()
    try backend.loadBank(makeSynthWOPL())
    try backend.configure(sampleRate: 48_000)
    ymfSend(backend, [ymfTimed(.noteOn(note: 69, velocity: 127))])
    _ = ymfRender(backend, seconds: 0.3, rate: 48_000)
    let loud = ymfRender(backend, seconds: 0.2, rate: 48_000)
    let loudRMS = ymfRMS(loud.l[...])
    // CC7 to zero: carrier TL +48 (~-36 dB) -> RMS collapses.
    ymfSend(backend, [ymfTimed(.controlChange(controller: 7, value: 0))])
    let quiet = ymfRender(backend, seconds: 0.2, rate: 48_000)
    let quietRMS = ymfRMS(quiet.l[...])
    #expect(loudRMS > 0 && quietRMS < loudRMS / 4, "loud \(loudRMS) quiet \(quietRMS)")
    // CC7 back to full, then CC11 to zero: expression term +48 again.
    ymfSend(
        backend,
        [
            ymfTimed(.controlChange(controller: 7, value: 127)),
            ymfTimed(.controlChange(controller: 11, value: 0)),
        ])
    let exprQuiet = ymfRender(backend, seconds: 0.2, rate: 48_000)
    #expect(ymfRMS(exprQuiet.l[...]) < loudRMS / 4)
    ymfSend(backend, [ymfTimed(.controlChange(controller: 11, value: 127))])
    let restored = ymfRender(backend, seconds: 0.2, rate: 48_000)
    #expect(ymfRMS(restored.l[...]) > loudRMS / 2)
}

@Test func polyPressureDetunesSoundingVoice() throws {
    let backend = YMF262Backend()
    try backend.loadBank(makeSynthWOPL())
    try backend.configure(sampleRate: 48_000)
    func measuredHz() -> Double {
        let audio = ymfRender(backend, seconds: 0.3, rate: 48_000)
        var crossings = 0
        for i in 1..<audio.l.count where audio.l[i - 1] < 0 && audio.l[i] >= 0 {
            crossings += 1
        }
        return Double(crossings) / (Double(audio.l.count) / 48_000)
    }
    ymfSend(backend, [ymfTimed(.noteOn(note: 69, velocity: 127))])
    _ = ymfRender(backend, seconds: 0.2, rate: 48_000)
    #expect(abs(measuredHz() - 440) / 440 < 0.025)
    // Max poly pressure: +100 cents -> 466.16 Hz.
    ymfSend(backend, [ymfTimed(.polyPressure(note: 69, pressure: 127))])
    _ = ymfRender(backend, seconds: 0.05, rate: 48_000)
    #expect(abs(measuredHz() - 466.16) / 466.16 < 0.025)
    // Pressure on a different note does not affect this voice.
    ymfSend(backend, [ymfTimed(.polyPressure(note: 70, pressure: 127))])
    _ = ymfRender(backend, seconds: 0.05, rate: 48_000)
    #expect(abs(measuredHz() - 466.16) / 466.16 < 0.025)
}

@Test func drumChannelForcesFixedNote() throws {
    // Percussion bank: every patch fixed at note 69. Key 36 on the drum
    // channel (9) must sound at 440 Hz, not 65.4 Hz.
    let backend = YMF262Backend()
    try backend.loadBank(makeSynthWOPL(percussionBanks: 1, percussionFixedNote: 69))
    try backend.configure(sampleRate: 48_000)
    ymfSend(backend, [ymfTimed(.noteOn(note: 36, velocity: 127), channel: 9)])
    _ = ymfRender(backend, seconds: 0.2, rate: 48_000)
    let audio = ymfRender(backend, seconds: 0.3, rate: 48_000)
    var crossings = 0
    for i in 1..<audio.l.count where audio.l[i - 1] < 0 && audio.l[i] >= 0 {
        crossings += 1
    }
    let measured = Double(crossings) / (Double(audio.l.count) / 48_000)
    #expect(abs(measured - 440) / 440 < 0.025, "measured \(measured) Hz")
}

@Test func rhythmDrumSoundsViaBDTrigger() throws {
    // Percussion patch flagged bass-drum rhythm (0x08): with a rhythm bank
    // loaded, rhythm mode turns on, the drum triggers via BD bit 4, and
    // melodic voices still sound on the same backend.
    let backend = YMF262Backend()
    try backend.loadBank(
        makeSynthWOPL(percussionBanks: 1, percussionFixedNote: 45, percussionFlags: 0x08))
    try backend.configure(sampleRate: 48_000)
    backend.setRegisterRecordingEnabled(true)
    ymfSend(backend, [ymfTimed(.noteOn(note: 36, velocity: 127), channel: 9)])
    let drum = ymfRender(backend, seconds: 0.15, rate: 48_000)
    #expect(ymfRMS(drum.l[...]) > 0.001)
    let bdWrites = backend.recordedRegisterWrites().filter { $0.address == 0xBD }
    #expect(bdWrites.contains { ($0.data & 0x30) == 0x30 })  // rhythmEnable | BD trigger
    ymfSend(backend, [ymfTimed(.noteOn(note: 69, velocity: 127))])
    let melodic = ymfRender(backend, seconds: 0.15, rate: 48_000)
    #expect(ymfRMS(melodic.l[...]) > 0.001)
}
