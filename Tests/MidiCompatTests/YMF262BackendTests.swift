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
    // Bare backend: bundled GM default (dmxopl, builtin model).
    let backend = YMF262Backend()
    try backend.configure(sampleRate: rate)
    return backend
}

/// Explicit old AIL fatman bank (Tests/Fixtures/fatman.wopl, volume
/// model 6). Only for tests that truly pin custom-bank AIL semantics
/// (midiVolume law, 48/80 pan thresholds) or fatman's
/// one-voice-per-note capacity arithmetic -- pinned to 4 chips here
/// (72 notes fill them exactly), since the backend default is now
/// 12 chips; the GM default program 0 is pseudo-4op, two voices per
/// note, which would break those counts.
private func makeAILBackend(rate: Double = 48_000) throws -> YMF262Backend {
    let backend = YMF262Backend()
    try backend.loadBank(Data(contentsOf: URL(fileURLWithPath: fatmanPath())))
    backend.setNumChips(4)
    try backend.configure(sampleRate: rate)
    return backend
}

/// Minimal v2 WOPL: one melodic bank, 128 identical pure-sine instruments
/// (modulator TL 63 silent, carrier TL 0) unless `fourOperator`.
private func makeSynthWOPL(
    fourOperator: Bool = false, operatorAVEKF: UInt8 = 0x01,
    percussionBanks: Int = 0, percussionFixedNote: UInt8 = 0, percussionFlags: UInt8 = 0,
    version: Int = 2, delayOffMs: UInt16 = 0,
    fbConn1: UInt8 = 0, fbConn2: UInt8 = 0, operatorTLs: [UInt8]? = nil,
    silentPrograms: Set<Int> = [], secondMelodicBankLSB: UInt8? = nil,
    secondBankSilent: Bool = false
) -> Data {
    let melodicBanks = secondMelodicBankLSB == nil ? 1 : 2
    var out = Data("WOPL3-BANK".utf8)
    out.append(0)
    out.append(contentsOf: [UInt8(version), 0])  // version LE
    out.append(contentsOf: [0, UInt8(melodicBanks)])  // melodic count BE
    out.append(contentsOf: [0, UInt8(percussionBanks)])  // percussion count BE
    out.append(0)  // flags
    out.append(1)  // volume model
    // All bank headers first (layout per wopl_file.c), then instruments.
    for bank in 0..<(melodicBanks + percussionBanks) {
        var header = [UInt8](repeating: 0, count: 32)  // bank name
        if bank == 1, let lsb = secondMelodicBankLSB {
            header += [lsb, 0]  // header layout: LSB byte, then MSB byte
        } else {
            header += [0, 0]
        }
        out.append(contentsOf: header)
    }
    let instSize = version >= 3 ? 66 : 62
    for bank in 0..<melodicBanks {
        for program in 0..<128 {
            let silent =
                silentPrograms.contains(program)
                || (bank == 1 && secondBankSilent)
            var inst = [UInt8](repeating: 0, count: instSize)
            inst[39] = fourOperator ? 0x01 : 0x00  // flags: four-operator
            inst[40] = fbConn1  // pair 1 connection bit (0=FM, 1=AM)
            inst[41] = fbConn2  // pair 2 connection bit (0=FM, 1=AM)
            // ops start at 42, 5 bytes each: modulator TL 0x3F for odd indices.
            for i in 0..<4 {
                let base = 42 + i * 5
                inst[base] = operatorAVEKF  // multiple 1 (+AM/VIB enables if set)
                inst[base + 1] =
                    silent
                    ? 0x3F
                    : (operatorTLs?[i] ?? (i % 2 == 1 ? 0x3F : 0x00))  // TL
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
    let backend = try makeAILBackend()  // 48/80 pan law is the custom-bank law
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

@Test func defaultTwelveChipsFill216SlotsThenStealAndAllSoundOffSilences() throws {
    // Actual backend default: 12 chips (max too) = 216 melodic slots
    // on the single-voice synth bank (no rhythm reservation). The
    // 216th note still allocates fresh; the 217th must steal.
    #expect(YMF262Backend.defaultNumChips == 12)
    #expect(YMF262Backend.maxNumChips == 12)
    let clamped = YMF262Backend()
    clamped.setNumChips(99)
    #expect(clamped.numChipsForTesting() == 12, "chip count clamps at max 12")
    let backend = YMF262Backend()
    try backend.loadBank(makeSynthWOPL())
    try backend.configure(sampleRate: 48_000)
    #expect(backend.numChipsForTesting() == 12)
    _ = backend.consumeDroppedVoiceCount()
    var sent = 0
    var maxChip = -1
    // Channel 9 is the drum channel: the synth bank has no
    // percussion bank, so its notes would not allocate at all.
    // 12 melodic channels x 18 keys = 216 distinct notes.
    outer: for ch in [UInt8(0), 1, 2, 3, 4, 5, 6, 7, 8, 10, 11, 12] {
        for key in 36..<54 {
            if sent >= 216 { break outer }
            ymfSend(
                backend,
                [ymfTimed(.noteOn(note: UInt8(key), velocity: 100), channel: ch)])
            sent += 1
            if let alloc = backend.lastAllocationForTesting() {
                maxChip = max(maxChip, alloc.slot.chip)
            }
        }
    }
    #expect(sent == 216)
    #expect(maxChip == 11, "allocation reached chip 11 of 12, max \(maxChip)")
    let fullOutcome = backend.lastAllocationOutcomeForTesting()
    #expect(!fullOutcome.contains(.stolen) && !fullOutcome.contains(.silentReclaimed))
    #expect(backend.consumeDroppedVoiceCount() == 0)
    // 217th distinct note (ch12, key 54 is the next unsent combo).
    ymfSend(backend, [ymfTimed(.noteOn(note: 54, velocity: 100), channel: 12)])
    #expect(backend.lastAllocationOutcomeForTesting().contains(.stolen))
    #expect(!backend.lastAllocationOutcomeForTesting().contains(.silentReclaimed))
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
    _ = ymfRender(backend, seconds: 0.05, rate: 48_000)  // flush any deferred (one native sample) key-ons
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
    // Single-voice synth bank: 18 notes fill 1 chip exactly (the GM
    // default program 0 is pseudo-4op at two slots per note).
    let backend = YMF262Backend()
    try backend.loadBank(makeSynthWOPL())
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
    let backend = try makeAILBackend()  // 1 voice/note: 73rd note = exactly 1 steal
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
    // must match (the gain law has no chip-count term). Program 73
    // "Flute" (GENMIDI bank 0, flags 0x00 = plain 2-op, single voice
    // per note) is selected explicitly: the default program 0 is
    // pseudo-4op (two voices per note), so 16 notes would need 32
    // channels and overflow a single chip's 18, breaking the pattern.
    func renderPattern(chips: Int) throws -> Float {
        let backend = YMF262Backend()
        backend.setNumChips(chips)
        try backend.configure(sampleRate: 48_000)
        for ch in 0..<4 {
            ymfSend(
                backend,
                [ymfTimed(.programChange(73), channel: UInt8(ch))])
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
        let hits = [
            rhythmHit(backend, key: key), rhythmHit(backend, key: key),
            rhythmHit(backend, key: key),
        ]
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
    ymfSend(
        backend,
        [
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
    ymfSend(
        backend,
        [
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
    ymfSend(
        backend,
        [
            ymfTimed(.pitchBendRange(semitones: 12, cents: 0)),
            ymfTimed(.noteOn(note: 69, velocity: 127)),
        ])
    _ = ymfRender(backend, seconds: 0.2, rate: 48_000)
    ymfSend(
        backend,
        [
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
    ymfSend(
        backend,
        [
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
    ymfSend(
        backend,
        [
            ymfTimed(.controlChange(controller: 65, value: 127)),
            ymfTimed(.controlChange(controller: 5, value: 127)),
            ymfTimed(.noteOn(note: 60, velocity: 127)),
        ])
    _ = ymfRender(backend, seconds: 0.2, rate: 48_000)
    ymfSend(
        backend,
        [
            ymfTimed(.controlChange(controller: 65, value: 0)),
            ymfTimed(.noteOn(note: 72, velocity: 127)),
        ])
    let audio = ymfRender(backend, seconds: 0.3, rate: 48_000)
    // Measure only the last 0.15 s (skip any boundary samples).
    let tail = audio.l[7200...]
    var crossings = 0
    for i in 1..<tail.count
    where tail[tail.startIndex + i - 1] < 0 && tail[tail.startIndex + i] >= 0 {
        crossings += 1
    }
    let measured = Double(crossings) / (Double(tail.count) / 48_000)
    #expect(abs(measured - 523.25) / 523.25 < 0.025, "measured \(measured) Hz")
}

@Test func fourOperatorPortamentoKeepsPartnerInSync() throws {
    // WP4 (probe5): the 2-operator glide test cannot catch the partner
    // half of a 4-operator voice staying at the starting pitch while
    // the master glides. A 4-operator pair shares one pitch, so the
    // master and partner channels must carry identical A0/B0 at every
    // glide step, moving monotonically from note 60 toward note 72.
    let backend = YMF262Backend()
    try backend.loadBank(makeSynthWOPL(fourOperator: true))
    try backend.configure(sampleRate: 48_000)
    backend.setRegisterRecordingEnabled(true)
    ymfSend(
        backend,
        [
            ymfTimed(.controlChange(controller: 65, value: 127)),
            ymfTimed(.controlChange(controller: 5, value: 127)),
            ymfTimed(.noteOn(note: 60, velocity: 127)),
        ])
    _ = ymfRender(backend, seconds: 0.3, rate: 48_000)
    func lastAB(_ channel: Int) -> (a: UInt8, b: UInt8)? {
        var a: UInt8?
        var b: UInt8?
        for write in backend.recordedRegisterWrites() {
            if write.address == UInt16(0xA0 + channel) { a = write.data }
            if write.address == UInt16(0xB0 + channel) { b = write.data }
        }
        guard let a, let b else { return nil }
        return (a, b)
    }
    func hertz(_ ab: (a: UInt8, b: UInt8)) -> Double {
        let fnum = Int(ab.a) | ((Int(ab.b) & 0x03) << 8)
        let block = (Int(ab.b) >> 2) & 0x07
        return Double(fnum) * pow(2.0, Double(block)) * 14_318_180.0
            / (288.0 * 1_048_576.0)
    }
    let writesBeforeLegato = backend.recordedRegisterWrites()
    let fouropBefore = writesBeforeLegato.last { $0.address == 0x104 }?.data ?? 0
    // Legato: new note down, old note released right after (probe5).
    ymfSend(
        backend,
        [
            ymfTimed(.noteOn(note: 72, velocity: 127)),
            ymfTimed(.noteOff(note: 60, velocity: 0)),
        ])
    let legatoWrites = Array(backend.recordedRegisterWrites().dropFirst(writesBeforeLegato.count))
    guard let fouropAfter = legatoWrites.last(where: { $0.address == 0x104 })?.data else {
        Issue.record("legato noteOn wrote no 0x104 four-operator byte")
        return
    }
    let newBits = fouropAfter & ~fouropBefore
    #expect(newBits != 0 && newBits & (newBits - 1) == 0, "0x104 new bits \(newBits)")
    let bit = newBits.trailingZeroBitCount
    let master = bit < 3 ? bit : bit + 6
    let partner = master + 3
    #expect(OPL3RegisterPlan.fourOperatorBit(masterChannel: master) == bit)
    var previousHertz = 261.63  // note 60
    for _ in 0..<6 {
        let audio = ymfRender(backend, seconds: 0.07, rate: 48_000)
        #expect(ymfRMS(audio.l[...]) > 0.001, "silent during 4-op glide")
        guard let masterAB = lastAB(master), let partnerAB = lastAB(partner) else {
            Issue.record("missing A0/B0 for 4-op pair \(master)/\(partner) during glide")
            return
        }
        #expect(masterAB.b & 0x20 != 0 && partnerAB.b & 0x20 != 0, "pair not keyed on")
        #expect(
            masterAB.a == partnerAB.a && masterAB.b == partnerAB.b,
            "partner desync: master \(masterAB) partner \(partnerAB)")
        let freq = hertz(masterAB)
        #expect(freq > previousHertz && freq < 523.25, "glide freq \(freq) Hz")
        previousHertz = freq
    }
    _ = ymfRender(backend, seconds: 1.0, rate: 48_000)
    guard let masterAB = lastAB(master), let partnerAB = lastAB(partner) else {
        Issue.record("missing A0/B0 for 4-op pair \(master)/\(partner) after glide")
        return
    }
    #expect(masterAB.a == partnerAB.a && masterAB.b == partnerAB.b)
    let settled = hertz(masterAB)
    #expect(abs(settled - 523.25) / 523.25 < 0.025, "settled \(settled) Hz")
}

@Test func chipCountsOneFourSixTwelveBuildAndSound() throws {
    for chips in [1, 4, 6, 12] {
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
    let backend = try makeAILBackend()
    let fatman = try Data(contentsOf: URL(fileURLWithPath: fatmanPath()))
    let bank = try WOPLBankParser.parse(fatman)
    let patch = bank.melodicBanks[0].instruments[69]
    backend.setRegisterRecordingEnabled(true)
    ymfSend(
        backend,
        [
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

@Test func fourOperatorAILScaleFlagsFollowUpstreamDoOpsRows() throws {
    // WP4: every row of upstream libADLMIDI's do_ops table must be
    // distinguishable in the written TL registers. Patch TLs per WOPL
    // op (car1, mod1, car2, mod2) are 10/20/30/40; at velocity 127
    // with default CC7=100/CC11=127 the AIL midiVolume is 100, so a
    // scaled op writes 63-(63-patch)*100/127 (22/30/38/45) and an
    // unscaled op keeps its patch TL. WOPL->level reg: car1 0x43,
    // mod1 0x40, car2 0x4B, mod2 0x48. Scale flags (car1, mod1,
    // car2, mod2) per do_ops: FM-FM (F,F,T,F), AM-FM (F,T,T,F),
    // FM-AM (T,F,T,F), AM-AM (F,T,T,T) — the AM-AM first-pair carrier
    // is NOT scaled, unlike the second pair's.
    let rows: [(name: String, fb1: UInt8, fb2: UInt8, at100: [UInt8], at50: [UInt8])] = [
        ("FM-FM", 0, 0, [10, 20, 38, 40], [10, 20, 51, 40]),
        ("AM-FM", 1, 0, [10, 30, 38, 40], [10, 47, 51, 40]),
        ("FM-AM", 0, 1, [22, 20, 38, 40], [43, 20, 51, 40]),
        ("AM-AM", 1, 1, [10, 30, 38, 45], [10, 47, 51, 54]),
    ]
    let levelRegs: [UInt16] = [0x43, 0x40, 0x4B, 0x48]  // WOPL ops 0,1,2,3
    for row in rows {
        let backend = YMF262Backend()
        try backend.loadBank(
            makeSynthWOPL(
                fourOperator: true, fbConn1: row.fb1, fbConn2: row.fb2,
                operatorTLs: [10, 20, 30, 40]))
        try backend.configure(sampleRate: 48_000)
        backend.setRegisterRecordingEnabled(true)
        ymfSend(backend, [ymfTimed(.noteOn(note: 69, velocity: 127))])
        func levels() -> [UInt8?] {
            let writes = backend.recordedRegisterWrites()
            return levelRegs.map { reg in writes.last { $0.address == reg }?.data }
        }
        #expect(levels() == row.at100.map { Optional($0) }, "\(row.name) note-on TLs")
        let audio = ymfRender(backend, seconds: 0.1, rate: 48_000)
        #expect(ymfRMS(audio.l[...]) > 0.001, "\(row.name) silent")
        // Live CC7 update must re-apply the same per-op scale flags
        // (midiVolume 50): scaled ops move, unscaled ops stay at patch.
        ymfSend(backend, [ymfTimed(.controlChange(controller: 7, value: 50))])
        #expect(levels() == row.at50.map { Optional($0) }, "\(row.name) CC7 TLs")
    }
}

private func fatmanPath() -> String {
    var url = URL(fileURLWithPath: #filePath)
    url.deleteLastPathComponent()
    url.deleteLastPathComponent()
    return
        url
        .appendingPathComponent("Fixtures/fatman.wopl")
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
    _ = ymfRender(backend, seconds: 0.02, rate: 48_000)  // flush any deferred key-on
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
    ymfSend(
        backend,
        [
            ymfTimed(.noteOn(note: 48, velocity: 100)),
            ymfTimed(.programChange(1)),
        ])
    for key in 49..<66 {
        ymfSend(backend, [ymfTimed(.noteOn(note: UInt8(key), velocity: 100))])
    }
    _ = ymfRender(backend, seconds: 0.05, rate: 48_000)
    ymfSend(
        backend,
        [
            ymfTimed(.noteOff(note: 48, velocity: 0)),
            ymfTimed(.noteOff(note: 49, velocity: 0)),
        ])
    _ = ymfRender(backend, seconds: 0.4, rate: 48_000)  // advance past 100 ms
    let before = backend.recordedRegisterWrites().count
    ymfSend(
        backend,
        [
            ymfTimed(.programChange(0)),
            ymfTimed(.noteOn(note: 66, velocity: 100)),
        ])
    #expect(!backend.lastAllocationOutcomeForTesting().contains(.stolen))
    _ = ymfRender(backend, seconds: 0.02, rate: 48_000)  // flush any deferred key-on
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
    let backend = try makeAILBackend()  // single-voice retrigger pin
    backend.setRegisterRecordingEnabled(true)
    ymfSend(backend, [ymfTimed(.noteOn(note: 60, velocity: 100))])
    _ = ymfRender(backend, seconds: 0.05, rate: 48_000)
    let before = backend.recordedRegisterWrites().count
    ymfSend(backend, [ymfTimed(.noteOn(note: 60, velocity: 100))])
    let outcome = backend.lastAllocationOutcomeForTesting()
    #expect(outcome.contains(.retrigger))
    #expect(!outcome.contains(.stolen))
    let immediate = Array(backend.recordedRegisterWrites().dropFirst(before))
    // Retriggering a slot whose KON bit is already set must key off
    // first and defer the new key-on by one native sample: no B0
    // key-on write may appear before the next render.
    #expect(!immediate.contains { $0.address == 0xB0 && $0.data & 0x20 != 0 })
    _ = ymfRender(backend, seconds: 0.05, rate: 48_000, blockSize: 32)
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
    _ = ymfRender(backend, seconds: 0.02, rate: 48_000)  // flush any deferred key-on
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
    let backend = try makeAILBackend()  // 72-note capacity arithmetic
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
    let backend = try makeAILBackend()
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
    let backend = try makeAILBackend()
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
    let fresh = try makeAILBackend()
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

@Test func sameNoteAfterReleaseBendDoesNotResurrectOldSlot() throws {
    // Same pitch off -> on again inside the koff (delayOff) window:
    // the new noteOn must take a fresh slot (slot 0 is protected while
    // releasing). A following pitch bend matches voices by
    // channel+note, so it must bend only the new voice: re-keying the
    // old slot would resurrect it, and the final note-off (which only
    // releases sounding voices) could never silence it again.
    let backend = YMF262Backend()
    try backend.loadBank(makeSynthWOPL(version: 3, delayOffMs: 5000))
    try backend.configure(sampleRate: 48_000)
    backend.setRegisterRecordingEnabled(true)
    ymfSend(
        backend,
        [
            ymfTimed(.pitchBendRange(semitones: 12, cents: 0)),
            ymfTimed(.noteOn(note: 60, velocity: 100)),
        ])
    _ = ymfRender(backend, seconds: 0.1, rate: 48_000)
    ymfSend(backend, [ymfTimed(.noteOff(note: 60, velocity: 0))])
    _ = ymfRender(backend, seconds: 0.05, rate: 48_000)  // 50 ms << 5 s koff
    let beforeSecondOn = backend.recordedRegisterWrites().count
    ymfSend(backend, [ymfTimed(.noteOn(note: 60, velocity: 100))])
    let secondOn = Array(backend.recordedRegisterWrites().dropFirst(beforeSecondOn))
    // New slot (channel 1) keyed; protected old slot (channel 0) not.
    #expect(secondOn.contains { $0.address == 0xB1 && $0.data & 0x20 != 0 })
    #expect(!secondOn.contains { $0.address == 0xB0 && $0.data & 0x20 != 0 })
    _ = ymfRender(backend, seconds: 0.1, rate: 48_000)
    let beforeBend = backend.recordedRegisterWrites().count
    ymfSend(backend, [ymfTimed(.pitchBend(value: 16_383))])
    let bendWrites = Array(backend.recordedRegisterWrites().dropFirst(beforeBend))
    // The bend reaches the new voice...
    #expect(bendWrites.contains { $0.address == 0xB1 && $0.data & 0x20 != 0 })
    // ...but never re-keys the released old slot.
    #expect(!bendWrites.contains { $0.address == 0xB0 && $0.data & 0x20 != 0 })
    ymfSend(backend, [ymfTimed(.noteOff(note: 60, velocity: 0))])
    // Both tails must decay: a resurrected old slot would hold its
    // sustain level forever and never reach digital zero.
    var decayed = false
    for _ in 0..<20 {
        let block = ymfRender(backend, seconds: 0.25, rate: 48_000)
        if block.l.allSatisfy({ $0 == 0 }) && block.r.allSatisfy({ $0 == 0 }) {
            decayed = true
            break
        }
    }
    #expect(decayed, "released old slot must not be resurrected by bend")
}

@Test func resetControllersPreservesProgramAndResetsExpressionAndBend() throws {
    // Program 1 is the silent fixture; control note on program 0
    // proves the backend sounds. CC121 must keep program 1 (silent
    // again after reset) while resetting expression and bend value
    // on the sounding program-0 voice.
    let backend = YMF262Backend()
    try backend.loadBank(makeSynthWOPL(silentPrograms: [1]))
    try backend.configure(sampleRate: 48_000)
    func measuredHz(_ audio: (l: [Float], r: [Float])) -> Double {
        // Steady-state window: skip the first 20 ms, where the
        // resampler transient from the bend/expression switch rings.
        let start = 960  // 20 ms at 48 kHz
        var crossings = 0
        for i in (start + 1)..<audio.l.count where audio.l[i - 1] < 0 && audio.l[i] >= 0 {
            crossings += 1
        }
        return Double(crossings) / (Double(audio.l.count - start) / 48_000)
    }
    ymfSend(
        backend,
        [
            ymfTimed(.pitchBendRange(semitones: 12, cents: 0)),
            ymfTimed(.noteOn(note: 69, velocity: 127)),
            ymfTimed(.pitchBend(value: 16_383)),
        ])
    let loudBent = ymfRender(backend, seconds: 0.3, rate: 48_000)
    let loudRMS = ymfRMS(loudBent.l[...])
    #expect(loudRMS > 0.001)
    #expect(abs(measuredHz(loudBent) - 880) / 880 < 0.025, "bent pitch \(measuredHz(loudBent))")
    // Expression to zero quiets the sounding voice, then CC121 resets
    // expression (127) and bend (center): loud again at 440 Hz.
    ymfSend(backend, [ymfTimed(.controlChange(controller: 11, value: 0))])
    _ = ymfRender(backend, seconds: 0.1, rate: 48_000)
    ymfSend(backend, [ymfTimed(.controlChange(controller: 121, value: 0))])
    let reset = ymfRender(backend, seconds: 0.3, rate: 48_000)
    #expect(ymfRMS(reset.l[...]) > loudRMS / 2, "expression must reset on CC121")
    #expect(abs(measuredHz(reset) - 440) / 440 < 0.025, "bend must center on CC121")
    // Program preservation: switch to silent program 1, CC121, next
    // note stays on program 1 and remains silent (a reset to program
    // 0 would sound).
    backend.allSoundOff(port: 0)
    _ = ymfRender(backend, seconds: 0.05, rate: 48_000)
    ymfSend(
        backend,
        [
            ymfTimed(.programChange(1)),
            ymfTimed(.noteOn(note: 69, velocity: 127)),
        ])
    let silent1 = ymfRender(backend, seconds: 0.2, rate: 48_000)
    #expect(ymfRMS(silent1.l[...]) < loudRMS / 10, "silent-program control")
    backend.allSoundOff(port: 0)
    _ = ymfRender(backend, seconds: 0.05, rate: 48_000)
    ymfSend(
        backend,
        [
            ymfTimed(.controlChange(controller: 121, value: 0)),
            ymfTimed(.noteOn(note: 71, velocity: 127)),
        ])
    let silent2 = ymfRender(backend, seconds: 0.2, rate: 48_000)
    #expect(ymfRMS(silent2.l[...]) < loudRMS / 10, "CC121 must preserve program")
}

@Test func resetControllersPreservesBankVolumeAndPan() throws {
    // Second melodic bank (LSB 1) is silent in the fixture. CC121 must
    // preserve CC32 bank select, CC7 volume and CC10 pan (RP-015
    // resets neither bank select nor volume/pan).
    let backend = YMF262Backend()
    try backend.loadBank(makeSynthWOPL(secondMelodicBankLSB: 1, secondBankSilent: true))
    try backend.configure(sampleRate: 48_000)
    ymfSend(backend, [ymfTimed(.noteOn(note: 60, velocity: 127))])
    let loud = ymfRender(backend, seconds: 0.2, rate: 48_000)
    let loudRMS = ymfRMS(loud.l[...])
    #expect(loudRMS > 0.001)
    backend.allSoundOff(port: 0)
    _ = ymfRender(backend, seconds: 0.05, rate: 48_000)
    // Bank select LSB=1 (silent bank) + volume 0 + pan far right.
    ymfSend(
        backend,
        [
            ymfTimed(.controlChange(controller: 32, value: 1)),
            ymfTimed(.controlChange(controller: 7, value: 0)),
            ymfTimed(.controlChange(controller: 10, value: 127)),
            ymfTimed(.noteOn(note: 60, velocity: 127)),
        ])
    _ = ymfRender(backend, seconds: 0.15, rate: 48_000)
    ymfSend(backend, [ymfTimed(.controlChange(controller: 121, value: 0))])
    // Raise only volume explicitly: bank preservation alone decides
    // silence here (a reset bank select would pick loud bank 0).
    backend.allSoundOff(port: 0)
    _ = ymfRender(backend, seconds: 0.05, rate: 48_000)
    ymfSend(
        backend,
        [
            ymfTimed(.controlChange(controller: 7, value: 127)),
            ymfTimed(.noteOn(note: 62, velocity: 127)),
        ])
    let after = ymfRender(backend, seconds: 0.2, rate: 48_000)
    #expect(
        ymfRMS(after.l[...]) < loudRMS / 10 && ymfRMS(after.r[...]) < loudRMS / 10,
        "CC121 must preserve bank select")
    // Pan preservation: back on bank 0 (CC32 set explicitly here),
    // preserved pan 127 is right-only (left silent). Reset pan would
    // be center.
    ymfSend(backend, [ymfTimed(.controlChange(controller: 32, value: 0))])
    backend.allSoundOff(port: 0)
    _ = ymfRender(backend, seconds: 0.05, rate: 48_000)
    ymfSend(backend, [ymfTimed(.noteOn(note: 64, velocity: 127))])
    let panned = ymfRender(backend, seconds: 0.2, rate: 48_000)
    #expect(ymfRMS(panned.r[...]) > loudRMS / 2, "pan-preserved control must sound")
    #expect(
        ymfRMS(panned.l[...]) < ymfRMS(panned.r[...]) / 10,
        "CC121 must preserve pan")
    // Volume preservation: volume 0 survives CC121 (a reset to the
    // CC7 default 100 would sound). Fresh note, no volume raise.
    backend.allSoundOff(port: 0)
    _ = ymfRender(backend, seconds: 0.05, rate: 48_000)
    ymfSend(
        backend,
        [
            ymfTimed(.controlChange(controller: 7, value: 0)),
            ymfTimed(.noteOn(note: 65, velocity: 127)),
        ])
    _ = ymfRender(backend, seconds: 0.1, rate: 48_000)
    ymfSend(
        backend,
        [
            ymfTimed(.controlChange(controller: 121, value: 0)),
            ymfTimed(.noteOn(note: 67, velocity: 127)),
        ])
    let volAfter = ymfRender(backend, seconds: 0.2, rate: 48_000)
    #expect(
        ymfRMS(volAfter.l[...]) < loudRMS / 10 && ymfRMS(volAfter.r[...]) < loudRMS / 10,
        "CC121 must preserve volume")
}

/// First key-on B-register address written after `before` (the slot a
/// note-on allocated; derived rather than assumed).
private func ymfKeyedB(_ backend: YMF262Backend, _ before: Int) -> UInt16? {
    Array(backend.recordedRegisterWrites().dropFirst(before))
        .first { (0xB0...0xB8).contains($0.address) && $0.data & 0x20 != 0 }?.address
}

@Test func allSoundOffControllerCutsOnlyItsChannelImmediately() throws {
    // Single chip. Channel 0 (left) has a sounding voice plus two
    // released tails; channel 1 (right) sounds from a slot allocated
    // after one tail's koff elapsed (possibly reusing that tail's slot).
    // CC120 on channel 0 must cut its sounding voice AND its released
    // tails at once, and must not touch channel 1's slot.
    let backend = YMF262Backend()
    try backend.loadBank(makeSynthWOPL(version: 3, delayOffMs: 100))
    backend.setNumChips(1)
    try backend.configure(sampleRate: 48_000)
    backend.setRegisterRecordingEnabled(true)
    var mark = backend.recordedRegisterWrites().count
    ymfSend(
        backend,
        [
            ymfTimed(.controlChange(controller: 10, value: 0)),
            ymfTimed(.noteOn(note: 60, velocity: 127)),
        ])
    guard let bSounding = ymfKeyedB(backend, mark) else {
        Issue.record("no slot for channel-0 sounding note")
        return
    }
    mark = backend.recordedRegisterWrites().count
    ymfSend(backend, [ymfTimed(.noteOn(note: 62, velocity: 127))])
    guard let bTail1 = ymfKeyedB(backend, mark) else {
        Issue.record("no slot for channel-0 tail note")
        return
    }
    ymfSend(backend, [ymfTimed(.noteOff(note: 62, velocity: 0))])
    _ = ymfRender(backend, seconds: 0.25, rate: 48_000)  // koff elapsed, tail still decaying
    mark = backend.recordedRegisterWrites().count
    ymfSend(
        backend,
        [
            ymfTimed(.controlChange(controller: 10, value: 127), channel: 1),
            ymfTimed(.noteOn(note: 72, velocity: 127), channel: 1),
        ])
    guard let bOther = ymfKeyedB(backend, mark) else {
        Issue.record("no slot for channel-1 note")
        return
    }
    _ = bTail1  // may have been reused by channel 1 (bOther == bTail1)
    mark = backend.recordedRegisterWrites().count
    ymfSend(backend, [ymfTimed(.noteOn(note: 65, velocity: 127))])
    guard let bTail2 = ymfKeyedB(backend, mark) else {
        Issue.record("no slot for channel-0 second tail")
        return
    }
    _ = ymfRender(backend, seconds: 0.05, rate: 48_000)  // tail2 audibly sounds before release
    ymfSend(backend, [ymfTimed(.noteOff(note: 65, velocity: 0))])
    _ = ymfRender(backend, seconds: 0.03, rate: 48_000)  // tail2 inside koff window
    let both = ymfRender(backend, seconds: 0.1, rate: 48_000)
    let leftBefore = ymfRMS(both.l[...])
    let rightBefore = ymfRMS(both.r[...])
    #expect(leftBefore > 0.001 && rightBefore > 0.001)
    let before = backend.recordedRegisterWrites().count
    ymfSend(backend, [ymfTimed(.controlChange(controller: 120, value: 0))])
    let cut = ymfRender(backend, seconds: 0.1, rate: 48_000)
    let seg = Array(backend.recordedRegisterWrites().dropFirst(before))
    // Specified channel silenced immediately: sounding slot and the
    // protected released-tail slot both get cut writes...
    #expect(
        seg.contains {
            $0.address == bSounding
                || ($0.address == bSounding &+ 0x10 && $0.data & 0x30 == 0)
        }, "CC120 must cut sounding voice")
    // The released tail was already key-off'd at note-off, so CC120
    // cuts it by zeroing its C-register output bits, not via B.
    #expect(
        seg.contains { $0.address == bTail2 &+ 0x10 && $0.data & 0x30 == 0 },
        "CC120 must zero released tail output bits")
    #expect(ymfRMS(cut.l[2400...]) < leftBefore / 10, "CC120 must silence its channel at once")
    // ...while the other channel's slot (B and its C register at
    // B+0x10) is untouched and keeps sounding.
    #expect(!seg.contains { $0.address == bOther || $0.address == bOther &+ 0x10 })
    #expect(ymfRMS(cut.r[...]) > rightBefore / 2, "CC120 must not cut other channels")
}

@Test func allNotesOffRespectsSustainPedal() throws {
    // CC123 is equivalent to a note-off on every note of the channel:
    // with the sustain pedal down, both pedal-held voices continue;
    // pedal-up then releases both. Single chip; slots derived from
    // the key-on writes rather than assumed.
    let backend = YMF262Backend()
    try backend.loadBank(makeSynthWOPL())
    backend.setNumChips(1)
    try backend.configure(sampleRate: 48_000)
    backend.setRegisterRecordingEnabled(true)
    var mark = backend.recordedRegisterWrites().count
    ymfSend(backend, [ymfTimed(.noteOn(note: 60, velocity: 127))])
    guard let b60 = ymfKeyedB(backend, mark) else {
        Issue.record("no slot for note 60")
        return
    }
    mark = backend.recordedRegisterWrites().count
    ymfSend(backend, [ymfTimed(.noteOn(note: 64, velocity: 127))])
    guard let b64 = ymfKeyedB(backend, mark) else {
        Issue.record("no slot for note 64")
        return
    }
    _ = ymfRender(backend, seconds: 0.15, rate: 48_000)
    // Pedal down, both notes off (pedal-held), then CC123: neither
    // voice may be cut while the pedal holds them.
    ymfSend(
        backend,
        [
            ymfTimed(.controlChange(controller: 64, value: 127)),
            ymfTimed(.noteOff(note: 60, velocity: 0)),
            ymfTimed(.noteOff(note: 64, velocity: 0)),
        ])
    let before123 = backend.recordedRegisterWrites().count
    ymfSend(backend, [ymfTimed(.controlChange(controller: 123, value: 0))])
    let seg123 = Array(backend.recordedRegisterWrites().dropFirst(before123))
    #expect(
        !seg123.contains { $0.address == b60 || $0.address == b64 },
        "CC123 must not cut pedal-held notes")
    let held = ymfRender(backend, seconds: 0.2, rate: 48_000)
    #expect(ymfRMS(held.l[...]) > 0.001, "pedal-held notes must keep sounding")
    // Pedal up releases both held notes.
    let beforeUp = backend.recordedRegisterWrites().count
    ymfSend(backend, [ymfTimed(.controlChange(controller: 64, value: 0))])
    let segUp = Array(backend.recordedRegisterWrites().dropFirst(beforeUp))
    #expect(
        segUp.contains { $0.address == b60 && $0.data & 0x20 == 0 },
        "pedal-up must release note 60")
    #expect(
        segUp.contains { $0.address == b64 && $0.data & 0x20 == 0 },
        "pedal-up must release note 64")
    var decayed = false
    for _ in 0..<12 {
        let block = ymfRender(backend, seconds: 0.25, rate: 48_000)
        if block.l.allSatisfy({ $0 == 0 }) && block.r.allSatisfy({ $0 == 0 }) {
            decayed = true
            break
        }
    }
    #expect(decayed)
    // Without pedal, CC123 releases normally.
    let plain = try makeAILBackend()  // single keyed slot pin
    plain.setRegisterRecordingEnabled(true)
    let plainMark = plain.recordedRegisterWrites().count
    ymfSend(plain, [ymfTimed(.noteOn(note: 60, velocity: 127))])
    guard let bPlain = ymfKeyedB(plain, plainMark) else {
        Issue.record("no slot for plain CC123 note")
        return
    }
    _ = ymfRender(plain, seconds: 0.1, rate: 48_000)
    let beforePlain = plain.recordedRegisterWrites().count
    ymfSend(plain, [ymfTimed(.controlChange(controller: 123, value: 0))])
    let segPlain = Array(plain.recordedRegisterWrites().dropFirst(beforePlain))
    #expect(segPlain.contains { $0.address == bPlain && $0.data & 0x20 == 0 })
}

@Test func panChangeOnSoundingNoteKeepsConnectionAndOtherChannel() throws {
    // fbConn1 = 0x05: the C register low nibble (feedback/connection)
    // must survive live CC10 pan updates, which may only rewrite the
    // output bits (0x10 left / 0x20 right) of that channel's voices.
    let backend = YMF262Backend()
    try backend.loadBank(makeSynthWOPL(fbConn1: 0x05))
    try backend.configure(sampleRate: 48_000)
    backend.setRegisterRecordingEnabled(true)
    ymfSend(
        backend,
        [
            ymfTimed(.noteOn(note: 60, velocity: 127)),  // ch0 slot 0, center
            ymfTimed(.controlChange(controller: 10, value: 127), channel: 1),
            ymfTimed(.noteOn(note: 72, velocity: 127), channel: 1),  // ch1 slot 1, right
        ])
    _ = ymfRender(backend, seconds: 0.2, rate: 48_000)
    // 0 -> left only; 64 -> center; 127 -> right only. The other
    // channel keeps the right side alive throughout.
    let steps: [(UInt8, UInt8)] = [(0, 0x10), (64, 0x30), (127, 0x20)]
    for (pan, bits) in steps {
        let before = backend.recordedRegisterWrites().count
        ymfSend(backend, [ymfTimed(.controlChange(controller: 10, value: pan))])
        let seg = Array(backend.recordedRegisterWrites().dropFirst(before))
        let c0 = seg.filter { $0.address == 0xC0 }
        #expect(
            !c0.isEmpty && c0.allSatisfy { $0.data == (0x05 | bits) },
            "pan \(pan) C0 writes \(c0.map(\.data))")
        #expect(!seg.contains { $0.address == 0xC1 }, "pan \(pan) touched other channel")
        let audio = ymfRender(backend, seconds: 0.1, rate: 48_000)
        // Steady-state window: skip the first 20 ms of resampler
        // transient after the pan switch.
        let steadyL = audio.l[960...]
        let steadyR = audio.r[960...]
        #expect(ymfRMS(steadyR) > 0.001, "other channel must keep sounding at pan \(pan)")
        if pan == 127 {
            #expect(
                ymfRMS(steadyL) < ymfRMS(steadyR) / 10,
                "sounding voice must follow CC10 to the right")
        } else {
            #expect(ymfRMS(steadyL) > 0.001, "sounding voice must follow CC10 at pan \(pan)")
        }
    }
}

// MARK: - Deferred key-on (one native sample) edge regressions

/// B-register addresses (any chip bank) carrying a key-on write.
private func ymfKeyOnAddresses(
    _ writes: [(address: UInt16, data: UInt8)]
) -> [UInt16] {
    writes
        .filter { (0xB0...0xB8).contains($0.address & 0xFF) && $0.data & 0x20 != 0 }
        .map(\.address)
}

private func ymfWritesSince(
    _ backend: YMF262Backend, _ mark: Int
) -> [(address: UInt16, data: UInt8)] {
    Array(backend.recordedRegisterWrites().dropFirst(mark))
}

/// Master/partner B-register addresses for a 0x104 four-op bit.
private func ymfPairBAddresses(bit: Int) -> (master: UInt16, partner: UInt16) {
    let masterChannel = bit < 3 ? bit : bit + 6
    return (
        UInt16(0xB0 + OPL3RegisterPlan.channelOffset(masterChannel)),
        UInt16(0xB0 + OPL3RegisterPlan.channelOffset(masterChannel + 3))
    )
}

/// Mixed bank: program 0 is 2-op, program 1 is real 4-op, rest 2-op.
private func makeMixedTwoFourWOPL() -> Data {
    var out = Data("WOPL3-BANK".utf8)
    out.append(0)
    out.append(contentsOf: [UInt8(2), 0])
    out.append(contentsOf: [0, 1])
    out.append(contentsOf: [0, 0])
    out.append(0)
    out.append(1)
    out.append(contentsOf: [UInt8](repeating: 0, count: 32))
    out.append(contentsOf: [0, 0])
    for program in 0..<128 {
        var inst = [UInt8](repeating: 0, count: 62)
        inst[39] = program == 1 ? 0x01 : 0x00  // flags: four-operator
        for i in 0..<4 {
            let base = 42 + i * 5
            inst[base] = 0x01  // multiple 1
            inst[base + 1] = i % 2 == 1 ? 0x3F : 0x00  // TL: silent mod, carrier 0
            inst[base + 2] = 0xF0  // attack 15, decay 0
            inst[base + 3] = 0x77  // sustain 7, release 7
        }
        out.append(contentsOf: inst)
    }
    return out
}

@Test func retriggerAfterSettlingReattacksWithOneSampleDelay() throws {
    // Same-note duplicate after a strong decay: KON is already set,
    // so the retrigger must key off and defer the new key-on by one
    // native sample instead of writing KON=1 immediately. The
    // fixture decays to sustain level 0, so the reattack measuring
    // a large level regain proves a real envelope restart (a voice
    // that merely kept sustaining would stay near the decayed RMS).
    // A render separates the two sends: without one the first
    // key-on has not reached the chip yet, so there is no "already
    // keyed" slot to retrigger.
    var decaying = YMFEdgeInstrument()
    decaying.atdec = [0xFF, 0xFF, 0xFF, 0xFF]  // AR 15, DR 15
    decaying.susrel = [0x07, 0x07, 0x07, 0x07]  // SL 0, RR 7
    let backend = YMF262Backend()
    try backend.loadBank(makeEdgeWOPL([0: decaying]))
    try backend.configure(sampleRate: 48_000)
    backend.setRegisterRecordingEnabled(true)
    ymfSend(backend, [ymfTimed(.noteOn(note: 60, velocity: 127))])
    let attack = ymfRender(backend, seconds: 0.05, rate: 48_000)
    let attackRMS = ymfRMS(attack.l[...])
    _ = ymfRender(backend, seconds: 0.35, rate: 48_000)  // strong decay to SL 0
    let decayed = ymfRender(backend, seconds: 0.1, rate: 48_000)
    let decayedRMS = ymfRMS(decayed.l[...])
    #expect(attackRMS > 0.001)
    #expect(
        decayedRMS < attackRMS * 0.15,
        "fixture must actually decay (attack \(attackRMS), decayed \(decayedRMS))")
    let mark = backend.recordedRegisterWrites().count
    ymfSend(backend, [ymfTimed(.noteOn(note: 60, velocity: 127))])
    #expect(backend.lastAllocationOutcomeForTesting().contains(.retrigger))
    #expect(
        !ymfWritesSince(backend, mark).contains {
            $0.address == 0xB0 && $0.data & 0x20 != 0
        },
        "duplicate key-on must wait one native sample")
    let reattack = ymfRender(backend, seconds: 0.05, rate: 48_000, blockSize: 16)
    #expect(ymfKeyOnAddresses(ymfWritesSince(backend, mark)).contains(0xB0))
    let reattackRMS = ymfRMS(reattack.l[...])
    #expect(
        reattackRMS > decayedRMS * 4 && reattackRMS > 0.001,
        "retrigger must regain energy (decayed \(decayedRMS), reattack \(reattackRMS))")
}

@Test func pendingKeyOnSurvivesTinyBlocksAt48kAnd96k() throws {
    // Two duplicates in consecutive 32-frame blocks: the first pending
    // key-on flushes inside its block, the second must not be lost.
    for rate in [48_000, 96_000] {
        let backend = YMF262Backend()
        try backend.loadBank(makeSynthWOPL())
        try backend.configure(sampleRate: Double(rate))
        backend.setRegisterRecordingEnabled(true)
        ymfSend(backend, [ymfTimed(.noteOn(note: 60, velocity: 127))])
        _ = ymfRender(backend, seconds: 0.1, rate: rate, blockSize: 32)
        let mark = backend.recordedRegisterWrites().count
        ymfSend(backend, [ymfTimed(.noteOn(note: 60, velocity: 127))])
        _ = ymfRender(
            backend, seconds: Double(32) / Double(rate), rate: rate, blockSize: 32)
        ymfSend(backend, [ymfTimed(.noteOn(note: 60, velocity: 127))])
        _ = ymfRender(
            backend, seconds: Double(32) / Double(rate), rate: rate, blockSize: 32)
        let keyOns = ymfKeyOnAddresses(ymfWritesSince(backend, mark))
            .filter { $0 == 0xB0 }
        #expect(keyOns.count == 2, "rate \(rate): B0 key-ons \(keyOns.count)")
        let audio = ymfRender(backend, seconds: 0.1, rate: rate, blockSize: 32)
        #expect(ymfRMS(audio.l[...]) > 0.001, "rate \(rate) must keep sounding")
    }
}

@Test func bendPolyModAndResetControllersDoNotFlushPendingKeyOn() throws {
    // Events arriving while a retrigger is pending may rewrite pitch /
    // depth bits but must not fire the deferred key-on early; it lands
    // on the next rendered native sample.
    let perturbations: [BackendEvent] = [
        .pitchBend(value: 16_383),
        .polyPressure(note: 60, pressure: 127),
        .controlChange(controller: 1, value: 127),
        .controlChange(controller: 121, value: 0),
    ]
    for perturbation in perturbations {
        let backend = YMF262Backend()
        try backend.loadBank(makeSynthWOPL())
        try backend.configure(sampleRate: 48_000)
        backend.setRegisterRecordingEnabled(true)
        ymfSend(backend, [ymfTimed(.noteOn(note: 60, velocity: 127))])
        _ = ymfRender(backend, seconds: 0.15, rate: 48_000)
        let mark = backend.recordedRegisterWrites().count
        ymfSend(backend, [ymfTimed(.noteOn(note: 60, velocity: 127))])
        let pendingMark = backend.recordedRegisterWrites().count
        ymfSend(backend, [ymfTimed(perturbation)])
        #expect(
            !ymfKeyOnAddresses(ymfWritesSince(backend, pendingMark)).contains(0xB0),
            "\(perturbation) flushed the pending key-on early")
        _ = ymfRender(backend, seconds: 0.05, rate: 48_000)
        #expect(
            ymfKeyOnAddresses(ymfWritesSince(backend, mark)).contains(0xB0),
            "\(perturbation): pending key-on never landed")
        let audio = ymfRender(backend, seconds: 0.1, rate: 48_000)
        #expect(ymfRMS(audio.l[...]) > 0.001, "\(perturbation): voice silenced")
    }
}

@Test func noteOffResetAndAllSoundOffCancelPendingKeyOn() throws {
    // A pending retrigger cancelled before the next render must never
    // key on afterwards.
    for cancel in ["noteOff", "reset", "allSoundOff"] {
        let backend = YMF262Backend()
        try backend.loadBank(makeSynthWOPL())
        try backend.configure(sampleRate: 48_000)
        backend.setRegisterRecordingEnabled(true)
        ymfSend(backend, [ymfTimed(.noteOn(note: 60, velocity: 127))])
        _ = ymfRender(backend, seconds: 0.15, rate: 48_000)
        let mark = backend.recordedRegisterWrites().count
        ymfSend(backend, [ymfTimed(.noteOn(note: 60, velocity: 127))])
        switch cancel {
        case "noteOff":
            ymfSend(backend, [ymfTimed(.noteOff(note: 60, velocity: 0))])
        case "reset":
            backend.reset(port: 0, standard: .gm1)
        default:
            backend.allSoundOff(port: 0)
        }
        _ = ymfRender(backend, seconds: 0.1, rate: 48_000)
        #expect(
            !ymfKeyOnAddresses(ymfWritesSince(backend, mark)).contains(0xB0),
            "\(cancel) did not cancel the pending key-on")
        if cancel == "noteOff" {
            // The released voice decays to digital zero; a resurrected
            // pending key-on would hold its sustain level forever.
            var decayed = false
            for _ in 0..<20 {
                let block = ymfRender(backend, seconds: 0.25, rate: 48_000)
                if block.l.allSatisfy({ $0 == 0 }) && block.r.allSatisfy({ $0 == 0 }) {
                    decayed = true
                    break
                }
            }
            #expect(decayed, "cancelled retrigger must stay released")
        }
        if cancel == "reset" {
            ymfSend(backend, [ymfTimed(.noteOn(note: 60, velocity: 127))])
            let audio = ymfRender(backend, seconds: 0.1, rate: 48_000)
            #expect(ymfRMS(audio.l[...]) > 0.001, "backend must sound after reset")
        }
    }
}

@Test func sameBatchOffOnOnFullChipReusesFreedSlotAndSounds() throws {
    // 18/18 slots sounding: note-off + same-note-on in one batch frees
    // and retakes the slot without a steal, and the voice re-sounds.
    let backend = YMF262Backend()
    try backend.loadBank(makeSynthWOPL())
    backend.setNumChips(1)
    try backend.configure(sampleRate: 48_000)
    backend.setRegisterRecordingEnabled(true)
    ymfSend(backend, [ymfTimed(.noteOn(note: 60, velocity: 127))])
    for key in 61...77 {
        ymfSend(
            backend,
            [ymfTimed(.noteOn(note: UInt8(key), velocity: 127), channel: 1)])
    }
    _ = ymfRender(backend, seconds: 0.1, rate: 48_000)
    let mark = backend.recordedRegisterWrites().count
    ymfSend(
        backend,
        [
            ymfTimed(.noteOff(note: 60, velocity: 0)),
            ymfTimed(.noteOn(note: 60, velocity: 127)),
        ])
    #expect(!backend.lastAllocationOutcomeForTesting().contains(.stolen))
    let audio = ymfRender(backend, seconds: 0.1, rate: 48_000)
    #expect(
        ymfKeyOnAddresses(ymfWritesSince(backend, mark)).contains(0xB0),
        "freed slot 0 must be retaken")
    #expect(ymfRMS(audio.l[...]) > 0.001)
}

@Test func stolenVoiceReattacksAfterOneSampleDelay() throws {
    // Stealing a sounding slot: the new key-on defers by one native
    // sample (key-off first), then lands on the stolen slot.
    let backend = YMF262Backend()
    try backend.loadBank(makeSynthWOPL())
    backend.setNumChips(1)
    try backend.configure(sampleRate: 48_000)
    backend.setRegisterRecordingEnabled(true)
    for key in 48..<66 {
        ymfSend(backend, [ymfTimed(.noteOn(note: UInt8(key), velocity: 127))])
    }
    _ = ymfRender(backend, seconds: 0.1, rate: 48_000)
    let mark = backend.recordedRegisterWrites().count
    ymfSend(backend, [ymfTimed(.noteOn(note: 72, velocity: 127))])
    #expect(backend.lastAllocationOutcomeForTesting().contains(.stolen))
    #expect(
        ymfKeyOnAddresses(ymfWritesSince(backend, mark)).isEmpty,
        "stolen slot key-on must wait one native sample")
    _ = ymfRender(backend, seconds: 0.05, rate: 48_000, blockSize: 32)
    #expect(
        ymfKeyOnAddresses(ymfWritesSince(backend, mark)).contains(0xB0),
        "oldest slot must be re-keyed after the delay")
    let audio = ymfRender(backend, seconds: 0.1, rate: 48_000)
    #expect(ymfRMS(audio.l[...]) > 0.001)
}

