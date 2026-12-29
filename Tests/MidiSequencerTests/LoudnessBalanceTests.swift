// SPDX-License-Identifier: GPL-3.0-or-later
// Loudness balance plumbing: capture ring + integrated meter.

import Foundation
import Testing

@testable import MidiAudio

@Suite struct LoudnessBalanceTests {
    @Test func captureDrainsInOrderAndDropsOverwrittenFrames() {
        let capture = LoudnessCapture(capacityFrames: 1024)
        var l = [Float](repeating: 0, count: 700)
        var r = [Float](repeating: 0, count: 700)
        for i in 0..<700 { l[i] = Float(i); r[i] = Float(-i) }
        l.withUnsafeBufferPointer { lp in
            r.withUnsafeBufferPointer { rp in
                capture.write(left: lp.baseAddress!, right: rp.baseAddress!, count: 700)
            }
        }
        var out: [Float] = []
        #expect(capture.drain(into: &out) == 700)
        #expect(out[0] == 0 && out[1] == 0)
        #expect(out[2 * 699] == 699 && out[2 * 699 + 1] == -699)
        #expect(capture.drain(into: &out) == 0)

        // Overflow: writing 3× the ring keeps only the newest 1024 frames.
        for _ in 0..<3 {
            l.withUnsafeBufferPointer { lp in
                r.withUnsafeBufferPointer { rp in
                    capture.write(left: lp.baseAddress!, right: rp.baseAddress!, count: 700)
                }
            }
        }
        let frames = capture.drain(into: &out)
        #expect(frames == 1024)
        #expect(capture.totalFrames == 2800)  // 700 once + 3 × 700
    }

    @Test func mixerTrackGainAppliesSixDB() {
        let mixer = ListeningMixer(sampleRate: 48_000, capacity: 8192)
        mixer.set(MixerSnapshot(MixerSettings()))
        _ = mixer.setTrackLoudness(measuredLUFS: -12, targetLUFS: -18)
        mixer.reset()
        var l = [Float](repeating: 0.4, count: 4800)
        var r = [Float](repeating: 0.4, count: 4800)
        l.withUnsafeMutableBufferPointer { lp in
            r.withUnsafeMutableBufferPointer { rp in
                mixer.process(lp.baseAddress!, rp.baseAddress!, 4800)
            }
        }
        print("PROBE trackgain first=\(l[0]) mid=\(l[2400]) last=\(l[4799])")
        #expect(abs(l[4799] - 0.4 * 0.5012) < 0.02)
    }

    @Test func meterRanksLoudnessAndRejectsSilence() throws {
        let rate = 48_000.0
        func measure(_ amplitude: Float, seconds: Double = 4) throws -> Float? {
            let meter = try #require(LoudnessMeter())
            let capture = LoudnessCapture(capacityFrames: 1 << 14)
            let block = 1024
            var phase = 0.0
            var done = 0
            var l = [Float](repeating: 0, count: block)
            var r = [Float](repeating: 0, count: block)
            let total = Int(seconds * rate)
            while done < total {
                for i in 0..<block {
                    let v = Float(sin(2 * Double.pi * 1_000 * (Double(done + i) / rate))) * amplitude
                    l[i] = v
                    r[i] = v
                }
                l.withUnsafeBufferPointer { lp in
                    r.withUnsafeBufferPointer { rp in
                        capture.write(left: lp.baseAddress!, right: rp.baseAddress!, count: block)
                    }
                }
                _ = meter.add(capture)
                done += block
            }
            phase += 0
            return meter.read()
        }
        let loud = try #require(try measure(0.5))
        let quiet = try #require(try measure(0.05))
        #expect(loud > quiet)
        #expect(abs((loud - quiet) - 20) < 1.5)  // 20 dB apart by construction
        #expect(try measure(0) == nil)
    }
}
