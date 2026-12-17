// SPDX-License-Identifier: GPL-3.0-or-later
// U05: SpectrumAnalyzer acceptance — sine sweep band movement, silence
// baseline, ballistics attack/release/hold, pause freeze, seek clear,
// hardware ≥1.2 s override + fallback, latency budget.
//
// NOTE on location: the U05 ticket names Tests/MidiSequencerTests, but the
// U01 module split puts SpectrumAnalyzer in MidiPlayerAppKit (UI-layer DSP),
// so this target — which imports the Kit directly — is the correct home.

import Accelerate
import MidiAudio
import MidiCompat
import MidiPlayerAppKit
import Testing

private func sine(frames: Int, freq: Double, rate: Double = 48_000, amp: Float = 1) -> [Float] {
    (0..<frames).map { i in
        amp * sin(2 * Float.pi * Float(freq) * Float(i) / Float(rate))
    }
}

private func peakBand(cells: [Int]) -> Int? {
    let best = cells.enumerated().max(by: { $0.element < $1.element })
    guard let best, best.element > 0 else { return nil }
    return best.offset
}

@Suite struct SpectrumDSPTests {
    @Test func bandEdgesSpan40To12kLog() {
        let edges = SpectrumDSP.bandEdges()
        #expect(edges.count == 17)
        #expect(abs(edges.first! - 40) < 0.001)
        #expect(abs(edges.last! - 12000) < 1)
        let ratio = edges[1] / edges[0]
        for i in 1..<16 {
            #expect(abs(edges[i + 1] / edges[i] - ratio) < 0.0001)
        }
        print("U05 edges=\(edges.map { Int($0) })")
    }

    @Test func sineSweepMovesRight() throws {
        let dft = try vDSP.DiscreteFourierTransform<Float>(
            previous: nil, count: SpectrumDSP.frameSize,
            direction: .forward, transformType: .complexComplex,
            ofType: Float.self
        )
        let window = SpectrumDSP.hannWindow()
        func band(freq: Double) -> Int? {
            let mags = SpectrumDSP.magnitudes(
                frames: sine(frames: 2048, freq: freq), window: window, dft: dft
            )
            let cells = SpectrumDSP.bandPeaks(magnitudes: mags).map {
                SpectrumDSP.cells(db: SpectrumDSP.dbfs(magnitude: $0))
            }
            return peakBand(cells: cells)
        }
        let b100 = band(freq: 100)
        let b1k = band(freq: 1000)
        let b8k = band(freq: 8000)
        print(
            "U05 sweep 100Hz=\(String(describing: b100)) 1kHz=\(String(describing: b1k)) 8kHz=\(String(describing: b8k))"
        )
        #expect(b100 == 2)
        #expect(b1k == 8 || b1k == 9)  // bin straddles the 8/9 edge
        #expect(b8k == 14)
        #expect(b100! < b1k! && b1k! < b8k!)
    }

    @Test func fullScaleSineIsLoud() throws {
        let dft = try vDSP.DiscreteFourierTransform<Float>(
            previous: nil, count: SpectrumDSP.frameSize,
            direction: .forward, transformType: .complexComplex,
            ofType: Float.self
        )
        let mags = SpectrumDSP.magnitudes(
            frames: sine(frames: 2048, freq: 1000), window: SpectrumDSP.hannWindow(),
            dft: dft
        )
        let cells = SpectrumDSP.bandPeaks(magnitudes: mags).map {
            SpectrumDSP.cells(db: SpectrumDSP.dbfs(magnitude: $0))
        }
        #expect(cells.max()! >= 14)  // near full-scale reads near-full cells
    }

    @Test func silenceFloorAndGradient() throws {
        let dft = try vDSP.DiscreteFourierTransform<Float>(
            previous: nil, count: SpectrumDSP.frameSize,
            direction: .forward, transformType: .complexComplex,
            ofType: Float.self
        )
        let window = SpectrumDSP.hannWindow()
        func cells(frames: [Float]) -> [Int] {
            SpectrumDSP.bandPeaks(
                magnitudes: SpectrumDSP.magnitudes(frames: frames, window: window, dft: dft)
            ).map { SpectrumDSP.cells(db: SpectrumDSP.dbfs(magnitude: $0)) }
        }
        // Silence reads all-zero (no noise floor invented).
        #expect(cells(frames: [Float](repeating: 0, count: 2048)).allSatisfy { $0 == 0 })
        // Level gradient at 100 Hz: -50 dB whispers, -6 dB shouts.
        let whisper = cells(frames: sine(frames: 2048, freq: 100, amp: 0.00316))
        #expect(peakBand(cells: whisper) == 2)
        #expect(whisper[2] >= 1 && whisper[2] <= 4)
        let loud = cells(frames: sine(frames: 2048, freq: 100, amp: 0.5))
        #expect(peakBand(cells: loud) == 2)
        #expect(loud[2] >= 13 && loud[2] <= 15)
        // Below-range energy pools at the bottom edge (never vanishes).
        let sub = cells(frames: sine(frames: 2048, freq: 30))
        print("U05 sub-40Hz peak=\(String(describing: peakBand(cells: sub))) cells=\(sub)")
        #expect(peakBand(cells: sub)! <= 1)
        #expect(sub[15] == 0)
    }