@Test func fourOperatorRetriggerAndStealDeferBothPairChannels() throws {
    let backend = YMF262Backend()
    try backend.loadBank(makeSynthWOPL(fourOperator: true))
    backend.setNumChips(1)
    try backend.configure(sampleRate: 48_000)
    backend.setRegisterRecordingEnabled(true)
    let startMark = backend.recordedRegisterWrites().count
    ymfSend(backend, [ymfTimed(.noteOn(note: 60, velocity: 127))])
    _ = ymfRender(backend, seconds: 0.15, rate: 48_000)
    guard
        let fourop = backend.recordedRegisterWrites().last(where: { $0.address == 0x104 })?.data,
        let bit = (0..<6).first(where: { fourop & UInt8(1 << $0) != 0 })
    else {
        Issue.record("no 0x104 bit for the 4-op pair")
        return
    }
    let pair = ymfPairBAddresses(bit: bit)
    // Duplicate-note retrigger: neither pair channel may key on before
    // the next render; both must land after it.
    let mark = backend.recordedRegisterWrites().count
    ymfSend(backend, [ymfTimed(.noteOn(note: 60, velocity: 127))])
    let immediate = ymfKeyOnAddresses(ymfWritesSince(backend, mark))
    #expect(!immediate.contains(pair.master) && !immediate.contains(pair.partner))
    _ = ymfRender(backend, seconds: 0.05, rate: 48_000, blockSize: 32)
    let landed = ymfKeyOnAddresses(ymfWritesSince(backend, mark))
    #expect(landed.contains(pair.master) && landed.contains(pair.partner))
    let dupAudio = ymfRender(backend, seconds: 0.1, rate: 48_000)
    #expect(ymfRMS(dupAudio.l[...]) > 0.001)
    // One chip has exactly 6 four-operator pairs (12 physical slots):
    // fill the remaining 5 pairs below. A 7th 4-op note alone would
    // only degrade into one of the 6 still-free single slots, so it
    // never steals — fill those singles too (each filler degrades to
    // 2-op without stealing) until all 18 physical slots sound.
    for key: UInt8 in [62, 64, 66, 68, 70] {
        ymfSend(backend, [ymfTimed(.noteOn(note: key, velocity: 127))])
    }
    for key: UInt8 in [72, 74, 76, 78, 80, 82] {
        ymfSend(backend, [ymfTimed(.noteOn(note: key, velocity: 127))])
        let fillerOutcome = backend.lastAllocationOutcomeForTesting()
        #expect(
            !fillerOutcome.contains(.stolen),
            "filler \(key) must take a free single slot, not steal")
        #expect(
            fillerOutcome.contains(.degradedToTwoOperator),
            "filler \(key) serves as 2-op in a free single slot")
    }
    _ = ymfRender(backend, seconds: 0.1, rate: 48_000)
    #expect(
        Set(ymfKeyOnAddresses(ymfWritesSince(backend, startMark))).count == 18,
        "all 18 physical slots must be sounding before the steal")
    let stealMark = backend.recordedRegisterWrites().count
    ymfSend(backend, [ymfTimed(.noteOn(note: 84, velocity: 127))])
    #expect(backend.lastAllocationOutcomeForTesting().contains(.stolen))
    #expect(backend.lastAllocationOutcomeForTesting().contains(.degradedToTwoOperator))
    #expect(ymfKeyOnAddresses(ymfWritesSince(backend, stealMark)).isEmpty)
    _ = ymfRender(backend, seconds: 0.05, rate: 48_000, blockSize: 32)
    let stolenPair = Set(ymfKeyOnAddresses(ymfWritesSince(backend, stealMark)))
    #expect(!stolenPair.isEmpty, "stolen voice must re-key after the delay: \(stolenPair)")
    let stealAudio = ymfRender(backend, seconds: 0.1, rate: 48_000)
    #expect(ymfRMS(stealAudio.l[...]) > 0.001)
}

