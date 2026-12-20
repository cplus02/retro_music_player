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
    percussionBanks: Int = 0, percussionFixedNote: UInt8 = 0, percussionFlags: UInt8 = 0,
    version: Int = 2, delayOffMs: UInt16 = 0
) -> Data {
    var out = Data("WOPL3-BANK".utf8)
    out.append(0)
    out.append(contentsOf: [UInt8(version), 0])  // version LE
    out.append(contentsOf: [0, 1])  // melodic count BE = 1
    out.append(contentsOf: [0, UInt8(percussionBanks)])  // percussion count BE
    out.append(0)  // flags
    out.append(1)  // volume model
    // All bank headers first (layout per wopl_file.c), then instruments.
    for _ in 0..<(1 + percussionBanks) {
        out.append(contentsOf: [UInt8](repeating: 0, count: 32))  // bank name
        out.append(contentsOf: [0, 0])  // lsb, msb
    }
    let instSize = version >= 3 ? 66 : 62
    for _ in 0..<128 {
        var inst = [UInt8](repeating: 0, count: instSize)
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
        if version >= 3 {
            inst[62] = 0
            inst[63] = 0  // delayOn = 0 ms (BE)
            inst[64] = UInt8(delayOffMs >> 8)
            inst[65] = UInt8(delayOffMs & 0xFF)  // delayOff (BE)
        }
        out.append(contentsOf: inst)
    }
    for _ in 0..<percussionBanks {
        for _ in 0..<128 {
            var inst = [UInt8](repeating: 0, count: instSize)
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


/// Rhythm probe bank (Glimma probe4 parameters): short-decay drums at
/// keys 36/38/41/42/49 with rhythm flags; optionally sustained (EGT=1,
/// RR=15) for release tests.
private func makeRhythmBank(sustained: Bool = false) -> Data {
    let kinds: [UInt8: (UInt8, UInt8)] = [
        35: (0x08, 41),  // bass drum (second key, same voice)
        36: (0x08, 45),  // bass drum
        38: (0x10, 57),  // snare
        41: (0x18, 50),  // tom tom
        42: (0x28, 69),  // hi-hat
        49: (0x20, 76),  // cymbal
    ]
    var out = Data("WOPL3-BANK".utf8)
    out.append(0)
    out.append(contentsOf: [2, 0])
    out.append(contentsOf: [0, 1])
    out.append(contentsOf: [0, 1])
    out.append(0)
    out.append(1)
    for _ in 0..<2 {
        out.append(contentsOf: [UInt8](repeating: 0, count: 32))
        out.append(contentsOf: [0, 0])
    }
    for _ in 0..<128 { out.append(contentsOf: [UInt8](repeating: 0, count: 62)) }
    for key: UInt8 in 0...127 {
        var inst = [UInt8](repeating: 0, count: 62)
        if let (flags, fixed) = kinds[key] {
            inst[38] = fixed
            inst[39] = flags
            for i in 0..<4 {
                let base = 42 + i * 5
                inst[base] = sustained ? 0x21 : 0x01  // EGT(bit5) + multiple 1
                inst[base + 1] = 0x08
                inst[base + 2] = 0xFA  // AR 15, DR 10
                inst[base + 3] = sustained ? 0x0F : 0xC3  // SR/SL/RR
            }
        }
        out.append(contentsOf: inst)
    }
    return out
}

private func makeRhythmBackend(sustained: Bool = false) throws -> YMF262Backend {
    let backend = YMF262Backend()
    try backend.loadBank(makeRhythmBank(sustained: sustained))
    try backend.configure(sampleRate: 48_000)
    ymfSend(backend, [ymfTimed(.setDrumChannel(true), channel: 9)])
    _ = ymfRender(backend, seconds: 0.1, rate: 48_000)
    return backend
}

@discardableResult
private func rhythmHit(
    _ backend: YMF262Backend, key: UInt8, settle: Double = 0.6
) -> Double {
    ymfSend(backend, [ymfTimed(.noteOn(note: key, velocity: 127), channel: 9)])
    let burst = ymfRender(backend, seconds: 0.05, rate: 48_000)
    _ = ymfRender(backend, seconds: 0.2, rate: 48_000)
    ymfSend(backend, [ymfTimed(.noteOff(note: key, velocity: 0), channel: 9)])
    _ = ymfRender(backend, seconds: settle, rate: 48_000)
    return Double(ymfRMS(burst.l[...]))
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
    // count stays at zero even past capacity (73 notes on 4 chips = 72
    // voices); consume now returns the stolen count instead (WP-steal).
    let backend = try makeBackend()
    #expect(backend.consumeDroppedVoiceCount() == 0)
    for key in 0..<73 {
        ymfSend(backend, [ymfTimed(.noteOn(note: UInt8(key), velocity: 100))])
    }
    #expect(backend.consumeDroppedVoiceCount() == 1)  // the one steal; no drops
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
    let b6Writes = backend.recordedRegisterWrites().filter { $0.address == 0xB6 }
    #expect(!b6Writes.isEmpty && b6Writes.allSatisfy { $0.data & 0x20 == 0 })
    ymfSend(backend, [ymfTimed(.noteOn(note: 69, velocity: 127))])
    let melodic = ymfRender(backend, seconds: 0.15, rate: 48_000)
    #expect(ymfRMS(melodic.l[...]) > 0.001)
}

@Test func rhythmDrumsRepeatEveryHit() throws {
    let backend = try makeRhythmBackend()
    for key: UInt8 in [36, 38, 41, 42, 49] {
        let hits = [rhythmHit(backend, key: key), rhythmHit(backend, key: key), rhythmHit(backend, key: key)]
        for (index, rms) in hits.enumerated() {
            #expect(rms > 0.001, "key \(key) hit \(index + 1) RMS \(rms)")
        }
        let spread = (hits.max() ?? 0) / max(hits.min() ?? 1, 1e-9)
        #expect(spread < 1.122, "key \(key) hit spread \(spread) (>1 dB)")
    }
}

@Test func rhythmDrumsInterleavedSharedChannel() throws {
    let backend = try makeRhythmBackend()
    for key: UInt8 in [36, 42, 36, 42, 36, 42, 36, 42, 36, 42] {
        let rms = rhythmHit(backend, key: key, settle: 0.3)
        #expect(rms > 0.001, "interleaved key \(key) RMS \(rms)")
    }
}

@Test func rhythmSharedChannelDrumsSoundAsFirstHit() throws {
    let hh = try makeRhythmBackend()
    #expect(rhythmHit(hh, key: 42) > 0.001)
    let cym = try makeRhythmBackend()
    #expect(rhythmHit(cym, key: 49) > 0.001)
}

@Test func rhythmSustainedDrumReleasesOnNoteOff() throws {
    let backend = try makeRhythmBackend(sustained: true)
    ymfSend(backend, [ymfTimed(.noteOn(note: 42, velocity: 127), channel: 9)])
    let held = ymfRender(backend, seconds: 0.3, rate: 48_000)
    #expect(ymfRMS(held.l[...]) > 0.001)
    ymfSend(backend, [ymfTimed(.noteOff(note: 42, velocity: 0), channel: 9)])
    // RR=15: envelope closes fast; within 100 ms of audio all zero.
    let tail = ymfRender(backend, seconds: 0.1, rate: 48_000)
    #expect(tail.l[2400...].allSatisfy { $0 == 0 })
}

@Test func rhythmSharedChannelDrumsSoundTogether() throws {
    let backend = try makeRhythmBackend(sustained: true)
    func heldRMS(keys: [UInt8]) -> Float {
        backend.allSoundOff(port: 0)
        _ = ymfRender(backend, seconds: 0.05, rate: 48_000)
        for key in keys {
            ymfSend(backend, [ymfTimed(.noteOn(note: key, velocity: 127), channel: 9)])
        }
        let audio = ymfRender(backend, seconds: 0.3, rate: 48_000)
        for key in keys {
            ymfSend(backend, [ymfTimed(.noteOff(note: key, velocity: 0), channel: 9)])
        }
        return ymfRMS(audio.l[4800...])
    }
    let sd = heldRMS(keys: [38])
    let hh = heldRMS(keys: [42])
    let both = heldRMS(keys: [38, 42])
    #expect(both > max(sd, hh), "SD+HH \(both) vs SD \(sd) HH \(hh)")
    let bd = heldRMS(keys: [36])
    let bdSd = heldRMS(keys: [36, 38])
    #expect(bdSd > max(bd, sd), "BD+SD \(bdSd) vs BD \(bd) SD \(sd)")
}

@Test func rhythmWritesOnlyOwnOperatorsWithoutKeyOnBit() throws {
    let backend = try makeRhythmBackend()
    backend.setRegisterRecordingEnabled(true)
    ymfSend(backend, [ymfTimed(.noteOn(note: 38, velocity: 127), channel: 9)])
    let writes = backend.recordedRegisterWrites()
    let addresses = Set(writes.map(\.address))
    // Snare = op16 only: character/level/attack/sustain/wave at 0x34 family.
    for expected: UInt16 in [0x34, 0x54, 0x74, 0x94, 0xF4] {
        #expect(addresses.contains(expected), "missing \(String(format: "%02X", expected))")
    }
    // Hi-hat operator op13 (0x31 family) untouched by the snare hit.
    for forbidden: UInt16 in [0x31, 0x51, 0x71, 0x91, 0xF1] {
        #expect(!addresses.contains(forbidden), "unexpected \(String(format: "%02X", forbidden))")
    }
    // No key-on bit on rhythm physical channels' B registers.
    for addr: UInt16 in [0xB6, 0xB7, 0xB8] {
        for w in writes where w.address == addr {
            #expect(w.data & 0x20 == 0, "B\(addr) has key-on bit: \(w.data)")
        }
    }
}

@Test func resetControllersReleasesPedalHeldNotes() throws {
    let backend = YMF262Backend()
    try backend.loadBank(makeSynthWOPL())
    try backend.configure(sampleRate: 48_000)
    ymfSend(backend, [
        ymfTimed(.noteOn(note: 69, velocity: 127)),
        ymfTimed(.controlChange(controller: 64, value: 127)),
        ymfTimed(.noteOff(note: 69, velocity: 0)),
    ])
    _ = ymfRender(backend, seconds: 0.2, rate: 48_000)
    ymfSend(backend, [ymfTimed(.controlChange(controller: 121, value: 0))])
    var decayed = false
    for _ in 0..<12 {
        let block = ymfRender(backend, seconds: 0.25, rate: 48_000)
        if block.l.allSatisfy({ $0 == 0 }) && block.r.allSatisfy({ $0 == 0 }) {
            decayed = true
            break
        }
    }
    #expect(decayed, "pedal-held note must release on CC121")
}

@Test func resetControllersClearsModDepthBits() throws {
    let backend = YMF262Backend()
    try backend.loadBank(makeSynthWOPL(operatorAVEKF: 0xC1))
    try backend.configure(sampleRate: 48_000)
    backend.setRegisterRecordingEnabled(true)
    ymfSend(backend, [
        ymfTimed(.noteOn(note: 69, velocity: 127)),
        ymfTimed(.controlChange(controller: 1, value: 127)),
    ])
    _ = ymfRender(backend, seconds: 0.3, rate: 48_000)
    let beforeCount = backend.recordedRegisterWrites().count
    ymfSend(backend, [ymfTimed(.controlChange(controller: 121, value: 0))])
    let after = Array(backend.recordedRegisterWrites().dropFirst(beforeCount))
    let bdAfter = after.filter { $0.address == 0xBD }
    #expect(!bdAfter.isEmpty && bdAfter.allSatisfy { $0.data & 0xC0 == 0 })
}

@Test func resetControllersPreservesBendRange() throws {
    let backend = YMF262Backend()
    try backend.loadBank(makeSynthWOPL())
    try backend.configure(sampleRate: 48_000)
    ymfSend(backend, [
        ymfTimed(.pitchBendRange(semitones: 12, cents: 0)),
        ymfTimed(.noteOn(note: 69, velocity: 127)),
    ])
    _ = ymfRender(backend, seconds: 0.2, rate: 48_000)
    ymfSend(backend, [
        ymfTimed(.controlChange(controller: 121, value: 0)),
        ymfTimed(.pitchBend(value: 16_383)),
    ])
    let audio = ymfRender(backend, seconds: 0.3, rate: 48_000)
    var crossings = 0
    for i in 1..<audio.l.count where audio.l[i - 1] < 0 && audio.l[i] >= 0 {
        crossings += 1
    }
    let measured = Double(crossings) / (Double(audio.l.count) / 48_000)
    // Range still 12 semitones after CC121 -> full bend = A5 (880 Hz).
    #expect(abs(measured - 880) / 880 < 0.025, "measured \(measured) Hz")
}

@Test func portamentoGlidesBetweenLegatoNotes() throws {
    let backend = YMF262Backend()
    try backend.loadBank(makeSynthWOPL())
    try backend.configure(sampleRate: 48_000)
    func measureHZ(seconds: Double) -> Double {
        let audio = ymfRender(backend, seconds: seconds, rate: 48_000)
        var crossings = 0
        for i in 1..<audio.l.count where audio.l[i - 1] < 0 && audio.l[i] >= 0 {
            crossings += 1
        }
        return Double(crossings) / (Double(audio.l.count) / 48_000)
    }
    ymfSend(backend, [
        ymfTimed(.controlChange(controller: 65, value: 127)),
        ymfTimed(.controlChange(controller: 5, value: 127)),
        ymfTimed(.noteOn(note: 60, velocity: 127)),
    ])
    _ = ymfRender(backend, seconds: 0.2, rate: 48_000)
    // Legato second note: glides 60 -> 72 over 0.8 s (CC5=127).
    ymfSend(backend, [ymfTimed(.noteOn(note: 72, velocity: 127))])
    let early = measureHZ(seconds: 0.2)
    #expect(early > 270 && early < 500, "early glide freq \(early) Hz")
    _ = ymfRender(backend, seconds: 1.2, rate: 48_000)
    let settled = measureHZ(seconds: 0.3)
    #expect(abs(settled - 523.25) / 523.25 < 0.025, "settled \(settled) Hz")
}

@Test func portamentoOffLandsImmediately() throws {
    let backend = YMF262Backend()
    try backend.loadBank(makeSynthWOPL())
    try backend.configure(sampleRate: 48_000)
    ymfSend(backend, [
        ymfTimed(.controlChange(controller: 65, value: 127)),
        ymfTimed(.controlChange(controller: 5, value: 127)),
        ymfTimed(.noteOn(note: 60, velocity: 127)),
    ])
    _ = ymfRender(backend, seconds: 0.2, rate: 48_000)
    ymfSend(backend, [
        ymfTimed(.controlChange(controller: 65, value: 0)),
        ymfTimed(.noteOn(note: 72, velocity: 127)),
    ])
    let audio = ymfRender(backend, seconds: 0.3, rate: 48_000)
    // Measure only the last 0.15 s (skip any boundary samples).
    let tail = audio.l[7200...]
    var crossings = 0
    for i in 1..<tail.count where tail[tail.startIndex + i - 1] < 0 && tail[tail.startIndex + i] >= 0 {
        crossings += 1
    }
    let measured = Double(crossings) / (Double(tail.count) / 48_000)
    #expect(abs(measured - 523.25) / 523.25 < 0.025, "measured \(measured) Hz")
}

@Test func chipCountsOneFourSixBuildAndSound() throws {
    for chips in [1, 4, 6] {
        let backend = YMF262Backend()
        backend.setNumChips(chips)
        try backend.configure(sampleRate: 48_000)
        #expect(backend.numChipsForTesting() == chips)
        ymfSend(backend, [ymfTimed(.noteOn(note: 69, velocity: 127))])
        let audio = ymfRender(backend, seconds: 0.2, rate: 48_000)
        #expect(ymfRMS(audio.l[...]) > 0.001, "\(chips) chips silent")
    }
}

@Test func ailVolumeModelLeavesFMModulatorUnscaled() throws {
    // Fatman program 69, velocity 127, default CC7=100/CC11=127:
    // AIL midiVolume = 100 (see model_ail.c). FM modulator (connection
    // bit 0) keeps patch TL; carrier loudness scales by 100/127.
    let backend = try makeBackend()
    let fatman = try Data(contentsOf: URL(fileURLWithPath: fatmanPath()))
    let bank = try WOPLBankParser.parse(fatman)
    let patch = bank.melodicBanks[0].instruments[69]
    backend.setRegisterRecordingEnabled(true)
    ymfSend(backend, [
        ymfTimed(.programChange(69)),
        ymfTimed(.noteOn(note: 48, velocity: 127)),
    ])
    let writes = backend.recordedRegisterWrites()
    func levelWrite(_ reg: UInt16) -> UInt8? {
        writes.last { $0.address == reg }?.data
    }
    // Channel 0: modulator level reg 0x40 (WOPL ops[1]), carrier 0x43 (ops[0]).
    if patch.fbConn1 & 1 == 0 {
        #expect(levelWrite(0x40) == patch.ops[1].kslTl)
    }
    let carPatch = Int(patch.ops[0].kslTl & 0x3F)
    let expectedCar = 63 - (63 - carPatch) * 100 / 127
    #expect(levelWrite(0x43) == (patch.ops[0].kslTl & 0xC0) | UInt8(expectedCar))
}

private func fatmanPath() -> String {
    var url = URL(fileURLWithPath: #filePath)
    url.deleteLastPathComponent()
    url.deleteLastPathComponent()
    url.deleteLastPathComponent()
    return url
        .appendingPathComponent("Sources/MidiBackends/OPL3/fatman.wopl")
        .path
}

@Test func releaseProtectionBlocksReuseDuringDelayOff() throws {
    // With free slots available, a note-on during delayOff goes to a
    // free slot, not the still-releasing voice (upstream OffDelay:
    // releasing channels score below free/finished ones).
    let backend = YMF262Backend()
    try backend.loadBank(makeSynthWOPL(version: 3, delayOffMs: 5000))
    backend.setNumChips(1)
    try backend.configure(sampleRate: 48_000)
    backend.setRegisterRecordingEnabled(true)
    for key in [48, 49, 50] {
        ymfSend(backend, [ymfTimed(.noteOn(note: UInt8(key), velocity: 100))])
    }
    _ = ymfRender(backend, seconds: 0.05, rate: 48_000)
    ymfSend(backend, [ymfTimed(.noteOff(note: 48, velocity: 0))])
    _ = ymfRender(backend, seconds: 0.05, rate: 48_000)  // 50 ms << 5 s
    let before = backend.recordedRegisterWrites().count
    ymfSend(backend, [ymfTimed(.noteOn(note: 51, velocity: 100))])
    #expect(!backend.lastAllocationOutcomeForTesting().contains(.stolen))
    let after = Array(backend.recordedRegisterWrites().dropFirst(before))
    // Released slot was channel 0; the new noteOn keyed a free slot (3).
    #expect(!after.contains { $0.address == 0xB0 && $0.data & 0x20 != 0 })
    #expect(after.contains { $0.address == 0xB3 && $0.data & 0x20 != 0 })
}

@Test func releasedSlotReusableAfterDelayOffWithSameInstrumentPreference() throws {
    let backend = YMF262Backend()
    try backend.loadBank(makeSynthWOPL(version: 3, delayOffMs: 100))
    backend.setNumChips(1)
    try backend.configure(sampleRate: 48_000)
    backend.setRegisterRecordingEnabled(true)
    // Fill all 18 slots: key 48 on program 0 (channel 0), keys 49-65 on
    // program 1. Release the program-0 voice and one program-1 voice.
    ymfSend(backend, [
        ymfTimed(.noteOn(note: 48, velocity: 100)),
        ymfTimed(.programChange(1)),
    ])
    for key in 49..<66 {
        ymfSend(backend, [ymfTimed(.noteOn(note: UInt8(key), velocity: 100))])
    }
    _ = ymfRender(backend, seconds: 0.05, rate: 48_000)
    ymfSend(backend, [
        ymfTimed(.noteOff(note: 48, velocity: 0)),
        ymfTimed(.noteOff(note: 49, velocity: 0)),
    ])
    _ = ymfRender(backend, seconds: 0.4, rate: 48_000)  // advance past 100 ms
    let before = backend.recordedRegisterWrites().count
    ymfSend(backend, [
        ymfTimed(.programChange(0)),
        ymfTimed(.noteOn(note: 66, velocity: 100)),
    ])
    #expect(!backend.lastAllocationOutcomeForTesting().contains(.stolen))
    let after = Array(backend.recordedRegisterWrites().dropFirst(before))
    // Same-instrument (program 0) finished slot channel 0 is reused.
    #expect(after.contains { $0.address == 0xB0 && $0.data & 0x20 != 0 })
    #expect(!after.contains { $0.address == 0xB1 && $0.data & 0x20 != 0 })
}

@Test func delayOffMaxDoesNotHardLock() throws {
    // delayOffMs == 0xFFFF: the countdown is ~65.5 s of audio, not
    // permanent (expiry itself is proven at allocator level in
    // OPL3DataLayerTests). Here: with every slot sounding except the
    // protected release, the releasing voice is reused before any
    // sounding voice is stolen; once all slots sound, stealing resumes.
    let backend = YMF262Backend()
    try backend.loadBank(makeSynthWOPL(version: 3, delayOffMs: 0xFFFF))
    backend.setNumChips(1)
    try backend.configure(sampleRate: 48_000)
    for key in 48..<66 {
        ymfSend(backend, [ymfTimed(.noteOn(note: UInt8(key), velocity: 100))])
    }
    ymfSend(backend, [ymfTimed(.noteOff(note: 48, velocity: 0))])
    _ = ymfRender(backend, seconds: 0.2, rate: 48_000)
    ymfSend(backend, [ymfTimed(.noteOn(note: 66, velocity: 100))])
    #expect(!backend.lastAllocationOutcomeForTesting().contains(.stolen))
    ymfSend(backend, [ymfTimed(.noteOn(note: 67, velocity: 100))])
    #expect(backend.lastAllocationOutcomeForTesting().contains(.stolen))
}


@Test func sameNoteOverlapRetriggersSingleVoice() throws {
    // Deliberate semantic (spec section 3): same channel + same pitch
    // still held, pressed again -> retrigger the one voice (unlike
    // libADLMIDI general mode, which stacks a new voice).
    let backend = try makeBackend()
    backend.setRegisterRecordingEnabled(true)
    ymfSend(backend, [ymfTimed(.noteOn(note: 60, velocity: 100))])
    _ = ymfRender(backend, seconds: 0.05, rate: 48_000)
    let before = backend.recordedRegisterWrites().count
    ymfSend(backend, [ymfTimed(.noteOn(note: 60, velocity: 100))])
    let outcome = backend.lastAllocationOutcomeForTesting()
    #expect(outcome.contains(.retrigger))
    #expect(!outcome.contains(.stolen))
    let after = Array(backend.recordedRegisterWrites().dropFirst(before))
    let keyedChannels = Set(
        after.filter { $0.data & 0x20 != 0 && (0xB0...0xB5).contains($0.address) }
            .map(\.address))
    #expect(keyedChannels == [0xB0])  // still exactly one sounding voice
}

@Test func releaseProtectionLeavesLowPolyphonyUntouched() throws {
    // Bach-shaped regression: a few held notes, one released inside its
    // delayOff window, one new note -> new note takes a free slot and
    // the other held voices get no key-off writes (never stolen).
    let backend = YMF262Backend()
    try backend.loadBank(makeSynthWOPL(version: 3, delayOffMs: 5000))
    try backend.configure(sampleRate: 48_000)
    backend.setRegisterRecordingEnabled(true)
    for key in [48, 49, 50] {
        ymfSend(backend, [ymfTimed(.noteOn(note: UInt8(key), velocity: 100))])
    }
    _ = ymfRender(backend, seconds: 0.05, rate: 48_000)
    ymfSend(backend, [ymfTimed(.noteOff(note: 48, velocity: 0))])
    _ = ymfRender(backend, seconds: 0.05, rate: 48_000)
    let before = backend.recordedRegisterWrites().count
    ymfSend(backend, [ymfTimed(.noteOn(note: 51, velocity: 100))])
    #expect(!backend.lastAllocationOutcomeForTesting().contains(.stolen))
    let after = Array(backend.recordedRegisterWrites().dropFirst(before))
    // Held voices on channels 1/2 untouched: no writes to their B regs.
    #expect(!after.contains { $0.address == 0xB1 || $0.address == 0xB2 })
    // New note landed on the next free slot (channel 3).
    #expect(after.contains { $0.address == 0xB3 && $0.data & 0x20 != 0 })
    let audio = ymfRender(backend, seconds: 0.1, rate: 48_000)
    #expect(ymfRMS(audio.l[...]) > 0.001)
}

@Test func stolenVoiceIsCountedAndDiagnosed() throws {
    // 4 chips = 72 voices held; the 73rd steals a sounding voice.
    // Poll order mirrors the core: consume first, then read diagnostic.
    let backend = try makeBackend()
    for key in 0..<72 {
        ymfSend(backend, [ymfTimed(.noteOn(note: UInt8(key), velocity: 100))])
    }
    #expect(backend.consumeDroppedVoiceCount() == 0)
    ymfSend(backend, [ymfTimed(.noteOn(note: 72, velocity: 100))])
    #expect(backend.consumeDroppedVoiceCount() == 1)
    #expect(backend.droppedVoiceDiagnostic == .ymf262VoiceStolen)
    ymfSend(backend, [ymfTimed(.noteOn(note: 73, velocity: 100))])
    #expect(backend.consumeDroppedVoiceCount() == 1)
    #expect(backend.droppedVoiceDiagnostic == .ymf262VoiceDropped)
}

@Test func noStealNoDiagnostic() throws {
    let backend = try makeBackend()
    for key in 0..<72 {
        ymfSend(backend, [ymfTimed(.noteOn(note: UInt8(key), velocity: 100))])
    }
    #expect(backend.consumeDroppedVoiceCount() == 0)  // within capacity
    // Same-note retriggers never steal.
    for _ in 0..<3 {
        ymfSend(backend, [ymfTimed(.noteOn(note: 10, velocity: 100))])
    }
    #expect(backend.consumeDroppedVoiceCount() == 0)
    // Reusing a finished (delayOff elapsed) voice is not a steal.
    ymfSend(backend, [ymfTimed(.noteOff(note: 10, velocity: 0))])
    _ = ymfRender(backend, seconds: 0.6, rate: 48_000)  // advance past fatman delayOff
    ymfSend(backend, [ymfTimed(.noteOn(note: 72, velocity: 100))])
    #expect(backend.consumeDroppedVoiceCount() == 0)
    #expect(!backend.lastAllocationOutcomeForTesting().contains(.stolen))
}

@Test func stolenDiagnosticReportedOncePerSong() throws {
    func fill(_ backend: YMF262Backend) {
        for key in 0..<72 {
            ymfSend(backend, [ymfTimed(.noteOn(note: UInt8(key), velocity: 100))])
        }
    }
    func steal(_ backend: YMF262Backend, key: UInt8) -> DiagnosticCode {
        ymfSend(backend, [ymfTimed(.noteOn(note: key, velocity: 100))])
        #expect(backend.consumeDroppedVoiceCount() == 1)
        return backend.droppedVoiceDiagnostic
    }
    let backend = try makeBackend()
    fill(backend)
    #expect(steal(backend, key: 72) == .ymf262VoiceStolen)
    // allSoundOff + reset do not clear the once-per-song flag.
    backend.allSoundOff(port: 0)
    backend.reset(port: 0, standard: .gm1)
    fill(backend)
    #expect(steal(backend, key: 72) == .ymf262VoiceDropped)
    #expect(steal(backend, key: 73) == .ymf262VoiceDropped)
    #expect(steal(backend, key: 74) == .ymf262VoiceDropped)
    #expect(steal(backend, key: 75) == .ymf262VoiceDropped)
    // A fresh instance (new song load) reports stolen again.
    let fresh = try makeBackend()
    fill(fresh)
    #expect(steal(fresh, key: 72) == .ymf262VoiceStolen)
}

@Test func rhythmStealIsCountedOnce() throws {
    // Held bass drum (key 36) then key 35 (also bass drum): the allocator
    // steals the BD voice; the steal must count exactly once on the
    // rhythm path (probe-steal-rhythm scenario).
    let backend = try makeRhythmBackend()
    _ = backend.consumeDroppedVoiceCount()
    ymfSend(backend, [ymfTimed(.noteOn(note: 36, velocity: 100), channel: 9)])
    _ = backend.consumeDroppedVoiceCount()
    ymfSend(backend, [ymfTimed(.noteOn(note: 35, velocity: 100), channel: 9)])
    #expect(backend.lastAllocationOutcomeForTesting().contains(.stolen))
    #expect(backend.consumeDroppedVoiceCount() == 1)
    #expect(backend.droppedVoiceDiagnostic == .ymf262VoiceStolen)
}