    @Test func dbCellMapping() {
        #expect(SpectrumDSP.cells(db: 0) == 16)
        #expect(SpectrumDSP.cells(db: -30) == 8)
        #expect(SpectrumDSP.cells(db: -60) == 0)
        #expect(SpectrumDSP.cells(db: -100) == 0)
        #expect(SpectrumDSP.cells(db: -.infinity) == 0)
    }

    @Test func lowestBandReceives40AndFirstInRangeBinTones() throws {
        let dft = try vDSP.DiscreteFourierTransform<Float>(
            previous: nil, count: SpectrumDSP.frameSize,
            direction: .forward, transformType: .complexComplex,
            ofType: Float.self
        )
        let window = SpectrumDSP.hannWindow()
        func cells(freq: Double) -> [Int] {
            SpectrumDSP.bandPeaks(
                magnitudes: SpectrumDSP.magnitudes(
                    frames: sine(frames: 2048, freq: freq), window: window, dft: dft)
            ).map { SpectrumDSP.cells(db: SpectrumDSP.dbfs(magnitude: $0)) }
        }
        // The nominal 40 Hz floor and the first in-range bin (46.875 Hz)
        // both light band 0 as the peak; the next bin sits in band 1.
        for freq in [40.0, 46.875] {
            let c = cells(freq: freq)
            #expect(c[0] > 0)
            #expect(peakBand(cells: c) == 0)
        }
        let second = cells(freq: 70.3125)
        #expect(second[1] > 0)
        #expect(peakBand(cells: second) == 1)
    }

    @Test func everyBandHasAnInRangeBinAndSilenceStaysDark() throws {
        let dft = try vDSP.DiscreteFourierTransform<Float>(
            previous: nil, count: SpectrumDSP.frameSize,
            direction: .forward, transformType: .complexComplex,
            ofType: Float.self
        )
        let window = SpectrumDSP.hannWindow()
        func cells(frames: [Float]) -> [Int] {
            SpectrumDSP.bandPeaks(
                magnitudes: SpectrumDSP.magnitudes(frames: frames, window: window, dft: dft)
            ).map { SpectrumDSP.cells(db: SpectrumDSP.dbfs(magnitude: $0)) }
        }
        #expect(cells(frames: [Float](repeating: 0, count: 2048)).allSatisfy { $0 == 0 })
        // Every band owns at least one DFT bin center, and a pure tone on
        // that bin peaks in its own band (no dead band like the old 40-57 Hz).
        let edges = SpectrumDSP.bandEdges()
        let binHz = SpectrumDSP.sampleRate / Double(SpectrumDSP.frameSize)
        for band in 0..<SpectrumDSP.bandCount {
            let bin = try #require((1...(SpectrumDSP.frameSize / 2)).first { b in
                let f = Double(b) * binHz
                return f >= edges[band] && f < edges[band + 1]
            })
            let c = cells(frames: sine(frames: 2048, freq: Double(bin) * binHz))
            #expect(c[band] > 0)
            #expect(c[band] == c.max())
        }
    }
}

@Suite struct SpectrumBallisticsTests {
    @Test func attackIsInstantReleaseIs15dB() {
        var ballistics = SpectrumBallistics()
        let loud = [Float](repeating: 0, count: 16)
        ballistics.advance(targetDb: loud, now: 100)
        #expect(ballistics.levels.allSatisfy { $0 == 0 })  // 1 frame to peak
        #expect(ballistics.cells().allSatisfy { $0 == 16 })
        let silent = [Float](repeating: -.infinity, count: 16)
        ballistics.advance(targetDb: silent, now: 101)
        #expect(ballistics.levels.allSatisfy { $0 == -1.5 })
        ballistics.advance(targetDb: silent, now: 102)
        #expect(ballistics.levels.allSatisfy { $0 == -3.0 })
    }

    @Test func peakHoldDwells300msThenFalls() {
        var ballistics = SpectrumBallistics()
        ballistics.advance(targetDb: [Float](repeating: 0, count: 16), now: 100)
        let silent = [Float](repeating: -.infinity, count: 16)
        ballistics.advance(targetDb: silent, now: 100.2)  // within dwell
        #expect(ballistics.holds.allSatisfy { $0 == 0 })
        ballistics.advance(targetDb: silent, now: 100.31)  // past dwell
        #expect(ballistics.holds.allSatisfy { $0 == -1.5 })
    }

