// SPDX-License-Identifier: GPL-3.0-or-later
// Batch-6 defect-1 evidence: OPL3RegisterPlan.pitch() hardware values
// written through keyOnWrites must sound at the target frequency on a
// real ymfm YMF262 (facade). Zero-crossing count over the settled span.

import CYMFM
import Foundation
import MidiCompat
import MidiEngineCore
import Testing

@testable import MidiBackends

@Test func pitchEndToEndMatchesTargetFrequencies() {
    let chip = cymf262_new(14_318_180)!
    defer { cymf262_free(chip) }
    let rate = Double(cymf262_sample_rate(chip))
    #expect(rate == 49_715)  // 14,318,180 / 288 integer division

    for midiNote in [48.0, 60, 69, 84, 96, 108] {
        cymf262_reset(chip)
        cymf262_write(chip, 0x105, 0x01)  // OPL3 "new" mode, before any 0x1xx write
        cymf262_write(chip, 0xBD, 0x00)
        // Channel 0 pure sine: modulator TL 63 (silent), carrier TL 0,
        // multiple 1, attack 15, sustain 7 / release 7.
        cymf262_write(chip, 0x20, 0x01)
        cymf262_write(chip, 0x23, 0x01)
        cymf262_write(chip, 0x40, 0x3F)
        cymf262_write(chip, 0x43, 0x00)
        cymf262_write(chip, 0x60, 0xF0)
        cymf262_write(chip, 0x63, 0xF0)
        cymf262_write(chip, 0x80, 0x77)
        cymf262_write(chip, 0x83, 0x77)
        cymf262_write(chip, 0xE0, 0x00)
        cymf262_write(chip, 0xE3, 0x00)
        cymf262_write(chip, 0xC0, 0x30)

        let p = OPL3RegisterPlan.pitch(midiNote: midiNote)
        for write in OPL3RegisterPlan.keyOnWrites(channel: 0, block: p.block, fnum: p.fnum) {
            cymf262_write(chip, UInt16(write.address), write.data)
        }

        let totalFrames = Int(rate)
        var left = [Int32](repeating: 0, count: totalFrames)
        var right = [Int32](repeating: 0, count: totalFrames)
        left.withUnsafeMutableBufferPointer { lp in
            right.withUnsafeMutableBufferPointer { rp in
                cymf262_generate(chip, lp.baseAddress, rp.baseAddress, UInt32(totalFrames))
            }
        }
        // Skip the first 0.4 s (attack), count positive zero crossings.
        let skip = Int(rate * 0.4)
        var crossings = 0
        for i in (skip + 1)..<totalFrames where left[i - 1] < 0 && left[i] >= 0 {
            crossings += 1
        }
        let measured = Double(crossings) * rate / Double(totalFrames - skip)
        let target = 440.0 * pow(2.0, (midiNote - 69) / 12)
        #expect(
            abs(measured - target) / target < 0.025,
            "MIDI \(Int(midiNote)): measured \(measured) Hz vs target \(target) Hz")
    }
}

@Test func nativeRateIsUpstreamRounded49716() {
    // Upstream/native emulators use 49,716 (14,318,180 / 288 = 49,715.9);
    // the facade truncates to 49,715, so allow <1 Hz of truncation.
    #expect(YMF262Backend.nativeRate == 49_716)
    let chip = cymf262_new(14_318_180)!
    defer { cymf262_free(chip) }
    let facadeRate = Double(cymf262_sample_rate(chip))
    // Facade truncates 49,715.9… to 49,715; nativeRate rounds like upstream.
    #expect(abs(facadeRate - Double(YMF262Backend.nativeRate)) <= 1.0)
}

// MARK: - Public-backend consumer pitch check

/// Goertzel power at `frequency` over `samples` (no per-sample trig).
private func pbGoertzelPower(_ samples: ArraySlice<Float>, frequency: Double, sampleRate: Double)
    -> Double
{
    let omega = 2.0 * Double.pi * frequency / sampleRate
    let coeff = 2.0 * cos(omega)
    var s1 = 0.0
    var s2 = 0.0
    for sample in samples {
        let s = Double(sample) + coeff * s1 - s2
        s2 = s1
        s1 = s
    }
    return s1 * s1 + s2 * s2 - coeff * s1 * s2
}

@Test func pitchThroughBackendMatchesTargetFrequencies() throws {
    // Same guarantee as the register-level test above, through the
    // public Swift backend consumers use: note-ons on the bundled
    // bank must sound at the target frequency. The fundamental is
    // located by a Goertzel power scan over the settled span, so
    // harmonics of the piano patch cannot skew the measurement the
    // way raw zero-crossings would.
    let sampleRate = 48_000.0
    for midiNote in [48.0, 60, 69, 84, 96, 108] {
        let backend = YMF262Backend()
        try backend.configure(sampleRate: sampleRate)
        #expect(backend.sampleRate == sampleRate)
        backend.reset(port: 0, standard: .gm1)
        let noteOn = [
            TimedBackendEvent(
                sampleOffset: 0, port: 0, channel: 0,
                event: .noteOn(note: UInt8(midiNote), velocity: 100))
        ]
        noteOn.withUnsafeBufferPointer { backend.send($0) }

        // Render 1.2 s in max-size blocks, keeping the left channel.
        var left = [Float]()
        left.reserveCapacity(Int(1.2 * sampleRate))
        var remaining = Int(1.2 * sampleRate)
        while remaining > 0 {
            let frames = min(YMF262Backend.maxBlockFrames, remaining)
            var block = [Float](repeating: 0, count: frames)
            var right = [Float](repeating: 0, count: frames)
            block.withUnsafeMutableBufferPointer { lp in
                right.withUnsafeMutableBufferPointer { rp in
                    backend.render(
                        left: lp.baseAddress!, right: rp.baseAddress!, frameCount: frames)
                }
            }
            left.append(contentsOf: block)
            remaining -= frames
        }

        // Settled span: skip the 0.4 s attack, measure the next 0.6 s.
        let start = Int(0.4 * sampleRate)
        let window = left[start..<(start + Int(0.6 * sampleRate))]
        let target = 440.0 * pow(2.0, (midiNote - 69) / 12)
        // Scan ±5% around the target in 0.25% steps for the peak.
        var bestFrequency = target
        var bestPower = -1.0
        for step in -20...20 {
            let candidate = target * (1.0 + Double(step) * 0.0025)
            let power = pbGoertzelPower(window, frequency: candidate, sampleRate: sampleRate)
            if power > bestPower {
                bestPower = power
                bestFrequency = candidate
            }
        }
        #expect(
            abs(bestFrequency - target) / target < 0.025,
            "MIDI \(Int(midiNote)): measured \(bestFrequency) Hz vs target \(target) Hz")
    }
}
