// SPDX-License-Identifier: GPL-3.0-or-later
// WP1 smoke: the cymf262 facade drives a real ymfm YMF262 — a 2-operator
// voice sounds and decays, a 4-operator pairing sounds, reset silences.
// Sample-based assertions only (no wall-clock waits).

import CYMFM
import Foundation
import MidiCompat
import MidiEngineCore
import Testing

@testable import MidiBackends

private func writeVoice(
    _ chip: OpaquePointer, fourOperator: Bool, baseOps: [UInt8]
) {
    // Operator register offsets for the voice's operators (0x20/40/60/80/E0 banks).
    for op in baseOps {
        cymf262_write(chip, UInt16(0x20 + op), 0x01)  // multiple 1
        cymf262_write(chip, UInt16(0x40 + op), op == baseOps.last ? 0x10 : 0x00)  // TL
        cymf262_write(chip, UInt16(0x60 + op), 0xF8)  // AR 15, DR 8
        cymf262_write(chip, UInt16(0x80 + op), 0xF8)  // SL 15 (silent sustain), RR 8
        cymf262_write(chip, UInt16(0xE0 + op), 0x00)  // sine
    }
    // Channel 0: CHA|CHB outputs, feedback 0, FM algorithm.
    cymf262_write(chip, 0xC0, 0x30)
    if fourOperator {
        // Pairing partner channel 3 gets the same output routing.
        cymf262_write(chip, 0xC3, 0x30)
    }
    // F-number: block 4, fnum 0x200.
    cymf262_write(chip, 0xA0, 0x00)
    cymf262_write(chip, 0xB0, 0x20 | (4 << 2) | 0x02)
    if fourOperator {
        // The paired channel is keyed too: ymfm's 4-op path stays silent
        // with only channel 0 keyed at carrier-last TL (verified in the
        // C++ harness; both-keyed sounds under either TL scheme).
        cymf262_write(chip, 0xA3, 0x00)
        cymf262_write(chip, 0xB3, 0x20 | (4 << 2) | 0x02)
    }
}

private func renderSeconds(
    _ chip: OpaquePointer, seconds: Double
) -> (left: [Int32], right: [Int32], rate: Int) {
    let rate = Int(cymf262_sample_rate(chip))
    let frames = Int(Double(rate) * seconds)
    var left = [Int32](repeating: 0, count: frames)
    var right = [Int32](repeating: 0, count: frames)
    left.withUnsafeMutableBufferPointer { lp in
        right.withUnsafeMutableBufferPointer { rp in
            cymf262_generate(chip, lp.baseAddress, rp.baseAddress, UInt32(frames))
        }
    }
    return (left, right, rate)
}

private func rms(_ samples: ArraySlice<Int32>) -> Double {
    guard !samples.isEmpty else { return 0 }
    let sum = samples.reduce(0.0) { $0 + Double($1) * Double($1) }
    return (sum / Double(samples.count)).squareRoot()
}

@Test func ymf262TwoOperatorVoiceSoundsAndDecays() {
    let chip = cymf262_new(14_318_180)!
    defer { cymf262_free(chip) }
    #expect(cymf262_sample_rate(chip) == 14_318_180 / 288)
    cymf262_reset(chip)
    cymf262_write(chip, 0x105, 0x01)  // OPL3 "new" mode
    cymf262_write(chip, 0x104, 0x00)  // no 4-operator pairings
    cymf262_write(chip, 0xBD, 0x00)  // rhythm off
    writeVoice(chip, fourOperator: false, baseOps: [0, 3])

    let (left, right, rate) = renderSeconds(chip, seconds: 0.2)
    #expect(left.allSatisfy { $0 != Int32.max && $0 != Int32.min })
    #expect(right.allSatisfy { $0 != Int32.max && $0 != Int32.min })
    let wholeRMS = rms(left[...])
    #expect(wholeRMS > 0)
    let window = rate / 20  // 50 ms
    let firstRMS = rms(left[left.startIndex..<left.startIndex + window])
    let lastRMS = rms(left[left.index(left.endIndex, offsetBy: -window)..<left.endIndex])
    #expect(firstRMS > lastRMS)

    cymf262_reset(chip)
    let (silent, _, _) = renderSeconds(chip, seconds: 0.05)
    #expect(silent.allSatisfy { $0 == 0 })
}