@Test func bassDrumRetriggerWithHeldTriggerBitReattacks() throws {
    // BD bit already set in the chip: a repeated hit must clear the
    // trigger and re-set it one native sample later, not write the
    // bit high immediately (no edge, no sound).
    let backend = try makeRhythmBackend()
    backend.setRegisterRecordingEnabled(true)
    ymfSend(backend, [ymfTimed(.noteOn(note: 36, velocity: 127), channel: 9)])
    let hit1 = ymfRender(backend, seconds: 0.25, rate: 48_000)  // let the hit decay
    // The decaying BD fixture reaches its ~0.0003 tail within ~30 ms,
    // so the reattack must be measured in the first 10 ms of the
    // landing render (EdgeAudit F-pattern), not in the following
    // window — that window only ever sees the decayed tail.
    let decayedRMS = ymfRMS(hit1.l.suffix(960))
    #expect(decayedRMS < 0.001, "fixture must decay before retrigger (tail \(decayedRMS))")
    let mark = backend.recordedRegisterWrites().count
    ymfSend(backend, [ymfTimed(.noteOn(note: 36, velocity: 127), channel: 9)])
    let immediate = ymfWritesSince(backend, mark).filter { $0.address == 0xBD }
    #expect(!immediate.contains { $0.data & 0x10 != 0 }, "BD trigger fired early")
    let attack = ymfRender(backend, seconds: 0.05, rate: 48_000, blockSize: 64)
    let landed = ymfWritesSince(backend, mark).filter { $0.address == 0xBD }
    #expect(landed.contains { $0.data & 0x10 != 0 }, "BD trigger never re-set")
    let attackRMS = ymfRMS(attack.l[..<480])
    #expect(
        attackRMS > 0.001 && attackRMS > decayedRMS * 4,
        "retriggered BD must reattack (tail \(decayedRMS), first-10ms \(attackRMS))")
    // Same, with CC1 in the same batch (its BD deep-bit rewrite must
    // not fire the trigger early either).
    let tail = ymfRender(backend, seconds: 0.1, rate: 48_000)
    let ccDecayedRMS = ymfRMS(tail.l.suffix(960))
    let ccMark = backend.recordedRegisterWrites().count
    ymfSend(
        backend,
        [
            ymfTimed(.noteOn(note: 36, velocity: 127), channel: 9),
            ymfTimed(.controlChange(controller: 1, value: 127), channel: 9),
        ])
    let ccImmediate = ymfWritesSince(backend, ccMark).filter { $0.address == 0xBD }
    #expect(!ccImmediate.contains { $0.data & 0x10 != 0 }, "CC1 fired BD early")
    let ccAttack = ymfRender(backend, seconds: 0.05, rate: 48_000, blockSize: 64)
    let ccLanded = ymfWritesSince(backend, ccMark).filter { $0.address == 0xBD }
    #expect(ccLanded.contains { $0.data & 0x10 != 0 })
    let ccAttackRMS = ymfRMS(ccAttack.l[..<480])
    #expect(
        ccAttackRMS > 0.001 && ccAttackRMS > ccDecayedRMS * 4,
        "CC1-batch BD retrigger must reattack (tail \(ccDecayedRMS), first-10ms \(ccAttackRMS))")
}