    @Test func resetClears() {
        var ballistics = SpectrumBallistics()
        ballistics.advance(targetDb: [Float](repeating: 0, count: 16), now: 100)
        ballistics.reset()
        #expect(ballistics.cells().allSatisfy { $0 == 0 })
        #expect(ballistics.peakCells().allSatisfy { $0 == 0 })
    }
}

@Suite struct SpectrumAnalyzerControlTests {
    @Test @MainActor func pauseFreezesFrame() {
        let analyzer = SpectrumAnalyzer()
        let tap = RealtimePCMTap()
        let tone = sine(frames: 2048, freq: 1000)
        tone.withUnsafeBufferPointer { bp in
            tap.writeMono(left: bp.baseAddress!, right: bp.baseAddress!, count: 2048)
        }
        analyzer.attach(tap: tap)
        analyzer.freeze()  // stop the live timer; manual steps below
        analyzer.analyzeOnce(now: 1000)
        let live = analyzer.frame
        #expect(live.cells.max()! > 0)
        analyzer.freeze()
        #expect(!analyzer.isRunning)
        #expect(analyzer.frame == live)
    }

    @Test @MainActor func stopReturnsToBaseline() {
        let analyzer = SpectrumAnalyzer()
        let tap = RealtimePCMTap()
        let tone = sine(frames: 2048, freq: 1000)
        tone.withUnsafeBufferPointer { bp in
            tap.writeMono(left: bp.baseAddress!, right: bp.baseAddress!, count: 2048)
        }
        analyzer.attach(tap: tap)
        analyzer.freeze()  // stop the live timer; manual steps below
        analyzer.analyzeOnce(now: 1000)
        #expect(analyzer.frame.cells.max()! > 0)
        analyzer.toBaseline()
        #expect(analyzer.frame == .baseline)
        #expect(!analyzer.isRunning)
    }

    @Test @MainActor func seekClearsResidue() {
        let analyzer = SpectrumAnalyzer()
        let tap = RealtimePCMTap()
        let tone = sine(frames: 2048, freq: 1000)
        tone.withUnsafeBufferPointer { bp in
            tap.writeMono(left: bp.baseAddress!, right: bp.baseAddress!, count: 2048)
        }
        analyzer.attach(tap: tap)
        analyzer.freeze()  // stop the live timer; manual steps below
        analyzer.analyzeOnce(now: 1000)
        #expect(analyzer.frame.cells.max()! > 0)
        analyzer.clearTransient()
        let silence = [Float](repeating: 0, count: 2048)
        silence.withUnsafeBufferPointer { bp in
            tap.writeMono(left: bp.baseAddress!, right: bp.baseAddress!, count: 2048)
        }
        analyzer.analyzeOnce(now: 1001)
        // Cleared: immediate zeros, not a 40-step release tail.
        #expect(analyzer.frame.cells.allSatisfy { $0 == 0 })
    }

    @Test @MainActor func hardwareOverrideHoldsAndFallsBack() {
        let analyzer = SpectrumAnalyzer()
        let tap = RealtimePCMTap()
        analyzer.attach(tap: tap)
        analyzer.freeze()  // manual clock from here (no live-timer race)
        var matrix = DotMatrix16()
        matrix.set(x: 0, y: 0)
        analyzer.showHardware(matrix, now: 1000)
        #expect(analyzer.frame.hardware == matrix)
        analyzer.analyzeOnce(now: 1000.5)  // inside dwell: still override
        #expect(analyzer.frame.hardware == matrix)
        var matrix2 = DotMatrix16()
        matrix2.set(x: 15, y: 15)
        analyzer.showHardware(matrix2, now: 1000.5)  // replace + extend
        analyzer.analyzeOnce(now: 1000.5 + hardwareDotDwellSeconds - 0.01)
        #expect(analyzer.frame.hardware == matrix2)
        analyzer.analyzeOnce(now: 1000.5 + hardwareDotDwellSeconds + 0.01)
        #expect(analyzer.frame.hardware == nil)  // expired: back to spectrum
        #expect(analyzer.frame.cells.allSatisfy { $0 == 0 })  // silent tap
    }

    @Test func latencyBudget() {
        // 2048-window @48 kHz + one poll interval must stay ≤ 80 ms.
        let window = Double(SpectrumDSP.frameSize) / SpectrumDSP.sampleRate
        #expect(window + SpectrumAnalyzer.fullInterval <= 0.080)
        print("U05 latency window=\(window)s interval=\(SpectrumAnalyzer.fullInterval)s")
    }
}