@Test func ymf262FourOperatorPairingSounds() {
    let chip = cymf262_new(14_318_180)!
    defer { cymf262_free(chip) }
    cymf262_reset(chip)
    cymf262_write(chip, 0x105, 0x01)
    cymf262_write(chip, 0x104, 0x01)  // channel 0 four-operator mode (pair 0+3)
    cymf262_write(chip, 0xBD, 0x00)
    writeVoice(chip, fourOperator: true, baseOps: [0, 3, 8, 11])

    let (left, _, _) = renderSeconds(chip, seconds: 0.2)
    #expect(rms(left[...]) > 0)
}
// MARK: - cymf262_silent_mask (read-only carrier snapshot)

private func silentBit(_ chip: OpaquePointer, _ channel: Int) -> Bool {
    cymf262_silent_mask(chip) & (UInt32(1) << UInt32(channel)) != 0
}

/// Hold each operator's envelope at its sustain level (EG-type bit in
/// 0x20) and set per-operator sustain levels, before any render.
private func tuneSilentVoice(
    _ chip: OpaquePointer, ops: [UInt8], sustainLevels: [UInt8], releaseRate: UInt8 = 0
) {
    for (op, level) in zip(ops, sustainLevels) {
        cymf262_write(chip, UInt16(0x20 + op), 0x21)
        cymf262_write(chip, UInt16(0x80 + op), (level << 4) | releaseRate)
    }
}

@Test func ymf262SilentMaskGateBeforeGenerateAndAfterReset() {
    let chip = cymf262_new(14_318_180)!
    defer { cymf262_free(chip) }
    cymf262_reset(chip)
    cymf262_write(chip, 0x105, 0x01)
    cymf262_write(chip, 0x104, 0x00)
    cymf262_write(chip, 0xBD, 0x00)
    writeVoice(chip, fourOperator: false, baseOps: [0, 3])
    tuneSilentVoice(chip, ops: [0, 3], sustainLevels: [15, 15])
    // Caches are uninitialised until the first generated frame.
    #expect(cymf262_silent_mask(chip) == 0)
    _ = renderSeconds(chip, seconds: 0)
    #expect(cymf262_silent_mask(chip) == 0)
    _ = renderSeconds(chip, seconds: 0.3)
    #expect(silentBit(chip, 0))
    cymf262_reset(chip)
    #expect(cymf262_silent_mask(chip) == 0)
}

@Test func ymf262SilentMaskCarrierOnlyTwoOperator() {
    do {
        let chip = cymf262_new(14_318_180)!
        defer { cymf262_free(chip) }
        cymf262_reset(chip)
        cymf262_write(chip, 0x105, 0x01)
        cymf262_write(chip, 0x104, 0x00)
        cymf262_write(chip, 0xBD, 0x00)
        writeVoice(chip, fourOperator: false, baseOps: [0, 3])
        // FM algorithm: loud modulator, silent carrier -> silent.
        tuneSilentVoice(chip, ops: [0, 3], sustainLevels: [0, 15])
        _ = renderSeconds(chip, seconds: 0.3)
        #expect(silentBit(chip, 0))
    }
    do {
        let chip = cymf262_new(14_318_180)!
        defer { cymf262_free(chip) }
        cymf262_reset(chip)
        cymf262_write(chip, 0x105, 0x01)
        cymf262_write(chip, 0x104, 0x00)
        cymf262_write(chip, 0xBD, 0x00)
        writeVoice(chip, fourOperator: false, baseOps: [0, 3])
        // Silent modulator, loud carrier -> not silent.
        tuneSilentVoice(chip, ops: [0, 3], sustainLevels: [15, 0])
        _ = renderSeconds(chip, seconds: 0.3)
        #expect(!silentBit(chip, 0))
    }
}

@Test func ymf262SilentMaskReleasePendingKeyAndPendingCache() {
    let chip = cymf262_new(14_318_180)!
    defer { cymf262_free(chip) }
    cymf262_reset(chip)
    cymf262_write(chip, 0x105, 0x01)
    cymf262_write(chip, 0x104, 0x00)
    cymf262_write(chip, 0xBD, 0x00)
    writeVoice(chip, fourOperator: false, baseOps: [0, 3])
    tuneSilentVoice(chip, ops: [0, 3], sustainLevels: [0, 0], releaseRate: 15)
    _ = renderSeconds(chip, seconds: 0.05)
    #expect(!silentBit(chip, 0))
    // Key-off written but not yet clocked: still pending.
    cymf262_write(chip, 0xB0, 0x12)
    #expect(!silentBit(chip, 0))
    _ = renderSeconds(chip, seconds: 0.5)
    #expect(silentBit(chip, 0))
    // Carrier TL changed but cache not yet re-prepared: pending.
    cymf262_write(chip, 0x43, 0x20)
    #expect(!silentBit(chip, 0))
    _ = renderSeconds(chip, seconds: 0.01)
    #expect(silentBit(chip, 0))
}