@Test func bendOnlyAndGlideDoNotRetriggerSoundingVoice() throws {
    // Pitch-only paths must never key off (no envelope restart): bend
    // keeps the steady level, glide steps keep KON set throughout.
    let backend = YMF262Backend()
    try backend.loadBank(makeSynthWOPL())
    try backend.configure(sampleRate: 48_000)
    backend.setRegisterRecordingEnabled(true)
    ymfSend(backend, [ymfTimed(.noteOn(note: 69, velocity: 127))])
    _ = ymfRender(backend, seconds: 0.2, rate: 48_000)
    let preBend = ymfRender(backend, seconds: 0.05, rate: 48_000)
    let preRMS = ymfRMS(preBend.l[...])
    let bendMark = backend.recordedRegisterWrites().count
    ymfSend(backend, [ymfTimed(.pitchBend(value: 16_383))])
    let bent = ymfRender(backend, seconds: 0.05, rate: 48_000)
    let bendWrites = ymfWritesSince(backend, bendMark)
    #expect(
        !bendWrites.contains {
            (0xB0...0xB8).contains($0.address & 0xFF) && $0.data & 0x20 == 0
        },
        "bend must not key off the sounding voice")
    let bentRMS = ymfRMS(bent.l[...])
    #expect(
        bentRMS > preRMS * 0.5 && bentRMS < preRMS * 1.8,
        "bend level \(bentRMS) vs pre \(preRMS) (reattack or dropout?)")
    // Glide: legato note with portamento on; no key-off writes while
    // the pitch steps toward the target.
    let glide = YMF262Backend()
    try glide.loadBank(makeSynthWOPL())
    try glide.configure(sampleRate: 48_000)
    glide.setRegisterRecordingEnabled(true)
    ymfSend(
        glide,
        [
            ymfTimed(.controlChange(controller: 65, value: 127)),
            ymfTimed(.controlChange(controller: 5, value: 127)),
            ymfTimed(.noteOn(note: 60, velocity: 127)),
        ])
    _ = ymfRender(glide, seconds: 0.2, rate: 48_000)
    let glideMark = glide.recordedRegisterWrites().count
    ymfSend(glide, [ymfTimed(.noteOn(note: 72, velocity: 127))])
    let gliding = ymfRender(glide, seconds: 0.1, rate: 48_000)
    let glideWrites = ymfWritesSince(glide, glideMark)
    #expect(
        !glideWrites.contains {
            (0xB0...0xB8).contains($0.address & 0xFF) && $0.data & 0x20 == 0
        },
        "glide must not key off")
    #expect(ymfRMS(gliding.l[...]) > 0.001)
}

@Test func conversionFourToTwoClearsFourOperatorBit() throws {
    // Same-note conversion 4-op -> 2-op: the pair's 0x104 bit must be
    // cleared, the partner must not be keyed, and the master re-sounds
    // as a plain 2-op voice.
    let backend = YMF262Backend()
    try backend.loadBank(makeMixedTwoFourWOPL())
    try backend.configure(sampleRate: 48_000)
    backend.setRegisterRecordingEnabled(true)
    ymfSend(
        backend,
        [
            ymfTimed(.programChange(1)),
            ymfTimed(.noteOn(note: 60, velocity: 127)),
        ])
    _ = ymfRender(backend, seconds: 0.15, rate: 48_000)
    guard
        let fourop = backend.recordedRegisterWrites().last(where: { $0.address == 0x104 })?.data,
        let bit = (0..<6).first(where: { fourop & UInt8(1 << $0) != 0 })
    else {
        Issue.record("no 0x104 bit for the 4-op voice")
        return
    }
    let pair = ymfPairBAddresses(bit: bit)
    let mask = UInt8(1 << bit)
    let mark = backend.recordedRegisterWrites().count
    ymfSend(
        backend,
        [
            ymfTimed(.programChange(0)),
            ymfTimed(.noteOn(note: 60, velocity: 127)),
        ])
    _ = ymfRender(backend, seconds: 0.1, rate: 48_000)
    let writes = ymfWritesSince(backend, mark)
    let lastFourop = writes.last(where: { $0.address == 0x104 })?.data
    #expect(
        lastFourop != nil && lastFourop! & mask == 0,
        "0x104 bit must clear on 4-op -> 2-op conversion (got \(String(describing: lastFourop)))")
    let keyOns = ymfKeyOnAddresses(writes)
    #expect(keyOns.contains(pair.master), "converted voice must re-key the master")
    #expect(!keyOns.contains(pair.partner), "2-op conversion must not key the partner")
    let audio = ymfRender(backend, seconds: 0.1, rate: 48_000)
    #expect(ymfRMS(audio.l[...]) > 0.001)
}

@Test func conversionTwoToFourKeysPartnerWithoutResidue() throws {
    // Same-note conversion 2-op -> 4-op: 0x104 bit set, partner keyed
    // with the master, and the following note-off releases both
    // channels (no partner residue left sounding).
    let backend = YMF262Backend()
    try backend.loadBank(makeMixedTwoFourWOPL())
    try backend.configure(sampleRate: 48_000)
    backend.setRegisterRecordingEnabled(true)
    ymfSend(backend, [ymfTimed(.noteOn(note: 60, velocity: 127))])  // program 0: 2-op
    _ = ymfRender(backend, seconds: 0.15, rate: 48_000)
    let mark = backend.recordedRegisterWrites().count
    ymfSend(
        backend,
        [
            ymfTimed(.programChange(1)),
            ymfTimed(.noteOn(note: 60, velocity: 127)),
        ])
    _ = ymfRender(backend, seconds: 0.1, rate: 48_000)
    let writes = ymfWritesSince(backend, mark)
    guard
        let fourop = writes.last(where: { $0.address == 0x104 })?.data,
        let bit = (0..<6).first(where: { fourop & UInt8(1 << $0) != 0 })
    else {
        Issue.record("conversion to 4-op wrote no 0x104 bit")
        return
    }
    let pair = ymfPairBAddresses(bit: bit)
    let keyOns = ymfKeyOnAddresses(writes)
    #expect(keyOns.contains(pair.master) && keyOns.contains(pair.partner))
    let audio = ymfRender(backend, seconds: 0.1, rate: 48_000)
    #expect(ymfRMS(audio.l[...]) > 0.001)
    let offMark = backend.recordedRegisterWrites().count
    ymfSend(backend, [ymfTimed(.noteOff(note: 60, velocity: 0))])
    let offWrites = ymfWritesSince(backend, offMark)
    #expect(
        offWrites.contains { $0.address == pair.master && $0.data & 0x20 == 0 },
        "note-off must release the master")
    #expect(
        offWrites.contains { $0.address == pair.partner && $0.data & 0x20 == 0 },
        "note-off must release the partner (no residue)")
}

