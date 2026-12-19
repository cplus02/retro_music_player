// SPDX-License-Identifier: GPL-3.0-or-later
// WP1 smoke: the cymf262 facade drives a real ymfm YMF262 — a 2-operator
// voice sounds and decays, a 4-operator pairing sounds, reset silences.
// Sample-based assertions only (no wall-clock waits).

import CYMFM
import Foundation
import Testing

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