@Test func ymf262SilentMaskFourOperatorTopologyPendingAndSettled() {
    let chip = cymf262_new(14_318_180)!
    defer { cymf262_free(chip) }
    cymf262_reset(chip)
    cymf262_write(chip, 0x105, 0x01)
    cymf262_write(chip, 0x104, 0x00)
    cymf262_write(chip, 0xBD, 0x00)
    writeVoice(chip, fourOperator: true, baseOps: [0, 3, 8, 11])
    tuneSilentVoice(chip, ops: [0, 3, 8, 11], sustainLevels: [15, 15, 15, 15])
    _ = renderSeconds(chip, seconds: 0.3)
    #expect(silentBit(chip, 0))
    #expect(silentBit(chip, 3))
    // 4op requested but not yet clocked into an assignment: both out.
    cymf262_write(chip, 0x104, 0x01)
    #expect(!silentBit(chip, 0))
    #expect(!silentBit(chip, 3))
    _ = renderSeconds(chip, seconds: 0.3)
    #expect(silentBit(chip, 0))
    #expect(silentBit(chip, 3))
    // Back to 2op: pending again, then settled as independent halves.
    cymf262_write(chip, 0x104, 0x00)
    #expect(!silentBit(chip, 0))
    #expect(!silentBit(chip, 3))
    _ = renderSeconds(chip, seconds: 0.3)
    #expect(silentBit(chip, 0))
    #expect(silentBit(chip, 3))
}

@Test func ymf262SilentMaskFourOperatorCarrierOnly() {
    do {
        let chip = cymf262_new(14_318_180)!
        defer { cymf262_free(chip) }
        cymf262_reset(chip)
        cymf262_write(chip, 0x105, 0x01)
        cymf262_write(chip, 0x104, 0x01)
        cymf262_write(chip, 0xBD, 0x00)
        writeVoice(chip, fourOperator: true, baseOps: [0, 3, 8, 11])
        // Algorithm 8 carrier is op4 only: loud carrier -> not silent.
        tuneSilentVoice(chip, ops: [0, 3, 8, 11], sustainLevels: [15, 15, 15, 0])
        _ = renderSeconds(chip, seconds: 0.3)
        #expect(!silentBit(chip, 0))
        #expect(!silentBit(chip, 3))
    }
    do {
        let chip = cymf262_new(14_318_180)!
        defer { cymf262_free(chip) }
        cymf262_reset(chip)
        cymf262_write(chip, 0x105, 0x01)
        cymf262_write(chip, 0x104, 0x01)
        cymf262_write(chip, 0xBD, 0x00)
        writeVoice(chip, fourOperator: true, baseOps: [0, 3, 8, 11])
        // Loud modulators, silent carrier -> both pair bits set.
        tuneSilentVoice(chip, ops: [0, 3, 8, 11], sustainLevels: [0, 0, 0, 15])
        _ = renderSeconds(chip, seconds: 0.3)
        #expect(silentBit(chip, 0))
        #expect(silentBit(chip, 3))
    }
}

@Test func ymf262SilentMaskRhythmExcludesOnlyChannels6To8() {
    let chip = cymf262_new(14_318_180)!
    defer { cymf262_free(chip) }
    cymf262_reset(chip)
    cymf262_write(chip, 0x105, 0x01)
    cymf262_write(chip, 0x104, 0x00)
    cymf262_write(chip, 0xBD, 0x00)
    for (choffs, ops) in [
        (UInt16(6), [UInt16(0x10), 0x13]), (UInt16(0x106), [UInt16(0x110), 0x113]),
    ] {
        for op in ops {
            cymf262_write(chip, 0x20 + op, 0x21)
            cymf262_write(chip, 0x40 + op, 0x00)
            cymf262_write(chip, 0x60 + op, 0xF8)
            cymf262_write(chip, 0x80 + op, 0xF0)
            cymf262_write(chip, 0xE0 + op, 0x00)
        }
        cymf262_write(chip, 0xC0 + choffs, 0x30)
        cymf262_write(chip, 0xA0 + choffs, 0x00)
        cymf262_write(chip, 0xB0 + choffs, 0x32)
    }
    _ = renderSeconds(chip, seconds: 0.3)
    #expect(silentBit(chip, 6))
    #expect(silentBit(chip, 15))
    cymf262_write(chip, 0xBD, 0x20)
    #expect(!silentBit(chip, 6))
    #expect(silentBit(chip, 15))
    cymf262_write(chip, 0xBD, 0x00)
    #expect(silentBit(chip, 6))
}