@Test func cc7SilencedVoiceIsStolenFirst() throws {
    // A voice silenced by CC7 has ~zero live level: when the single
    // chip fills, the steal must take that slot (slot 17, B at 0x1B8),
    // not the oldest sounding voice (slot 0, B0).
    let backend = YMF262Backend()
    try backend.loadBank(makeSynthWOPL())
    backend.setNumChips(1)
    try backend.configure(sampleRate: 48_000)
    backend.setRegisterRecordingEnabled(true)
    for key in 40...56 {
        ymfSend(backend, [ymfTimed(.noteOn(note: UInt8(key), velocity: 127))])
    }
    ymfSend(
        backend,
        [ymfTimed(.noteOn(note: 57, velocity: 127), channel: 1)])  // youngest, slot 17
    _ = ymfRender(backend, seconds: 0.1, rate: 48_000)
    ymfSend(
        backend,
        [ymfTimed(.controlChange(controller: 7, value: 0), channel: 1)])
    _ = ymfRender(backend, seconds: 0.05, rate: 48_000)
    let mark = backend.recordedRegisterWrites().count
    ymfSend(backend, [ymfTimed(.noteOn(note: 72, velocity: 127))])
    #expect(backend.lastAllocationOutcomeForTesting().contains(.stolen))
    _ = ymfRender(backend, seconds: 0.1, rate: 48_000)
    let keyOns = ymfKeyOnAddresses(ymfWritesSince(backend, mark))
    #expect(keyOns.contains(0x1B8), "silenced slot 17 must be stolen first: \(keyOns)")
    #expect(!keyOns.contains(0xB0), "oldest sounding slot must survive: \(keyOns)")
    let audio = ymfRender(backend, seconds: 0.1, rate: 48_000)
    #expect(ymfRMS(audio.l[...]) > 0.001)
}

// MARK: - Tone edge cases (blank / pseudo-4op / fixed wrap / high fold)

/// Per-program instrument recipe for the edge-case bank below.
/// Ops are carrier-first per pair (WOPL order): [carrier1, mod1,
/// carrier2, mod2].
private struct YMFEdgeInstrument {
    var flags: UInt8 = 0
    var fixedNote: UInt8 = 0
    var noteOffset1: Int16 = 0
    var noteOffset2: Int16 = 0
    var detune: Int8 = 0
    var avekf: [UInt8] = [0x01, 0x01, 0x01, 0x01]
    var kslTl: [UInt8] = [0x00, 0x3F, 0x00, 0x3F]
    var atdec: [UInt8] = [0xF0, 0xF0, 0xF0, 0xF0]
    var susrel: [UInt8] = [0x77, 0x77, 0x77, 0x77]
}

/// One melodic bank; programs in `overrides` use their recipe, the
/// rest are silent (all TL 63).
private func makeEdgeWOPL(_ overrides: [Int: YMFEdgeInstrument]) -> Data {
    var out = Data("WOPL3-BANK".utf8)
    out.append(0)
    out.append(contentsOf: [UInt8(2), 0])
    out.append(contentsOf: [0, 1])
    out.append(contentsOf: [0, 0])
    out.append(0)
    out.append(1)
    out.append(contentsOf: [UInt8](repeating: 0, count: 32))
    out.append(contentsOf: [0, 0])
    for program in 0..<128 {
        var inst = [UInt8](repeating: 0, count: 62)
        if let recipe = overrides[program] {
            let off1 = UInt16(bitPattern: recipe.noteOffset1)
            let off2 = UInt16(bitPattern: recipe.noteOffset2)
            inst[32] = UInt8(off1 >> 8)
            inst[33] = UInt8(off1 & 0xFF)
            inst[34] = UInt8(off2 >> 8)
            inst[35] = UInt8(off2 & 0xFF)
            inst[37] = UInt8(bitPattern: recipe.detune)
            inst[38] = recipe.fixedNote
            inst[39] = recipe.flags
            for i in 0..<4 {
                let base = 42 + i * 5
                inst[base] = recipe.avekf[i]
                inst[base + 1] = recipe.kslTl[i]
                inst[base + 2] = recipe.atdec[i]
                inst[base + 3] = recipe.susrel[i]
            }
        } else {
            for i in 0..<4 { inst[42 + i * 5 + 1] = 0x3F }
        }
        out.append(contentsOf: inst)
    }
    return out
}

private func ymfMeasuredHz(_ audio: (l: [Float], r: [Float])) -> Double {
    var crossings = 0
    for i in 1..<audio.l.count where audio.l[i - 1] < 0 && audio.l[i] >= 0 {
        crossings += 1
    }
    return Double(crossings) / (Double(audio.l.count) / 48_000)
}

/// Single-frequency amplitude estimate (Goertzel) at 48 kHz.
private func ymfToneAmplitude(_ s: ArraySlice<Float>, hz: Double) -> Double {
    var re = 0.0
    var im = 0.0
    for (i, v) in s.enumerated() {
        let angle = 2 * Double.pi * hz * Double(i) / 48_000
        re += Double(v) * cos(angle)
        im -= Double(v) * sin(angle)
    }
    return 2 * (re * re + im * im).squareRoot() / Double(s.count)
}

@Test func blankInstrumentDoesNotSound() throws {
    // flags & 0x04 (blank): loud operators must never reach the
    // chip as a keyed voice (upstream semantics: silent dummy).
    var blank = YMFEdgeInstrument()
    blank.flags = 0x04
    let backend = YMF262Backend()
    try backend.loadBank(makeEdgeWOPL([0: blank, 1: YMFEdgeInstrument()]))
    try backend.configure(sampleRate: 48_000)
    backend.setRegisterRecordingEnabled(true)
    let mark = backend.recordedRegisterWrites().count
    ymfSend(
        backend,
        [
            ymfTimed(.programChange(0)),
            ymfTimed(.noteOn(note: 69, velocity: 127)),
        ])
    let silent = ymfRender(backend, seconds: 0.25, rate: 48_000)
    #expect(ymfRMS(silent.l[...]) == 0 && ymfRMS(silent.r[...]) == 0)
    #expect(
        ymfKeyOnAddresses(ymfWritesSince(backend, mark)).isEmpty,
        "blank instrument must not key any channel")
    // The same backend still sounds a normal program afterwards.
    ymfSend(
        backend,
        [
            ymfTimed(.programChange(1)),
            ymfTimed(.noteOn(note: 69, velocity: 127)),
        ])
    let normal = ymfRender(backend, seconds: 0.2, rate: 48_000)
    #expect(ymfRMS(normal.l[...]) > 0.001, "normal program must still sound")
}

@Test func pseudoFourOperatorIsTwoIndependentVoices() throws {
    // flags 0x03 = pseudo (upstream): two independent 2-op voices,
    // NOT a chained real 4-op. Voice 2 sounds at
    // note + noteOffset2 + detune-fine-tune: +12 semitones plus
    // detune 32 -> (((32+128)>>1)-64)/32 = +0.5 semitone.
    var pseudo = YMFEdgeInstrument()
    pseudo.flags = 0x03
    pseudo.noteOffset2 = 12
    pseudo.detune = 32
    pseudo.avekf = [0x01, 0x01, 0x01, 0x02]  // voice-2 modulator mult 2
    pseudo.susrel = [0x7F, 0x7F, 0x70, 0x70]  // distinct release rates
    let backend = YMF262Backend()
    try backend.loadBank(makeEdgeWOPL([0: pseudo]))
    try backend.configure(sampleRate: 48_000)
    backend.setRegisterRecordingEnabled(true)
    let mark = backend.recordedRegisterWrites().count
    ymfSend(backend, [ymfTimed(.noteOn(note: 60, velocity: 127))])
    _ = ymfRender(backend, seconds: 0.05, rate: 48_000)  // flush deferred key-ons
    let writes = ymfWritesSince(backend, mark)
    let keyOns = Set(ymfKeyOnAddresses(writes))
    #expect(keyOns.count == 2, "pseudo must key two channels: \(keyOns)")
    #expect(
        writes.filter { $0.address == 0x104 }.allSatisfy { $0.data == 0 },
        "pseudo must not set the real 4-op chain bit")
    // Decode each keyed channel's last A/B pitch.
    func midiNote(ofB address: UInt16) -> Double? {
        let offset = Int(address & 0xFF) - 0xB0
        guard
            let b = writes.last(where: { $0.address == address })?.data,
            let a = writes.last(where: { Int($0.address & 0xFF) == 0xA0 + offset })?.data
        else { return nil }
        let block = Int((b >> 2) & 0x07)
        let fnum = Int(b & 0x03) << 8 | Int(a)
        let freq =
            Double(fnum) * Double(1 << block) * 14_318_180 / (288 * 1_048_576)
        return 69 + 12 * log2(freq / 440)
    }
    let decoded = keyOns.compactMap { midiNote(ofB: $0) }
    #expect(decoded.contains { abs($0 - 60) < 0.05 }, "voice 1 pitch: \(decoded)")
    #expect(decoded.contains { abs($0 - 72.5) < 0.05 }, "voice 2 pitch: \(decoded)")
    // Independent modulation + release programming per voice.
    func channelOf(_ approxMidi: Double) -> Int? {
        keyOns.first { midiNote(ofB: $0).map { abs($0 - approxMidi) < 0.05 } ?? false }
            .flatMap { address in
                (0..<18).first {
                    OPL3RegisterPlan.channelOffset($0) == Int(address & 0xFF) - 0xB0
                }
            }
    }
    if let first = channelOf(60), let second = channelOf(72.5) {
        let firstOps = OPL3RegisterPlan.operatorOpnums(channel: first, fourOperator: false)
        let secondOps = OPL3RegisterPlan.operatorOpnums(channel: second, fourOperator: false)
        func lastData(_ address: Int) -> UInt8? {
            writes.last { $0.address == UInt16(address) }?.data
        }
        #expect(
            lastData(OPL3RegisterPlan.register(opnum: firstOps[0], kind: .character)) == 0x01)
        #expect(
            lastData(OPL3RegisterPlan.register(opnum: secondOps[0], kind: .character)) == 0x02,
            "voice-2 modulator must use its own multiplier")
        #expect(
            lastData(OPL3RegisterPlan.register(opnum: firstOps[0], kind: .sustainRelease))
                == 0x7F)
        #expect(
            lastData(OPL3RegisterPlan.register(opnum: secondOps[0], kind: .sustainRelease))
                == 0x70,
            "voice-2 must use its own release rate")
    } else {
        Issue.record("could not identify pseudo voice channels: \(keyOns)")
    }
    // Both pitches are actually audible.
    let sounding = ymfRender(backend, seconds: 0.3, rate: 48_000)
    let amp60 = ymfToneAmplitude(sounding.l[...], hz: 261.63)
    let amp725 = ymfToneAmplitude(sounding.l[...], hz: 538.58)
    let ampGuard = ymfToneAmplitude(sounding.l[...], hz: 220)
    #expect(
        amp60 > 0.002 && amp725 > 0.002 && amp60 > ampGuard * 5 && amp725 > ampGuard * 5,
        "both pseudo pitches must sound (60: \(amp60), 72.5: \(amp725), guard: \(ampGuard))")
    // Note-off releases both independent voices.
    let offMark = backend.recordedRegisterWrites().count
    ymfSend(backend, [ymfTimed(.noteOff(note: 60, velocity: 0))])
    let offWrites = ymfWritesSince(backend, offMark)
    for address in keyOns {
        #expect(
            offWrites.last { $0.address == address }.map { $0.data & 0x20 == 0 } ?? false,
            "note-off must key off \(address)")
    }
}

@Test func fixedPitchAbove127WrapsDownOctave() throws {
    // fixedNote 200 resolves to 72 (200 - 128), upstream semantics;
    // a melodic fixed-pitch instrument ignores the played key (60).
    var fixed = YMFEdgeInstrument()
    fixed.flags = 0x40  // fixed pitch
    fixed.fixedNote = 200
    let backend = YMF262Backend()
    try backend.loadBank(makeEdgeWOPL([0: fixed]))
    try backend.configure(sampleRate: 48_000)
    ymfSend(backend, [ymfTimed(.noteOn(note: 60, velocity: 127))])
    _ = ymfRender(backend, seconds: 0.1, rate: 48_000)
    let audio = ymfRender(backend, seconds: 0.3, rate: 48_000)
    let measured = ymfMeasuredHz(audio)
    #expect(
        abs(measured - 523.25) / 523.25 < 0.025,
        "fixed 200 must sound as MIDI 72 (523.25 Hz), got \(measured) Hz")
}

@Test func highNotes115And127SoundAtPitch() throws {
    // Above the block-7 ceiling the pitch must fold octave(s) +
    // multiplier instead of saturating at ~6208 Hz: the sounding
    // fundamental stays at the requested note.
    let cases: [(note: UInt8, hz: Double)] = [(115, 6271.93), (127, 12543.85)]
    for c in cases {
        let backend = YMF262Backend()
        try backend.loadBank(makeSynthWOPL())
        try backend.configure(sampleRate: 48_000)
        ymfSend(backend, [ymfTimed(.noteOn(note: c.note, velocity: 127))])
        _ = ymfRender(backend, seconds: 0.1, rate: 48_000)
        let audio = ymfRender(backend, seconds: 0.5, rate: 48_000)
        let measured = ymfMeasuredHz(audio)
        #expect(
            abs(measured - c.hz) / c.hz < 0.025,
            "MIDI \(c.note): measured \(measured) Hz, want \(c.hz) Hz")
    }
}

@Test func bendAcrossFoldBoundaryRestoresPitch() throws {
    // Bend 108 -> 120 crosses the fold boundary (fold 0 -> 1);
    // bending back to center must restore the unfolded pitch.
    #expect(OPL3RegisterPlan.foldedPitch(midiNote: 120).octaveFold == 1)
    #expect(OPL3RegisterPlan.foldedPitch(midiNote: 108).octaveFold == 0)
    #expect(OPL3RegisterPlan.foldedAvekf(0x21, octaveFold: 0) == 0x21)
    let backend = YMF262Backend()
    try backend.loadBank(makeSynthWOPL())
    try backend.configure(sampleRate: 48_000)
    ymfSend(
        backend,
        [
            ymfTimed(.pitchBendRange(semitones: 12, cents: 0)),
            ymfTimed(.noteOn(note: 108, velocity: 127)),
        ])
    _ = ymfRender(backend, seconds: 0.1, rate: 48_000)
    let base = ymfRender(backend, seconds: 0.3, rate: 48_000)
    #expect(
        abs(ymfMeasuredHz(base) - 4186.01) / 4186.01 < 0.025,
        "MIDI 108: \(ymfMeasuredHz(base)) Hz")
    ymfSend(backend, [ymfTimed(.pitchBend(value: 16_383))])
    _ = ymfRender(backend, seconds: 0.05, rate: 48_000)
    let bent = ymfRender(backend, seconds: 0.3, rate: 48_000)
    #expect(
        abs(ymfMeasuredHz(bent) - 8372.02) / 8372.02 < 0.025,
        "bent to MIDI 120 across fold: \(ymfMeasuredHz(bent)) Hz")
    ymfSend(backend, [ymfTimed(.pitchBend(value: 8192))])
    _ = ymfRender(backend, seconds: 0.05, rate: 48_000)
    let restored = ymfRender(backend, seconds: 0.3, rate: 48_000)
    #expect(
        abs(ymfMeasuredHz(restored) - 4186.01) / 4186.01 < 0.025,
        "bend center must restore MIDI 108: \(ymfMeasuredHz(restored)) Hz")
}

// MARK: - Bundled GM default (dmxopl.wopl) vs explicit AIL fatman
//
// The bundled default is DMXOPL GENMIDI(GS).wopl (byte-identical to
// ymfmidi GENMIDI.wopl: v3, 22 melodic + 3 percussion banks, volume
// model 0). These tests use a bare YMF262Backend() so they pin the
// default itself; AIL-law pins use makeAILBackend() (fatman fixture).

@Test func defaultBackendBundlesGMCounts() {
    let backend = YMF262Backend()
    let counts = backend.bankCountsForTesting()
    #expect(
        counts.melodic == 22 && counts.percussion == 3,
        "bundled default must be GENMIDI 22+3, got \(counts)")
}

@Test func initWithCorruptBankDataFallsBackToGMDefault() {
    // init(bankData:) contract: unparseable data falls back to the
    // bundled bank instead of trapping or installing garbage.
    let backend = YMF262Backend(bankData: Data([0x00, 0x01, 0x02]))
    let counts = backend.bankCountsForTesting()
    #expect(counts.melodic == 22 && counts.percussion == 3)
}

@Test func initWithExplicitFatmanKeepsAILCounts() throws {
    let fatman = try Data(contentsOf: URL(fileURLWithPath: fatmanPath()))
    let backend = YMF262Backend(bankData: fatman)
    let counts = backend.bankCountsForTesting()
    #expect(counts.melodic == 1 && counts.percussion == 1)
}

