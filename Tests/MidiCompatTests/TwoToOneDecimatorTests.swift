// SPDX-License-Identifier: GPL-3.0-or-later
// High-quality tier: 96 kHz synth → 48 kHz device. The decimator must pass the
// audible band, suppress the alias band, and always return the frame count the
// device asked for.

import Foundation
import Testing

@testable import MidiBackends

private let inRate = 96_000.0
private let outRate = 48_000.0

/// Feeds `blocks` blocks of `2 * blockFrames` input frames and returns the
/// decimated output for the last block only (the earlier blocks only fill the
/// filter's look-ahead).
private func decimate(
    _ make: (Double) -> Float, blockFrames: Int = 1024, blocks: Int = 6
) -> (samples: [Float], written: Int) {
    let decimator = TwoToOneDecimator(maxInputPerCall: blockFrames * 2)
    var phase = 0
    var last = [Float](repeating: 0, count: blockFrames)
    var written = 0
    for _ in 0..<blocks {
        var input = [Float](repeating: 0, count: blockFrames * 2)
        for i in 0..<input.count {
            input[i] = make(Double(phase + i) / inRate)
        }
        phase += input.count
        var out = [Float](repeating: 0, count: blockFrames)
        written = input.withUnsafeBufferPointer { src in
            out.withUnsafeMutableBufferPointer { dst in
                decimator.process(
                    src.baseAddress!, count: src.count,
                    into: dst.baseAddress!, capacity: blockFrames)
            }
        }
        last = out
    }
    return (last, written)
}

private func peak(_ s: [Float]) -> Float { s.reduce(0) { max($0, abs($1)) } }

@Suite struct TwoToOneDecimatorTests {
    @Test func everyCallReturnsTheRequestedFramesIncludingTheFirst() {
        let decimator = TwoToOneDecimator(maxInputPerCall: 2048)
        var input = [Float](repeating: 0.25, count: 2048)
        var out = [Float](repeating: 0, count: 1024)
        for call in 0..<3 {
            let written = input.withUnsafeBufferPointer { src in
                out.withUnsafeMutableBufferPointer { dst in
                    decimator.process(
                        src.baseAddress!, count: src.count,
                        into: dst.baseAddress!, capacity: 1024)
                }
            }
            #expect(written == 1024, "call \(call) returned \(written) frames")
            input = [Float](repeating: 0.25, count: 2048)
        }
    }

    @Test func dcGainIsUnity() {
        let (samples, _) = decimate { _ in 0.5 }
        // Skip the settling region of the first returned block.
        let settled = Array(samples[64...])
        #expect(abs(Double(peak(settled)) - 0.5) < 1e-3)
        #expect(abs(Double(settled.reduce(0) { $0 + Double($1) } / Double(settled.count)) - 0.5) < 1e-3)
    }

    @Test func audibleBandPassesUnchanged() throws {
        // 1 kHz well inside the passband: amplitude must survive decimation.
        let (samples, _) = decimate { t in Float(0.5 * sin(2 * Double.pi * 1_000 * t)) }
        let settled = Array(samples[128...])
        let got = Double(peak(settled))
        #expect(abs(got - 0.5) / 0.5 < 0.02, "1 kHz peak \(got)")
    }

    @Test func aliasBandIsRejected() throws {
        // 30 kHz at 96 kHz folds to 18 kHz at 48 kHz if the filter leaks.
        let (samples, _) = decimate { t in Float(0.5 * sin(2 * Double.pi * 30_000 * t)) }
        let settled = Array(samples[128...])
        let got = Double(peak(settled))
        #expect(got < 0.5 * 1e-3, "30 kHz leaked at \(got)")
    }

    @Test func stopbandEdgeAboveTheAliasBand() {
        // Between 22.5 and 24 kHz the alias is already ~1 kHz away from any
        // musical content; require at least 20 dB there, not the full 80 dB.
        let (samples, _) = decimate { t in Float(0.5 * sin(2 * Double.pi * 23_000 * t)) }
        let settled = Array(samples[128...])
        let got = Double(peak(settled))
        #expect(got < 0.05, "23 kHz leaked at \(got)")
    }
}