// MARK: - Public-backend consumer smoke

/// The register-level tests above drive the chip facade directly; the
/// tests below exercise the same guarantees through the public Swift
/// backend surface (configure/reset/send/render) consumers use.
private func pbMakeConfiguredBackend() throws -> YMF262Backend {
    let backend = YMF262Backend()
    try backend.configure(sampleRate: 48_000)
    backend.reset(port: 0, standard: .gm1)
    return backend
}

private func pbSend(
    _ backend: YMF262Backend, channel: UInt8 = 0, events: [BackendEvent]
) {
    let timed = events.map {
        TimedBackendEvent(sampleOffset: 0, port: 0, channel: channel, event: $0)
    }
    timed.withUnsafeBufferPointer { backend.send($0) }
}

/// Renders `seconds` in max-size blocks and returns the mixed output
/// (left + right averaged per frame) for RMS checks.
private func pbRenderMixed(_ backend: YMF262Backend, seconds: Double) -> [Float] {
    let total = Int(seconds * 48_000)
    var mixed = [Float](repeating: 0, count: total)
    var done = 0
    while done < total {
        let frames = min(YMF262Backend.maxBlockFrames, total - done)
        var left = [Float](repeating: 0, count: frames)
        var right = [Float](repeating: 0, count: frames)
        left.withUnsafeMutableBufferPointer { lp in
            right.withUnsafeMutableBufferPointer { rp in
                backend.render(left: lp.baseAddress!, right: rp.baseAddress!, frameCount: frames)
            }
        }
        for i in 0..<frames {
            mixed[done + i] = (left[i] + right[i]) / 2
        }
        done += frames
    }
    return mixed
}

private func pbRMS(_ samples: ArraySlice<Float>) -> Double {
    guard !samples.isEmpty else { return 0 }
    let sum = samples.reduce(0.0) { $0 + Double($1) * Double($1) }
    return (sum / Double(samples.count)).squareRoot()
}

private func pbTailRMS(_ samples: [Float], windowSeconds: Double) -> Double {
    let window = min(samples.count, max(1, Int(windowSeconds * 48_000)))
    return pbRMS(samples[samples.index(samples.endIndex, offsetBy: -window)..<samples.endIndex])
}

@Test func ymf262NoteOnSoundsAndResetSilences() throws {
    let backend = try pbMakeConfiguredBackend()
    pbSend(backend, events: [.noteOn(note: 69, velocity: 100)])
    let sounding = pbRenderMixed(backend, seconds: 0.3)
    #expect(sounding.allSatisfy { $0.isFinite })
    #expect(pbRMS(sounding[...]) > 0)

    backend.reset(port: 0, standard: .gm1)
    let afterReset = pbRenderMixed(backend, seconds: 0.6)
    #expect(pbTailRMS(afterReset, windowSeconds: 0.1) < 0.001)
}

@Test func ymf262AllSoundOffSilencesAfterRelease() throws {
    let backend = try pbMakeConfiguredBackend()
    pbSend(backend, events: [.noteOn(note: 69, velocity: 100)])
    let sounding = pbRenderMixed(backend, seconds: 0.3)
    let soundingRMS = pbRMS(sounding[...])
    #expect(soundingRMS > 0)

    backend.allSoundOff(port: 0)
    let afterOff = pbRenderMixed(backend, seconds: 1.0)
    // The release tail may ring briefly, but must die away: the last
    // 100 ms is near-silent both absolutely and relative to sounding.
    let tail = pbTailRMS(afterOff, windowSeconds: 0.1)
    #expect(tail < 0.01)
    #expect(tail < soundingRMS * 0.05)
}

@Test func ymf262UnconfiguredRenderIsSilent() {
    let backend = YMF262Backend()
    pbSend(backend, events: [.noteOn(note: 69, velocity: 100)])
    let out = pbRenderMixed(backend, seconds: 0.05)
    #expect(out.allSatisfy { $0 == 0 })
}

@Test func ymf262DrumChannelSounds() throws {
    let backend = try pbMakeConfiguredBackend()
    // Channel 9 is the drum channel by default; key 36 is the
    // Electric Bass Drum in the bundled bank.
    pbSend(backend, channel: 9, events: [.noteOn(note: 36, velocity: 120)])
    let out = pbRenderMixed(backend, seconds: 0.3)
    #expect(pbRMS(out[...]) > 0)
}

@Test func ymf262IdleBackendReportsNoDroppedVoices() throws {
    let backend = try pbMakeConfiguredBackend()
    #expect(backend.consumeDroppedVoiceCount() == 0)
}