@Test func loadBankRejectsCorruptAndKeepsPreviousBank() throws {
    // loadBank is all-or-nothing: a rejected bank (truncated fatman,
    // 1000 of 16983 bytes) must leave the previous bank installed.
    let backend = YMF262Backend()
    try backend.loadBank(Data(contentsOf: URL(fileURLWithPath: fatmanPath())))
    #expect(backend.bankCountsForTesting().melodic == 1)
    let truncated = try Data(contentsOf: URL(fileURLWithPath: fatmanPath())).prefix(1000)
    do {
        try backend.loadBank(Data(truncated))
        Issue.record("truncated bank must be rejected")
    } catch {
        // backendInitFailed expected; previous bank stays installed.
    }
    let counts = backend.bankCountsForTesting()
    #expect(
        counts.melodic == 1 && counts.percussion == 1,
        "rejected loadBank must keep the explicit fatman bank, got \(counts)")
}

@Test func defaultGMSoundsAndGSBankSelectsRealFourOperator() throws {
    // Upstream keying (ymfmidi patches.cpp loadWOPL): GS banks key by
    // MSB, XG banks by LSB. Bank No. 8 (MSB 8) program 0 "Piano 1w"
    // is a real 4-op patch (flags 0x01), so selecting it must set
    // the 0x104 pair bit for channel 0 and sound.
    let backend = YMF262Backend()
    try backend.configure(sampleRate: 48_000)
    backend.setRegisterRecordingEnabled(true)
    ymfSend(
        backend,
        [
            ymfTimed(.controlChange(controller: 0, value: 8)),
            ymfTimed(.programChange(0)),
            ymfTimed(.noteOn(note: 60, velocity: 127)),
        ])
    _ = ymfRender(backend, seconds: 0.05, rate: 48_000)  // flush deferred key-on
    let writes = backend.recordedRegisterWrites()
    #expect(
        writes.contains { $0.address == 0x104 && $0.data & 0x01 != 0 },
        "GS Piano 1w must chain channel 0 as real 4-op")
    let audio = ymfRender(backend, seconds: 0.2, rate: 48_000)
    #expect(ymfRMS(audio.l[...]) > 0.001, "GS bank program 0 must sound")
}

@Test func defaultGMXGBlankProgramFallsBackToGMBank() throws {
    // XG Bank 64 (LSB 64) program 0 is blank upstream (flags & 0x04,
    // all-zero operators). Builtin blank fallback: (0,0) bank
    // program 0 (GM "Acoustic Grand Piano", pseudo-4op) sounds
    // instead — two voices keyed, not silence.
    let backend = YMF262Backend()
    try backend.configure(sampleRate: 48_000)
    backend.setRegisterRecordingEnabled(true)
    let mark = backend.recordedRegisterWrites().count
    ymfSend(
        backend,
        [
            ymfTimed(.controlChange(controller: 32, value: 64)),
            ymfTimed(.programChange(0)),
            ymfTimed(.noteOn(note: 60, velocity: 127)),
        ])
    _ = ymfRender(backend, seconds: 0.05, rate: 48_000)  // flush deferred key-ons
    let writes = ymfWritesSince(backend, mark)
    #expect(
        Set(ymfKeyOnAddresses(writes)).count == 2,
        "fallback GM piano is pseudo-4op: two voices must key, got \(ymfKeyOnAddresses(writes))")
    let audio = ymfRender(backend, seconds: 0.2, rate: 48_000)
    #expect(ymfRMS(audio.l[...]) > 0.001, "blank XG program must fall back to GM and sound")
}

@Test func percussionFixedNoteAbove127WrapsDownOctave() throws {
    // Drum-channel twin of fixedPitchAbove127WrapsDownOctave:
    // percussion fixedNote 200 resolves to 72 upstream (>= 128
    // subtracts 128 once), so key 36 on channel 9 sounds at
    // 523.25 Hz, not at its played pitch.
    let backend = YMF262Backend()
    try backend.loadBank(makeSynthWOPL(percussionBanks: 1, percussionFixedNote: 200))
    try backend.configure(sampleRate: 48_000)
    ymfSend(backend, [ymfTimed(.noteOn(note: 36, velocity: 127), channel: 9)])
    _ = ymfRender(backend, seconds: 0.1, rate: 48_000)
    let audio = ymfRender(backend, seconds: 0.3, rate: 48_000)
    let measured = ymfMeasuredHz(audio)
    #expect(
        abs(measured - 523.25) / 523.25 < 0.025,
        "drum fixed 200 must sound as MIDI 72 (523.25 Hz), got \(measured) Hz")
}

@Test func explicitFatmanCC11LiveScalesCarrierExactly() throws {
    // AIL volume law on the explicit fatman bank (volume model 6):
    // midiVolume = CC7*CC11 graph. Default CC7=100. CC11=0 zeroes
    // midiVolume, so the FM carrier TL collapses to 63 (loudness 0)
    // live; CC11=64 gives midiVolume 51 (100*64*2>>8=50,+1; then
    // velocity-127 graph 127: 51*127*2>>8=50,+1) at velocity 127.
    // Expected carrier TLs are computed from the fatman patch bytes
    // in the fixture (program 69), per model_ail.c, not observed.
    let backend = try makeAILBackend()
    let fatman = try Data(contentsOf: URL(fileURLWithPath: fatmanPath()))
    let patch = try WOPLBankParser.parse(fatman).melodicBanks[0].instruments[69]
    backend.setRegisterRecordingEnabled(true)
    ymfSend(
        backend,
        [
            ymfTimed(.programChange(69)),
            ymfTimed(.noteOn(note: 48, velocity: 127)),
        ])
    _ = ymfRender(backend, seconds: 0.05, rate: 48_000)
    func carrierLevel() -> UInt8? {
        backend.recordedRegisterWrites().last { $0.address == 0x43 }?.data
    }
    let carPatch = Int(patch.ops[0].kslTl & 0x3F)
    let carKSR = patch.ops[0].kslTl & 0xC0
    #expect(carrierLevel() == carKSR | UInt8(63 - (63 - carPatch) * 100 / 127))
    ymfSend(backend, [ymfTimed(.controlChange(controller: 11, value: 0))])
    #expect(
        carrierLevel() == carKSR | 63,
        "CC11=0 must collapse carrier loudness to TL 63")
    ymfSend(backend, [ymfTimed(.controlChange(controller: 11, value: 64))])
    #expect(
        carrierLevel() == carKSR | UInt8(63 - (63 - carPatch) * 51 / 127),
        "CC11=64 must scale carrier by AIL midiVolume 51")
    // Restoring CC11=127 returns to the default midiVolume 100
    // (100*127*2>>8=99,+1; velocity graph again 100).
    ymfSend(backend, [ymfTimed(.controlChange(controller: 11, value: 127))])
    #expect(
        carrierLevel() == carKSR | UInt8(63 - (63 - carPatch) * 100 / 127),
        "CC11=127 must restore the default carrier TL")
}

@Test func defaultGMProgramZeroIsPseudoFourOperator() throws {
    // GM bank program 0 (flags 0x03) is pseudo-4op upstream: two
    // independent 2-op voices keyed, real 4-op chain bit clear.
    let backend = YMF262Backend()
    try backend.configure(sampleRate: 48_000)
    backend.setRegisterRecordingEnabled(true)
    ymfSend(backend, [ymfTimed(.noteOn(note: 60, velocity: 127))])
    _ = ymfRender(backend, seconds: 0.05, rate: 48_000)  // flush deferred key-ons
    let writes = backend.recordedRegisterWrites()
    #expect(
        Set(ymfKeyOnAddresses(writes)).count == 2,
        "GM Piano must key two independent voices, got \(ymfKeyOnAddresses(writes))")
    #expect(
        writes.filter { $0.address == 0x104 }.allSatisfy { $0.data == 0 },
        "pseudo-4op must not set the real 4-op chain bit")
}

// MARK: - Builtin (dmxopl) volume / pan / drum / blank-fallback laws
//
// Builtin model (usesBuiltinBankModel): ymfmidi player.cpp
// updateVolume attenuation table over (effectiveVelocity * synthVol) >> 9,
// CC7 default 100 (project-wide, matches PortAndChannelState) and
// CC11 default 127. Builtin expression pre-synthesis (AIL first
// stage, before the ymfmidi table): synthVol = (CC7*CC11*2)>>8
// (+1 when nonzero), then atten = map[(effVel*synthVol)>>9] and
// carrier TL = min(63, patch+atten); CC11=127 reproduces CC7
// exactly (CC7>=2), CC11=0 gives atten 80 -> TL 63. Pan thresholds
// CC10 <32 left, >=96 right; drum kits selected by drum-channel
// program value (percussion bank LSB),
// fixed pitch from fixedNote + noteOffset; blank melodic programs
// fall back to the (0,0) bank. Custom banks keep the AIL laws above.
/// (carrierTLs, modulatorTLs) low-6-bit values written since `mark`
/// for the voices keyed anywhere in the recording. Positions come
/// from ALL key-on writes (live CC segments contain no new key-ons);
/// only TL writes after `mark` count, so callers re-mark per segment.
private func builtinVoiceTLs(
    _ backend: YMF262Backend, since mark: Int
) -> (carriers: Set<UInt8>, modulators: Set<UInt8>) {
    let all = backend.recordedRegisterWrites()
    let segment = Array(all.dropFirst(mark))
    var carriers: Set<UInt8> = []
    var modulators: Set<UInt8> = []
    for keyAddr in Set(
        all.filter {
            (0xB0...0xB8).contains($0.address & 0xFF) && $0.data & 0x20 != 0
        }.map(\.address))
    {
        let offset = Int(keyAddr & 0xFF) - 0xB0
        guard
            let channel = (0..<18).first(where: {
                OPL3RegisterPlan.channelOffset($0) == offset
            })
        else { continue }
        let ops = OPL3RegisterPlan.operatorOpnums(channel: channel, fourOperator: false)
        let bankBit = keyAddr & 0x100
        func lastLevel(_ opnum: Int) -> UInt8? {
            let reg = UInt16(OPL3RegisterPlan.register(opnum: opnum, kind: .level))
            return (segment.last { $0.address == reg || $0.address == bankBit | reg }?.data)
                .map { $0 & 0x3F }
        }
        if let mod = lastLevel(ops[0]) { modulators.insert(mod) }
        if let car = lastLevel(ops[1]) { carriers.insert(car) }
    }
    return (carriers, modulators)
}

@Test func builtinVolumeAttenuationTableExact() throws {
    // GM bank 0 program 0 patch TLs (ops 0..3, low 6 bits)
    // [9, 22, 10, 19], FM/FM dual: scaled ops are the two carriers
    // (9, 10); modulators (22, 19) never move. Upstream attenuation
    // map idx = (effVel * CC7) >> 9:
    // vel127/CC7=127 -> idx31 -> 0; vel127/CC7=100 -> idx24 -> 3;
    // vel64/CC7=127 -> idx15 -> 10.
    let cases: [(velocity: UInt8, cc7: UInt8?, carriers: Set<UInt8>)] = [
        (127, nil, [12, 13]),  // unsent CC7: project default 100 -> atten 3
        (127, 127, [9, 10]),  // explicit CC7=127 -> atten 0, patch TLs exact
        (127, 100, [12, 13]),
        (64, 127, [19, 20]),
    ]
    for c in cases {
        let backend = YMF262Backend()
        try backend.configure(sampleRate: 48_000)
        backend.setRegisterRecordingEnabled(true)
        var events: [TimedBackendEvent] = []
        if let cc7 = c.cc7 {
            events.append(ymfTimed(.controlChange(controller: 7, value: cc7)))
        }
        events.append(ymfTimed(.noteOn(note: 60, velocity: c.velocity)))
        let mark = backend.recordedRegisterWrites().count
        ymfSend(backend, events)
        _ = ymfRender(backend, seconds: 0.05, rate: 48_000)
        let tls = builtinVoiceTLs(backend, since: mark)
        #expect(
            tls.carriers == c.carriers,
            "vel \(c.velocity) cc7 \(String(describing: c.cc7)): \(tls.carriers)")
        #expect(tls.modulators == [22, 19], "modulators must stay at patch: \(tls.modulators)")
    }
}
@Test func builtinCCLiveUpdatesUseFixedVoiceVelocity() throws {
    // Live CC7/CC11 recompute from the voice's note-on effective
    // velocity (127 here), segment by segment. Builtin expression
    // pre-synthesis: synthVol=(CC7*CC11*2)>>8 (+1 if nonzero), then
    // atten=map[(effVel*synthVol)>>9] on scaled carriers only.
    // CC7=127: CC11=127 -> [9,10]; CC11=106 -> synthVol 106, idx 26,
    // atten 2 -> [11,12]; CC11=100 -> synthVol 100, idx 24, atten 3
    // -> [12,13]; CC11=0 -> synthVol 0, atten 80 -> [63,63].
    // CC11=127 with CC7=100 -> [12,13]. Modulators stay [22,19].
    let backend = YMF262Backend()
    try backend.configure(sampleRate: 48_000)
    backend.setRegisterRecordingEnabled(true)
    var mark = backend.recordedRegisterWrites().count
    ymfSend(
        backend,
        [
            ymfTimed(.controlChange(controller: 7, value: 127)),
            ymfTimed(.noteOn(note: 60, velocity: 127)),
        ])
    _ = ymfRender(backend, seconds: 0.05, rate: 48_000)
    var tls = builtinVoiceTLs(backend, since: mark)
    #expect(tls.carriers == [9, 10] && tls.modulators == [22, 19], "note-on CC11=127: \(tls)")
    mark = backend.recordedRegisterWrites().count
    ymfSend(backend, [ymfTimed(.controlChange(controller: 11, value: 106))])
    tls = builtinVoiceTLs(backend, since: mark)
    #expect(tls.carriers == [11, 12] && tls.modulators == [22, 19], "CC11=106: \(tls)")
    mark = backend.recordedRegisterWrites().count
    ymfSend(backend, [ymfTimed(.controlChange(controller: 11, value: 100))])
    tls = builtinVoiceTLs(backend, since: mark)
    #expect(tls.carriers == [12, 13] && tls.modulators == [22, 19], "CC11=100: \(tls)")
    mark = backend.recordedRegisterWrites().count
    ymfSend(backend, [ymfTimed(.controlChange(controller: 11, value: 0))])
    tls = builtinVoiceTLs(backend, since: mark)
    #expect(tls.carriers == [63] && tls.modulators == [22, 19], "CC11=0: \(tls)")
    mark = backend.recordedRegisterWrites().count
    ymfSend(
        backend,
        [
            ymfTimed(.controlChange(controller: 11, value: 127)),
            ymfTimed(.controlChange(controller: 7, value: 100)),
        ])
    tls = builtinVoiceTLs(backend, since: mark)
    #expect(
        tls.carriers == [12, 13] && tls.modulators == [22, 19],
        "CC11=127 + CC7=100 restore: \(tls)")
}

@Test func builtinPanThresholdsAre32And96() throws {
    // ymfmidi updatePanning: pan < 32 left only, >= 96 right only,
    // 32...95 both. (48/80 stays for custom banks, pinned above.)
    let backend = YMF262Backend()
    try backend.configure(sampleRate: 48_000)
    let cases: [(pan: UInt8, left: Bool, right: Bool)] = [
        (0, true, false), (31, true, false), (32, true, true),
        (64, true, true), (95, true, true), (96, false, true), (127, false, true),
    ]
    var key: UInt8 = 60
    for c in cases {
        ymfSend(
            backend,
            [
                ymfTimed(.controlChange(controller: 10, value: c.pan)),
                ymfTimed(.noteOn(note: key, velocity: 127)),
            ])
        let audio = ymfRender(backend, seconds: 0.1, rate: 48_000)
        #expect((ymfRMS(audio.l[...]) > 0) == c.left, "pan \(c.pan) left")
        #expect((ymfRMS(audio.r[...]) > 0) == c.right, "pan \(c.pan) right")
        backend.allSoundOff(port: 0)
        _ = ymfRender(backend, seconds: 0.05, rate: 48_000)
        key += 1
    }
}

@Test func builtinDrumKitSelectByProgramAndFixedPitch() throws {
    // GENMIDI drums have no rhythm bits: kit = percussion bank whose
    // LSB equals the drum channel's program number (0 -> (0,0) GM
    // kit, 16 -> Power Kit). Key 36 fixedNote=25 + noteOffset1=+12
    // sounds at base pitch MIDI 37 in both kits; the kits differ in
    // patch TLs (GM carrier2 TL 38 vs Power carrier2 TL 9).
    func decodePitches(_ backend: YMF262Backend, since mark: Int) -> [Double] {
        let writes = Array(backend.recordedRegisterWrites().dropFirst(mark))
        let keyOns = Set(
            writes.filter {
                (0xB0...0xB8).contains($0.address & 0xFF) && $0.data & 0x20 != 0
            }.map(\.address))
        return keyOns.compactMap { addr in
            let offset = Int(addr & 0xFF) - 0xB0
            guard
                let b = writes.last(where: { $0.address == addr })?.data,
                let a = writes.last(where: {
                    ($0.address & 0xFF) == UInt16(0xA0 + offset)
                })?.data
            else { return nil }
            let block = Int((b >> 2) & 0x07)
            let fnum = Int(b & 0x03) << 8 | Int(a)
            let freq = Double(fnum) * Double(1 << block) * 14_318_180 / (288 * 1_048_576)
            return 69 + 12 * log2(freq / 440)
        }
    }
    for (program, carrier2TL) in [(UInt8(0), UInt8(38)), (UInt8(16), UInt8(9))] {
        let backend = YMF262Backend()
        try backend.configure(sampleRate: 48_000)
        backend.setRegisterRecordingEnabled(true)
        let mark = backend.recordedRegisterWrites().count
        ymfSend(
            backend,
            [
                ymfTimed(.controlChange(controller: 7, value: 127), channel: 9),
                ymfTimed(.programChange(program), channel: 9),
                ymfTimed(.noteOn(note: 36, velocity: 127), channel: 9),
            ])
        _ = ymfRender(backend, seconds: 0.05, rate: 48_000)
        let pitches = decodePitches(backend, since: mark)
        #expect(
            pitches.contains { abs($0 - 37) < 0.1 },
            "kit prog \(program): fixed 25 + offset 12 must base at MIDI 37, got \(pitches)")
        let tls = builtinVoiceTLs(backend, since: mark)
        #expect(
            tls.carriers.contains(carrier2TL),
            "kit prog \(program): carrier2 TL \(carrier2TL) expected in \(tls.carriers)")
        let audio = ymfRender(backend, seconds: 0.2, rate: 48_000)
        #expect(ymfRMS(audio.l[...]) > 0.001, "kit prog \(program) drum must sound")
    }
}

@Test func builtinBlankGSProgramFallsBackToGMBank() throws {
    // GS Bank No. 8 (MSB 8) has only 8 non-blank programs
    // (0, 14, 24, 25, 26, 30, 65, 80); program 1 is blank there.
    // Builtin fallback: (0,0) bank program 1, which is a sounding
    // GM patch — unlike the blank XG program 0 pin above.
    let backend = YMF262Backend()
    try backend.configure(sampleRate: 48_000)
    backend.setRegisterRecordingEnabled(true)
    let mark = backend.recordedRegisterWrites().count
    ymfSend(
        backend,
        [
            ymfTimed(.controlChange(controller: 0, value: 8)),
            ymfTimed(.programChange(1)),
            ymfTimed(.noteOn(note: 60, velocity: 127)),
        ])
    let audio = ymfRender(backend, seconds: 0.25, rate: 48_000)
    #expect(ymfRMS(audio.l[...]) > 0.001, "blank GS prog1 must fall back to GM prog1 and sound")
    #expect(
        !ymfKeyOnAddresses(ymfWritesSince(backend, mark)).isEmpty,
        "fallback voice must key a channel")
}

@Test func builtinSecondVoiceDetuneIsDetuneDividedBy64() throws {
    // ymfmidi patches.cpp: voice[1].finetune = midiCalcBend(detune/64
    // semitones). GM program 3 "Honky-tonk Piano" detune byte = 10,
    // so voice 2 sits +0.15625 semitones over the played note while
    // voice 1 stays exact. (Custom banks keep the ADLMIDI formula,
    // pinned by pseudoFourOperatorIsTwoIndependentVoices.)
    let backend = YMF262Backend()
    try backend.configure(sampleRate: 48_000)
    backend.setRegisterRecordingEnabled(true)
    let mark = backend.recordedRegisterWrites().count
    ymfSend(
        backend,
        [
            ymfTimed(.programChange(3)),
            ymfTimed(.noteOn(note: 60, velocity: 127)),
        ])
    _ = ymfRender(backend, seconds: 0.05, rate: 48_000)
    let writes = ymfWritesSince(backend, mark)
    let keyOns = Set(ymfKeyOnAddresses(writes))
    func midiNote(ofB address: UInt16) -> Double? {
        let offset = Int(address & 0xFF) - 0xB0
        guard
            let b = writes.last(where: { $0.address == address })?.data,
            let a = writes.last(where: {
                ($0.address & 0xFF) == UInt16(0xA0 + offset)
            })?.data
        else { return nil }
        let block = Int((b >> 2) & 0x07)
        let fnum = Int(b & 0x03) << 8 | Int(a)
        let freq = Double(fnum) * Double(1 << block) * 14_318_180 / (288 * 1_048_576)
        return 69 + 12 * log2(freq / 440)
    }
    let decoded = keyOns.compactMap { midiNote(ofB: $0) }
    #expect(decoded.contains { abs($0 - 60) < 0.05 }, "voice 1 exact: \(decoded)")
    #expect(
        decoded.contains { abs($0 - 60.15625) < 0.05 },
        "voice 2 must be +10/64 semitones: \(decoded)")
}

// MARK: - Builtin 5 Hz highpass (DC removal)

@Test func builtinHighpassRemovesDCOnBiasedPrograms() throws {
    // Upstream ymfmidi applies a recursive 5 Hz highpass by default
    // (player.cpp setFilter: coef = 1/((2*pi*5)/rate + 1)) to remove
    // DC offset. GENMIDI programs 16 "Drawbar Organ", 29
    // "Overdriven Guitar" and 30 "Distortion Guitar" are the biased
    // patches observed carrying DC without it: after the filter
    // settles (~32 ms time constant; 0.4 s here), the sustained tone
    // must still sound with its DC mean removed (small vs RMS).
    for program: UInt8 in [16, 29, 30] {
        let backend = YMF262Backend()
        try backend.configure(sampleRate: 48_000)
        ymfSend(
            backend,
            [
                ymfTimed(.controlChange(controller: 7, value: 127)),
                ymfTimed(.programChange(program)),
                ymfTimed(.noteOn(note: 60, velocity: 127)),
            ])
        _ = ymfRender(backend, seconds: 0.4, rate: 48_000)  // settle HP + envelope
        let audio = ymfRender(backend, seconds: 0.4, rate: 48_000)
        let rms = ymfRMS(audio.l[...])
        let mean = audio.l.map(Double.init).reduce(0, +) / Double(max(1, audio.l.count))
        #expect(rms > 0.001, "prog \(program) must still sound after HP")
        #expect(
            abs(mean) < 0.25 * Double(rms),
            "prog \(program): DC mean \(mean) vs RMS \(rms) (5 Hz HP must remove DC)")
    }
}

@Test func builtinAllSoundOffClearsHighpassState() throws {
    // allSoundOff must also clear the builtin filter's recursive
    // state: with the chip silent, a stale filter state would ring
    // a decaying tail into the output; cleared state renders exact
    // silence, and the next note starts clean (no DC transient).
    let backend = YMF262Backend()
    try backend.configure(sampleRate: 48_000)
    ymfSend(
        backend,
        [
            ymfTimed(.controlChange(controller: 7, value: 127)),
            ymfTimed(.programChange(16)),
            ymfTimed(.noteOn(note: 60, velocity: 127)),
        ])
    _ = ymfRender(backend, seconds: 0.4, rate: 48_000)
    backend.allSoundOff(port: 0)
    let silence = ymfRender(backend, seconds: 0.1, rate: 48_000)
    #expect(
        silence.l.allSatisfy { $0 == 0 } && silence.r.allSatisfy { $0 == 0 },
        "allSoundOff must clear HP state: no decaying filter tail")
    ymfSend(backend, [ymfTimed(.noteOn(note: 60, velocity: 127))])
    let restarted = ymfRender(backend, seconds: 0.3, rate: 48_000)
    #expect(ymfRMS(restarted.l[...]) > 0.001, "note after allSoundOff must sound cleanly")
    let steady = ymfRender(backend, seconds: 0.3, rate: 48_000)
    let rms = ymfRMS(steady.l[...])
    let mean = steady.l.map(Double.init).reduce(0, +) / Double(max(1, steady.l.count))
    #expect(
        abs(mean) < 0.25 * Double(rms),
        "restarted note: DC mean \(mean) vs RMS \(rms)")
}

// MARK: - Retained boundary cases (audio-level, engine-agnostic)
//
// Cases carried over from the later ymfmidi-native test pass where
// they pin backend-agnostic contracts (configure validation,
// velocity-0 note-off, standard reset, pitch-bend range events,
// master volume / peak reporting, nil-port allSoundOff, bank file
// loading) rather than engine-specific register behavior. Setup
// follows this file's idiom (synth WOPL + configure).

@Test func configureRejectsBadSampleRate() throws {
    let backend = YMF262Backend()
    for rate in [0.0, -48_000.0, Double.nan, Double.infinity] {
        do {
            try backend.configure(sampleRate: rate)
            Issue.record("configure(\(rate)) must throw")
        } catch {
            // expected: backendInitFailed
        }
    }
    #expect(backend.sampleRate == 0)
    try backend.configure(sampleRate: 48_000)
    #expect(backend.sampleRate == 48_000)
}

@Test func noteOnWithZeroVelocityIsNoteOff() throws {
    let backend = YMF262Backend()
    try backend.loadBank(makeSynthWOPL())
    try backend.configure(sampleRate: 48_000)
    ymfSend(backend, [ymfTimed(.noteOn(note: 69, velocity: 127))])
    _ = ymfRender(backend, seconds: 0.15, rate: 48_000)
    ymfSend(backend, [ymfTimed(.noteOn(note: 69, velocity: 0))])
    // Velocity-0 note-on releases like note-off: decay to digital
    // zero within 5 s (poll 0.25 s blocks).
    var decayed = false
    for _ in 0..<20 {
        let block = ymfRender(backend, seconds: 0.25, rate: 48_000)
        if block.l.allSatisfy({ $0 == 0 }) && block.r.allSatisfy({ $0 == 0 }) {
            decayed = true
            break
        }
    }
    #expect(decayed, "velocity-0 note-on must release the voice")
}

@Test func resetWithEachStandardSounds() throws {
    let backend = YMF262Backend()
    try backend.loadBank(makeSynthWOPL())
    try backend.configure(sampleRate: 48_000)
    for standard in MIDIStandard.allCases {
        backend.reset(port: 0, standard: standard)
        ymfSend(backend, [ymfTimed(.noteOn(note: 69, velocity: 127))])
        _ = ymfRender(backend, seconds: 0.1, rate: 48_000)  // settle attack transient
        let audio = ymfRender(backend, seconds: 0.3, rate: 48_000)
        let measured = ymfMeasuredHz(audio)
        #expect(abs(measured - 440) / 440 < 0.025, "\(standard): \(measured) Hz")
        backend.allSoundOff(port: 0)
        _ = ymfRender(backend, seconds: 0.05, rate: 48_000)
    }
}

@Test func pitchBendRangeEventSetsBendRange() throws {
    let backend = YMF262Backend()
    try backend.loadBank(makeSynthWOPL())
    try backend.configure(sampleRate: 48_000)
    ymfSend(
        backend,
        [
            ymfTimed(.pitchBendRange(semitones: 12, cents: 0)),
            ymfTimed(.noteOn(note: 69, velocity: 127)),
        ])
    _ = ymfRender(backend, seconds: 0.2, rate: 48_000)
    ymfSend(backend, [ymfTimed(.pitchBend(value: 16_383))])
    _ = ymfRender(backend, seconds: 0.05, rate: 48_000)  // settle bend step
    let audio = ymfRender(backend, seconds: 0.3, rate: 48_000)
    let measured = ymfMeasuredHz(audio)
    #expect(abs(measured - 880) / 880 < 0.025, "12-semitone range full bend = A5, got \(measured)")
}

@Test func masterVolumeScalesOutputAndRestores() throws {
    let backend = YMF262Backend()
    try backend.loadBank(makeSynthWOPL())
    try backend.configure(sampleRate: 48_000)
    ymfSend(backend, [ymfTimed(.noteOn(note: 69, velocity: 127))])
    _ = ymfRender(backend, seconds: 0.2, rate: 48_000)
    let loud = ymfRMS(ymfRender(backend, seconds: 0.2, rate: 48_000).l[...])
    #expect(loud > 0)
    backend.setMasterVolume(port: 0, 0.0)
    let muted = ymfRender(backend, seconds: 0.3, rate: 48_000)
    // Smoothed gain reaches (near) zero; tail window must be silent.
    #expect(ymfRMS(muted.l[7200...]) < loud / 100, "masterVolume 0 must silence output")
    backend.setMasterVolume(port: 0, 1.0)
    let restored = ymfRender(backend, seconds: 0.3, rate: 48_000)
    #expect(ymfRMS(restored.l[7200...]) > loud / 2, "masterVolume 1 must restore output")
}

@Test func peakReportsLastRenderPerChannelWithoutClearingOnRead() throws {
    let backend = YMF262Backend()
    try backend.loadBank(makeSynthWOPL())
    try backend.configure(sampleRate: 48_000)
    #expect(backend.peak(port: 0, channel: 0).l == 0 && backend.peak(port: 0, channel: 0).r == 0)
    ymfSend(backend, [ymfTimed(.noteOn(note: 69, velocity: 127))])
    _ = ymfRender(backend, seconds: 0.1, rate: 48_000)
    let first = backend.peak(port: 0, channel: 0)
    #expect(first.l > 0 && first.r > 0, "center-panned voice must peak both sides: \(first)")
    // Reading does not clear; only the next render overwrites.
    let second = backend.peak(port: 0, channel: 0)
    #expect(second.l == first.l && second.r == first.r)
    // Peak is pre-master-volume (PeakReportingBackend contract):
    // muting via setMasterVolume silences the rendered audio but
    // the next render still reports the pre-gain peak.
    backend.setMasterVolume(port: 0, 0.0)
    let mutedAudio = ymfRender(backend, seconds: 0.2, rate: 48_000)
    #expect(
        ymfRMS(mutedAudio.l[4800...]) < first.l / 20, "masterVolume 0 must silence rendered audio")
    let preMaster = backend.peak(port: 0, channel: 0)
    #expect(preMaster.l > 0 && preMaster.r > 0, "peak must be pre-master-volume: \(preMaster)")
    backend.setMasterVolume(port: 0, 1.0)
    // A channel with no active note reports silence even while ch0 sounds.
    let idle = backend.peak(port: 0, channel: 5)
    #expect(idle.l == 0 && idle.r == 0)
    backend.allSoundOff(port: 0)
    _ = ymfRender(backend, seconds: 0.1, rate: 48_000)
    let after = backend.peak(port: 0, channel: 0)
    #expect(after.l == 0 && after.r == 0)
}

@Test func allSoundOffNilPortSilencesAllChannels() throws {
    let backend = YMF262Backend()
    try backend.loadBank(makeSynthWOPL())
    try backend.configure(sampleRate: 48_000)
    ymfSend(backend, [ymfTimed(.noteOn(note: 60, velocity: 127))])
    ymfSend(backend, [ymfTimed(.noteOn(note: 64, velocity: 127), channel: 3)])
    _ = ymfRender(backend, seconds: 0.15, rate: 48_000)
    backend.allSoundOff(port: nil)
    let cut = ymfRender(backend, seconds: 0.1, rate: 48_000)
    #expect(cut.l[2400...].allSatisfy { $0 == 0 } && cut.r[2400...].allSatisfy { $0 == 0 })
}

@Test func loadBankFileSelectsBankAndMissingFileThrows() throws {
    let backend = YMF262Backend()
    try backend.loadBankFile(path: fatmanPath())
    let counts = backend.bankCountsForTesting()
    #expect(
        counts.melodic == 1 && counts.percussion == 1,
        "explicit file bank must install, got \(counts)")
    do {
        try backend.loadBankFile(path: "/nonexistent/ymf262-test-bank.wopl")
        Issue.record("missing bank file must throw")
    } catch {
        // expected
    }
    let after = backend.bankCountsForTesting()
    #expect(
        after.melodic == 1 && after.percussion == 1, "failed loadBankFile must keep previous bank")
}

// MARK: - 12-chip integration (free pseudo, silent reclaim, CC120/pedal)

/// Edge-bank recipes shared below: program 0 = loud 2-op single,
/// program 1 = fast-decay to silent sustain (SL=15) 2-op single,
/// program 2 = pseudo-4op with second voice +12 semitones,
/// program 3 = true 4-op (alg 10 by zero fbConn) whose carriers
/// (ops 0/2) decay to silent sustain while modulator ops[3] stays
/// loud -- inaudible only while the pair stays chained.
private func makeIntegrationWOPL() -> Data {
    var silentDecay = YMFEdgeInstrument()
    silentDecay.atdec = [0xFF, 0xFF, 0xFF, 0xFF]
    silentDecay.susrel = [0xFF, 0xFF, 0xFF, 0xFF]
    var pseudo = YMFEdgeInstrument()
    pseudo.flags = 0x03
    pseudo.noteOffset2 = 12
    var trueSilentCarriers = YMFEdgeInstrument()
    trueSilentCarriers.flags = 0x01
    trueSilentCarriers.atdec = [0xFF, 0xF0, 0xFF, 0xF0]
    trueSilentCarriers.susrel = [0xFF, 0x77, 0xFF, 0x07]
    return makeEdgeWOPL([
        0: YMFEdgeInstrument(), 1: silentDecay, 2: pseudo, 3: trueSilentCarriers,
    ])
}

private func ymfHz(_ note: Int) -> Double {
    440.0 * pow(2.0, Double(note - 69) / 12.0)
}

@Test func pseudoFourOperatorHalvesCanLiveOnDifferentChips() throws {
    // Fill 2 chips with singles, release one slot per chip, then a
    // pseudo note must take the two freed slots across chips and
    // program the second voice on the partner's own chip.
    let backend = YMF262Backend()
    backend.setNumChips(2)
    try backend.loadBank(makeIntegrationWOPL())
    try backend.configure(sampleRate: 48_000)
    backend.setRegisterRecordingEnabled(true)
    var slotByIndex: [Int: OPL3VoiceAllocator.Slot] = [:]
    var index = 0
    for ch in [UInt8(0), UInt8(1)] {
        for key in 36..<54 {
            ymfSend(
                backend,
                [
                    ymfTimed(.programChange(0), channel: ch),
                    ymfTimed(.noteOn(note: UInt8(key), velocity: 127), channel: ch),
                ])
            if let alloc = backend.lastAllocationForTesting() {
                slotByIndex[index] = alloc.slot
            }
            index += 1
        }
    }
    #expect(slotByIndex.count == 36)
    // Release the newest slot on each chip.
    for chip in [0, 1] {
        guard
            let newest = slotByIndex.filter({ $0.value.chip == chip }).max(by: { $0.key < $1.key })
        else {
            Issue.record("no slot found on chip \(chip)")
            continue
        }
        let ch: UInt8 = newest.key < 18 ? 0 : 1
        let key = UInt8(36 + (newest.key % 18))
        ymfSend(backend, [ymfTimed(.noteOff(note: key, velocity: 64), channel: ch)])
    }
    _ = ymfRender(backend, seconds: 0.4, rate: 48_000)  // release tails finish
    let mark = backend.recordedRegisterWrites().count
    ymfSend(
        backend,
        [
            ymfTimed(.programChange(2)),
            ymfTimed(.noteOn(note: 60, velocity: 127)),
        ])
    let alloc = backend.lastAllocationForTesting()
    #expect(alloc?.partner != nil, "pseudo granted complete: \(String(describing: alloc))")
    if let alloc, let partner = alloc.partner {
        #expect(
            alloc.slot.chip != partner.chip,
            "halves on different chips: master \(alloc.slot) partner \(partner)")
        let writes = Array(backend.recordedRegisterWritesWithChipForTesting().dropFirst(mark))
        let partnerC0 = UInt16(0xC0 + OPL3RegisterPlan.channelOffset(partner.channel))
        let partnerB0 = UInt16(0xB0 + OPL3RegisterPlan.channelOffset(partner.channel))
        #expect(
            writes.contains { $0.chip == partner.chip && $0.address == partnerC0 },
            "second voice C0 programmed on partner chip \(partner.chip)")
        #expect(
            writes.contains {
                $0.chip == partner.chip && $0.address == partnerB0 && $0.data & 0x20 != 0
            },
            "second voice keyed on partner chip \(partner.chip)")
        // Master/partner may share a channel number (both freed
        // slots here are channel 17 on their chips), so addresses
        // coincide across chips; the partner's own programming is
        // proven by its C0/level writes landing on the partner
        // chip exactly once each, plus both pitches sounding.
        let partnerC0Count = writes.filter {
            $0.chip == partner.chip && $0.address == partnerC0
        }.count
        #expect(
            partnerC0Count == 1, "partner C0 written once on partner chip, got \(partnerC0Count)")
        let partnerCarrierLevel = UInt16(
            OPL3RegisterPlan.register(
                opnum: OPL3RegisterPlan.operatorOpnum(channel: partner.channel, slot: 1),
                kind: .level))
        #expect(
            writes.contains {
                $0.chip == partner.chip && $0.address == partnerCarrierLevel
            },
            "second voice carrier programmed on partner chip")
    }
    _ = ymfRender(backend, seconds: 0.2, rate: 48_000)  // flush deferred key-ons
    let audio = ymfRender(backend, seconds: 0.4, rate: 48_000)
    #expect(ymfToneAmplitude(audio.l[...], hz: ymfHz(60)) > 0.002, "master half sounds")
    #expect(ymfToneAmplitude(audio.l[...], hz: ymfHz(72)) > 0.002, "partner half sounds")
}

@Test func silentHeldVoicesAreReclaimedBeforeStealingSoundingOnes() throws {
    // 1 chip full: 16 loud held singles + 2 held singles decayed to
    // a silent sustain (EG proven silent). A new pseudo note must
    // reclaim exactly those two slots (silentReclaimed, no steal)
    // and sound both halves.
    let backend = YMF262Backend()
    backend.setNumChips(1)
    try backend.loadBank(makeIntegrationWOPL())
    try backend.configure(sampleRate: 48_000)
    var silentSlots = Set<OPL3VoiceAllocator.Slot>()
    for key in 40...55 {
        ymfSend(
            backend,
            [
                ymfTimed(.programChange(0)),
                ymfTimed(.noteOn(note: UInt8(key), velocity: 127)),
            ])
    }
    for key in [UInt8(56), UInt8(57)] {
        ymfSend(
            backend,
            [
                ymfTimed(.programChange(1)),
                ymfTimed(.noteOn(note: key, velocity: 127)),
            ])
        if let alloc = backend.lastAllocationForTesting() {
            silentSlots.insert(alloc.slot)
        }
    }
    #expect(silentSlots.count == 2)
    _ = ymfRender(backend, seconds: 0.8, rate: 48_000)  // decay to silent sustain
    ymfSend(
        backend,
        [
            ymfTimed(.programChange(2)),
            ymfTimed(.noteOn(note: 72, velocity: 127)),
        ])
    let alloc = backend.lastAllocationForTesting()
    #expect(alloc?.partner != nil, "pseudo complete via reclaim: \(String(describing: alloc))")
    if let alloc {
        #expect(alloc.outcome.contains(.silentReclaimed), "outcome \(alloc.outcome)")
        #expect(!alloc.outcome.contains(.stolen), "outcome \(alloc.outcome)")
        #expect(Set(alloc.evicted) == silentSlots, "evicted \(alloc.evicted)")
    }
    _ = ymfRender(backend, seconds: 0.2, rate: 48_000)
    let audio = ymfRender(backend, seconds: 0.4, rate: 48_000)
    #expect(ymfToneAmplitude(audio.l[...], hz: ymfHz(72)) > 0.002, "master half sounds")
    #expect(ymfToneAmplitude(audio.l[...], hz: ymfHz(84)) > 0.002, "partner half sounds")
}

@Test func loudLongNoteIsNotChosenAsVictimOverQuietFillers() throws {
    // 1 chip full of sounding held singles: one loud long note
    // (velocity 127) plus 17 quiet ones (velocity 24). A new pseudo
    // at zero free slots steals the quietest single (degraded), all
    // voices are sounding so nothing is silent-reclaimed, and the
    // loud long note keeps sounding.
    let backend = YMF262Backend()
    backend.setNumChips(1)
    try backend.loadBank(makeIntegrationWOPL())
    try backend.configure(sampleRate: 48_000)
    ymfSend(
        backend,
        [ymfTimed(.programChange(0)), ymfTimed(.noteOn(note: 40, velocity: 127))])
    let longSlot = backend.lastAllocationForTesting()?.slot
    for key in 41...57 {
        ymfSend(
            backend,
            [
                ymfTimed(.programChange(0)),
                ymfTimed(.noteOn(note: UInt8(key), velocity: 24)),
            ])
    }
    _ = ymfRender(backend, seconds: 0.4, rate: 48_000)
    let before = ymfRender(backend, seconds: 0.3, rate: 48_000)
    let beforeTone = ymfToneAmplitude(before.l[...], hz: ymfHz(40))
    #expect(beforeTone > 0.002, "long note sounding before, tone \(beforeTone)")
    ymfSend(
        backend,
        [
            ymfTimed(.programChange(2)),
            ymfTimed(.noteOn(note: 72, velocity: 127)),
        ])
    let alloc = backend.lastAllocationForTesting()
    #expect(alloc != nil, "degraded allocation expected")
    if let alloc, let longSlot {
        #expect(alloc.partner == nil, "single victim degrades pseudo: \(alloc)")
        #expect(alloc.evicted.count == 1, "one victim: \(alloc.evicted)")
        #expect(!alloc.evicted.contains(longSlot), "long loud slot must survive")
        #expect(alloc.outcome.contains(.stolen), "outcome \(alloc.outcome)")
        #expect(!alloc.outcome.contains(.silentReclaimed), "outcome \(alloc.outcome)")
    }
    _ = ymfRender(backend, seconds: 0.2, rate: 48_000)
    let after = ymfRender(backend, seconds: 0.3, rate: 48_000)
    let afterTone = ymfToneAmplitude(after.l[...], hz: ymfHz(40))
    #expect(afterTone > beforeTone * 0.5, "long note still sounding: \(afterTone) vs \(beforeTone)")
}

@Test func cc120SilencesPedalHeldTailOnHighChip() throws {
    // Default 12-chip backend: fill chips 0...5 with filler notes on
    // other channels so the target note lands on chip 6; hold it with
    // the sustain pedal, then CC120 must cut it (and its tail record
    // on chip 6) instantly.
    let backend = YMF262Backend()
    try backend.loadBank(makeSynthWOPL())
    try backend.configure(sampleRate: 48_000)
    #expect(backend.numChipsForTesting() == 12)
    // Filler keys stay below 48: key 48's fundamental is exactly
    // target key 60's octave-down, whose spectral leakage into the
    // 60 Hz measurement would swamp the cut ratio. (Channel 9 is
    // the drum channel and would not allocate on this bank.)
    var filled = 0
    outer: for ch in [UInt8(1), 2, 3, 4, 5, 6, 7, 8, 10] {
        for key in 36..<48 {
            if filled >= 108 { break outer }
            ymfSend(
                backend,
                [ymfTimed(.noteOn(note: UInt8(key), velocity: 100), channel: ch)])
            filled += 1
        }
    }
    ymfSend(backend, [ymfTimed(.noteOn(note: 60, velocity: 127))])
    let targetChip = backend.lastAllocationForTesting()?.slot.chip ?? -1
    #expect(targetChip >= 6, "target must land past chip 5, got \(targetChip)")
    _ = ymfRender(backend, seconds: 0.3, rate: 48_000)
    // Isolate the target: CC120 every filler channel so their
    // combined leakage cannot masquerade as target tone after the
    // cut (probe-verified: isolated cut ratio is 0).
    for ch in [UInt8(1), 2, 3, 4, 5, 6, 7, 8, 10] {
        ymfSend(backend, [ymfTimed(.controlChange(controller: 120, value: 0), channel: ch)])
    }
    _ = ymfRender(backend, seconds: 0.2, rate: 48_000)
    ymfSend(
        backend,
        [
            ymfTimed(.controlChange(controller: 64, value: 127)),
            ymfTimed(.noteOff(note: 60, velocity: 64)),
        ])
    let held = ymfRender(backend, seconds: 0.3, rate: 48_000)
    let heldTone = ymfToneAmplitude(held.l[7200...], hz: ymfHz(60))
    #expect(heldTone > 0.002, "pedal-held target sounding, tone \(heldTone)")
    ymfSend(backend, [ymfTimed(.controlChange(controller: 120, value: 0))])
    let cut = ymfRender(backend, seconds: 0.3, rate: 48_000)
    let cutTone = ymfToneAmplitude(cut.l[7200...], hz: ymfHz(60))
    #expect(cutTone < heldTone * 0.1, "CC120 cuts target: \(cutTone) vs \(heldTone)")
}

@Test func splitTruePairSilencesUnusedHalfBeforeClearingChainBit() throws {
    // Audit regression: a silent true-4op pair (carriers decayed
    // silent, modulator ops[3] still loud) is half-reclaimed by a
    // new pseudo note. Untying the pair must close the unused
    // half's C0 routing BEFORE the 0x104 write, or its former
    // modulator becomes an audible independent carrier.
    let backend = YMF262Backend()
    backend.setNumChips(1)
    try backend.loadBank(makeIntegrationWOPL())
    try backend.configure(sampleRate: 48_000)
    ymfSend(
        backend,
        [ymfTimed(.programChange(3)), ymfTimed(.noteOn(note: 60, velocity: 127))])
    let trueAlloc = backend.lastAllocationForTesting()
    #expect(trueAlloc?.partner != nil, "true pair allocated: \(String(describing: trueAlloc))")
    // 15 loud singles: 2 (true pair) + 15 = 17 of 18 slots occupied.
    for key in 40...54 {
        ymfSend(
            backend,
            [
                ymfTimed(.programChange(0)),
                ymfTimed(.noteOn(note: UInt8(key), velocity: 127)),
            ])
    }
    _ = ymfRender(backend, seconds: 0.8, rate: 48_000)  // carriers decay silent
    backend.setRegisterRecordingEnabled(true)
    ymfSend(
        backend,
        [
            ymfTimed(.programChange(2)),
            ymfTimed(.noteOn(note: 72, velocity: 127)),
        ])
    let alloc = backend.lastAllocationForTesting()
    #expect(alloc?.partner != nil, "pseudo complete: \(String(describing: alloc))")
    #expect(
        alloc?.outcome.contains(.silentReclaimed) == true,
        "outcome \(String(describing: alloc?.outcome))")
    guard let alloc, let partner = alloc.partner, let trueAlloc, let truePartner = trueAlloc.partner
    else { return }
    let unused = [trueAlloc.slot, truePartner].filter { $0 != alloc.slot && $0 != partner }
    #expect(unused.count == 1, "exactly one true half unused: \(unused) alloc \(alloc)")
    #expect(alloc.evicted.contains(trueAlloc.slot) && alloc.evicted.contains(truePartner))
    if let unusedHalf = unused.first {
        let writes = backend.recordedRegisterWritesWithChipForTesting()
        let mateC0 = UInt16(0xC0 + OPL3RegisterPlan.channelOffset(unusedHalf.channel))
        guard let untieIndex = writes.firstIndex(where: { $0.address == 0x104 }) else {
            Issue.record("no 0x104 untie write in pseudo segment")
            return
        }
        let muteIndex = writes.indices.first {
            writes[$0].chip == unusedHalf.chip && writes[$0].address == mateC0
                && writes[$0].data == 0
        }
        #expect(muteIndex != nil, "unused half C0 closed in segment")
        #expect(
            muteIndex != nil && muteIndex! < untieIndex,
            "C0 close (at \(String(describing: muteIndex))) must precede 0x104 untie (at \(untieIndex))"
        )
        let lastMateC0 = writes.last { $0.chip == unusedHalf.chip && $0.address == mateC0 }
        #expect(
            lastMateC0?.data == 0,
            "unused half routing stays closed: \(String(describing: lastMateC0))")
    }
    _ = ymfRender(backend, seconds: 0.2, rate: 48_000)
    let audio = ymfRender(backend, seconds: 0.4, rate: 48_000)
    #expect(ymfToneAmplitude(audio.l[...], hz: ymfHz(72)) > 0.002, "pseudo master sounds")
    #expect(ymfToneAmplitude(audio.l[...], hz: ymfHz(84)) > 0.002, "pseudo partner sounds")
}
