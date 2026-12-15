// SPDX-License-Identifier: GPL-3.0-or-later
// U05: realtime spectrum analysis (design p.8) — 2048 frames @48 kHz from the
// post-gain PCM tap → Hann → vDSP FFT → 16 log bands (40 Hz–12 kHz) → dBFS →
// 0...16 cells, with attack/release ballistics + 300 ms peak hold + hardware
// dot-matrix ≥1.2 s override. Pure DSP/ballistics (unit-tested); the timer +
// tap glue honors drop-old-frames and the ≤80 ms latency budget.

import MidiEngineKit
import Accelerate
import Foundation
import MidiAudio
import Synchronization

// MARK: - Pure DSP (deterministic; SpectrumAnalyzerTests drives this)

/// Window + FFT + log-band + dB mapping. No state, no clock, no I/O.
public enum SpectrumDSP {
    public static let frameSize = 2048
    public static let bandCount = 16
    public static let sampleRate = 48_000.0
    public static let lowFreq = 40.0
    public static let highFreq = 12_000.0
    public static let floorDB: Float = -60
    public static let cellsPerBand = 16
    /// Full-scale sine peak under a Hann window (coherent gain 1/2).
    public static let fullScalePeak = Float(frameSize) / 4

    /// 17 log-spaced band edges (Hz), index 0...16.
    public static func bandEdges() -> [Double] {
        (0...bandCount).map { lowFreq * pow(highFreq / lowFreq, Double($0) / Double(bandCount)) }
    }

    /// Hann window (denormalized, full length).
    public static func hannWindow() -> [Float] {
        vDSP.window(
            ofType: Float.self, usingSequence: .hanningDenormalized,
            count: frameSize, isHalfWindow: false
        )
    }

    /// Magnitudes for bins 0...frameSize/2 of windowed frames.
    public static func magnitudes(
        frames: [Float], window: [Float], dft: vDSP.DiscreteFourierTransform<Float>
    ) -> [Float] {
        precondition(frames.count == frameSize && window.count == frameSize)
        let windowed = vDSP.multiply(frames, window)
        var outR = [Float](repeating: 0, count: frameSize)
        var outI = [Float](repeating: 0, count: frameSize)
        let zeros = [Float](repeating: 0, count: frameSize)
        dft.transform(
            inputReal: windowed, inputImaginary: zeros,
            outputReal: &outR, outputImaginary: &outI
        )
        var mags = [Float](repeating: 0, count: frameSize / 2 + 1)
        outR.withUnsafeMutableBufferPointer { rp in
            outI.withUnsafeMutableBufferPointer { ip in
                var split = DSPSplitComplex(realp: rp.baseAddress!, imagp: ip.baseAddress!)
                mags.withUnsafeMutableBufferPointer { mp in
                    vDSP_zvabs(&split, 1, mp.baseAddress!, 1, vDSP_Length(frameSize / 2 + 1))
                }
            }
        }
        return mags
    }

    /// Peak magnitude per band (bin centers rule; out-of-range bins ignored).
    public static func bandPeaks(magnitudes: [Float]) -> [Float] {
        let edges = bandEdges()
        let binHz = sampleRate / Double(frameSize)
        var peaks = [Float](repeating: 0, count: bandCount)
        for (bin, mag) in magnitudes.enumerated() {
            let freq = (Double(bin) + 0.5) * binHz
            for band in 0..<bandCount {
                if freq >= edges[band], freq < edges[band + 1] {
                    peaks[band] = max(peaks[band], mag)
                    break
                }
            }
        }
        return peaks
    }

    public static func dbfs(magnitude: Float) -> Float {
        guard magnitude > 0 else { return -.infinity }
        return 20 * log10(magnitude / fullScalePeak)
    }

    /// dBFS (-60...0) → 0...16 cells.
    public static func cells(db: Float) -> Int {
        cells(db: db, floorDB: floorDB)
    }

    /// dBFS (`floorDB`...0) → 0...16 cells (the MIDI part meter uses a
    /// tighter -48 dB floor than the audio spectrum).
    public static func cells(db: Float, floorDB: Float) -> Int {
        if db <= floorDB { return 0 }
        if db >= 0 { return cellsPerBand }
        return Int(((db - floorDB) / -floorDB * Float(cellsPerBand)).rounded())
    }
}

// MARK: - Ballistics (pure value machine; injected clock for tests)

/// Per-band attack/release + 300 ms peak hold (all in dB; quantized on read).
public struct SpectrumBallistics: Sendable {
    /// dB release per analysis frame (~1.5 dB, spec-literal per call).
    public static let releasePerFrame: Float = 1.5
    /// Peak-hold dwell before falling.
    public static let holdSeconds = 0.3

    public var levels: [Float]
    public var holds: [Float]
    public var holdUntil: [Double]
    /// dB that maps to 0 cells (spectrum -60; MIDI part meter -48).
    public let floorDB: Float

    public init(floorDB: Float = SpectrumDSP.floorDB) {
        self.floorDB = floorDB
        levels = [Float](repeating: -.infinity, count: SpectrumDSP.bandCount)
        holds = [Float](repeating: -.infinity, count: SpectrumDSP.bandCount)
        holdUntil = [Double](repeating: 0, count: SpectrumDSP.bandCount)
    }

    public mutating func reset() {
        self = SpectrumBallistics(floorDB: floorDB)
    }

    /// Advances one analysis frame toward per-band target dB at `now`.
    public mutating func advance(targetDb: [Float], now: Double) {
        precondition(targetDb.count == SpectrumDSP.bandCount)
        for band in 0..<SpectrumDSP.bandCount {
            let target = targetDb[band]
            // Attack: 1 frame to peak; release: 1.5 dB per frame.
            if target >= levels[band] {
                levels[band] = target
            } else {
                levels[band] = max(target, levels[band] - Self.releasePerFrame)
            }
            // Peak hold: capture + dwell 300 ms, then fall at release rate.
            if target >= holds[band] {
                holds[band] = target
                holdUntil[band] = now + Self.holdSeconds
            } else if now >= holdUntil[band] {
                holds[band] = max(target, holds[band] - Self.releasePerFrame)
            }
        }
    }

    public func cells() -> [Int] {
        levels.map { SpectrumDSP.cells(db: $0, floorDB: floorDB) }
    }

    public func peakCells() -> [Int] {
        holds.map { SpectrumDSP.cells(db: $0, floorDB: floorDB) }
    }
}

// MARK: - Analyzer (background timer + tap glue; MainActor publish)

/// Frame published to DotMatrixView (value snapshot; never shared storage).
public struct SpectrumFrame: Sendable, Equatable {
    /// 16 quantized bar levels (0...16).
    public var cells: [Int]
    /// 16 quantized hold dots (0...16).
    public var peaks: [Int]
    /// Hardware override frame (nil = spectrum).
    public var hardware: DotMatrix16?
    /// 16 MIDI part (channel 1–16) level bars (0...16) for the SC-88 style
    /// part-meter matrix.
    public var partCells: [Int]
    /// 16 MIDI part peak-hold dots (0...16).
    public var partPeaks: [Int]

    public init(
        cells: [Int] = [Int](repeating: 0, count: 16),
        peaks: [Int] = [Int](repeating: 0, count: 16),
        hardware: DotMatrix16? = nil,
        partCells: [Int] = [Int](repeating: 0, count: 16),
        partPeaks: [Int] = [Int](repeating: 0, count: 16)
    ) {
        self.cells = cells
        self.peaks = peaks
        self.hardware = hardware
        self.partCells = partCells
        self.partPeaks = partPeaks
    }

    public static let baseline = SpectrumFrame()
}

/// Hardware override dwell (design p.7: ≥1.2 s, replaceable, smooth return).
public let hardwareDotDwellSeconds = 1.2

/// Cross-queue analyzer state (Mutex-serialized; Sendable throughout).
private struct AnalyzerState: Sendable {
    var ballistics = SpectrumBallistics()
    /// MIDI part (channel) meters: same ballistics, tighter -48 dB floor.
    var partBallistics = SpectrumBallistics(floorDB: ChannelPartMeter.floorDB)
    var partTargets = [Float](repeating: -.infinity, count: SpectrumDSP.bandCount)
    /// Paused: the last frame (spectrum AND part meters) is held as is.
    var frozen = false
    var hardware: DotMatrix16?
    var hardwareUntil: Double = 0
    var running = false
    var reducedMotion = false
}

/// Shared handle so the timer closure can borrow the Mutex without
/// consuming it (Mutex is noncopyable; the box is a plain reference).
private final class SharedState: Sendable {
    let mutex = Mutex<AnalyzerState>(AnalyzerState())
}

/// FFT setup cache. One instance per execution context (the timer closure
/// owns one, the MainActor test path owns one) — never shared, never locked.
private final class DFTBox: @unchecked Sendable {
    var dft: vDSP.DiscreteFourierTransform<Float>?
    var window: [Float] = []

    func magnitudes(frames: [Float]) -> [Float] {
        if dft == nil {
            window = SpectrumDSP.hannWindow()
            dft = try? vDSP.DiscreteFourierTransform<Float>(
                previous: nil, count: SpectrumDSP.frameSize,
                direction: .forward, transformType: .complexComplex,
                ofType: Float.self
            )
        }
        guard let dft else {
            return [Float](repeating: 0, count: SpectrumDSP.frameSize / 2 + 1)
        }
        return SpectrumDSP.magnitudes(frames: frames, window: window, dft: dft)
    }
}

@MainActor
@Observable
public final class SpectrumAnalyzer {
    /// 60 fps analysis cadence (33.3 ms under reduce-motion).
    nonisolated public static let fullInterval = 1.0 / 60
    nonisolated public static let reducedInterval = 1.0 / 30

    /// Latest published frame (DotMatrixView's only subscription).
    public private(set) var frame = SpectrumFrame.baseline

    private let shared = SharedState()
    private let queue = DispatchQueue(
        label: "midi-player.spectrum", qos: .userInteractive
    )
    private var timer: DispatchSourceTimer?
    private var tap: RealtimePCMTap?
    /// FFT setup for the MainActor path (analyzeOnce; the timer owns its own).
    private let mainBox = DFTBox()
    /// False while no window shows the spectrum: the analysis timer stays off.
    @ObservationIgnored private var displayActive = true
    /// Display-clock mode: timer frames wait for `flushPendingFrame()`.
    @ObservationIgnored private var defersTimerFrames = false
    @ObservationIgnored private var pendingFrame: SpectrumFrame?
    public init() {}
    // MARK: Control (called by the ViewModel from state changes)

    /// Attaches the post-gain PCM tap (idempotent; starts analysis).
    public func attach(tap: RealtimePCMTap) {
        self.tap = tap
        setRunning(true)
    }

    public func detach() {
        setRunning(false)
        tap = nil
    }

    /// Playing/resumed: (re)start the analysis loop.
    public func setRunning(_ running: Bool) {
        shared.mutex.withLock {
            $0.running = running
            if running { $0.frozen = false }
        }
        if running {
            startTimer()
        } else {
            stopTimer()
        }
    }

    public var isRunning: Bool { shared.mutex.withLock { $0.running } }

    /// No visible window: stop analysing (the running state is kept, so the
    /// timer comes back when a window shows again).
    func setDisplayActive(_ active: Bool) {
        guard active != displayActive else { return }
        displayActive = active
        if active {
            if isRunning { startTimer() }
        } else {
            stopTimer()
            pendingFrame = nil
        }
    }

    /// Display-clock mode on/off; turning it off publishes what is waiting.
    func setDeferredPublishing(_ deferred: Bool) {
        defersTimerFrames = deferred
        if !deferred { flushPendingFrame() }
    }

    /// Display-clock tick: publish the newest analysed frame, if any.
    func flushPendingFrame() {
        guard let frame = pendingFrame else { return }
        publish(frame)
    }

    /// Pause: freeze the last published frame (no decay, no zeroing).
    public func freeze() {
        setRunning(false)
        shared.mutex.withLock { $0.frozen = true }
    }

    /// Stop/switch/end: back to the baseline flatline.
    public func toBaseline() {
        shared.mutex.withLock {
            $0.ballistics.reset()
            $0.partBallistics.reset()
            $0.partTargets = [Float](repeating: -.infinity, count: SpectrumDSP.bandCount)
            $0.frozen = false
            $0.hardware = nil
            $0.hardwareUntil = 0
        }
        setRunning(false)
        publish(.baseline)
    }

    /// Seek: drop ballistics residue; analysis continues on fresh audio.
    public func clearTransient() {
        shared.mutex.withLock {
            $0.ballistics.reset()
            $0.partBallistics.reset()
            $0.partTargets = [Float](repeating: -.infinity, count: SpectrumDSP.bandCount)
            $0.hardware = nil
            $0.hardwareUntil = 0
        }
    }

    /// Hardware dot-matrix arrival: immediate override (≥1.2 s dwell;
    /// newer frames replace; expiry falls back to spectrum seamlessly).
    public func showHardware(_ matrix: DotMatrix16, now: Double? = nil) {
        let at = now ?? Date().timeIntervalSinceReferenceDate
        shared.mutex.withLock {
            $0.hardware = matrix
            $0.hardwareUntil = at + hardwareDotDwellSeconds
        }
        var current = frame
        current.hardware = matrix
        publish(current)
    }

    /// MIDI part meter targets (16 dB values, channel 1–16; -inf = silent).
    /// While the 60 fps timer runs it advances the ballistics itself; when
    /// the timer is off (CoreMIDI-only, just stopped, zeroing telemetry) one
    /// step is advanced and published here so the meter still moves/clears.
    /// A paused (frozen) analyzer keeps the held frame untouched.
    public func updatePartLevels(targetDb: [Float], now: Double? = nil) {
        guard targetDb.count == SpectrumDSP.bandCount else { return }
        let at = now ?? Date().timeIntervalSinceReferenceDate
        let step: (cells: [Int], peaks: [Int])? = shared.mutex.withLock { engine in
            engine.partTargets = targetDb
            guard !engine.frozen, !engine.running else { return nil }
            engine.partBallistics.advance(targetDb: targetDb, now: at)
            return (engine.partBallistics.cells(), engine.partBallistics.peakCells())
        }
        guard let step else { return }
        var current = frame
        current.partCells = step.cells
        current.partPeaks = step.peaks
        publish(current)
    }

    public func setReducedMotion(_ reduced: Bool) {
        let changed = shared.mutex.withLock { (engine: inout AnalyzerState) -> Bool in
            if engine.reducedMotion == reduced { return false }
            engine.reducedMotion = reduced
            return true
        }
        if changed, isRunning {
            startTimer()  // rebuild at the new cadence
        }
    }

    // MARK: Analysis step (timer body + deterministic test seam)

    /// One analysis step over the newest 2048 tap frames. Skips everything
    /// while a hardware override is live (no wasted FFT).
    public func analyzeOnce(now: Double? = nil) {
        guard let tap else { return }
        let at = now ?? Date().timeIntervalSinceReferenceDate
        var frames = [Float]()
        tap.readLatest(&frames, count: SpectrumDSP.frameSize)
        publish(Self.compute(frames: frames, now: at, shared: shared, box: mainBox))
    }

    /// Pure-per-step compute (nonisolated: the timer calls it off-main).
    nonisolated private static func compute(
        frames: [Float], now: Double, shared: SharedState, box: DFTBox
    ) -> SpectrumFrame {
        let held: DotMatrix16? = shared.mutex.withLock { engine in
            if let hardware = engine.hardware {
                if now < engine.hardwareUntil {
                    return hardware
                }
                engine.hardware = nil  // expired: fall back this same step
                engine.hardwareUntil = 0
            }
            return nil
        }
        if let held {
            // Part meters keep moving underneath the hardware override so
            // the fall-back is seamless.
            let part = shared.mutex.withLock { engine in
                engine.partBallistics.advance(targetDb: engine.partTargets, now: now)
                return (engine.partBallistics.cells(), engine.partBallistics.peakCells())
            }
            return SpectrumFrame(hardware: held, partCells: part.0, partPeaks: part.1)
        }
        let mags = box.magnitudes(frames: frames)
        let targets = SpectrumDSP.bandPeaks(magnitudes: mags).map(
            SpectrumDSP.dbfs(magnitude:)
        )
        return shared.mutex.withLock { engine in
            engine.ballistics.advance(targetDb: targets, now: now)
            engine.partBallistics.advance(targetDb: engine.partTargets, now: now)
            return SpectrumFrame(
                cells: engine.ballistics.cells(),
                peaks: engine.ballistics.peakCells(), hardware: nil,
                partCells: engine.partBallistics.cells(),
                partPeaks: engine.partBallistics.peakCells()
            )
        }
    }

    /// Analysis-timer output: held for the display tick in clock mode.
    private func deliverTimerFrame(_ frame: SpectrumFrame) {
        guard displayActive else { return }
        if defersTimerFrames {
            pendingFrame = frame
        } else {
            publish(frame)
        }
    }

    /// Any direct publish (baseline, hardware, part levels) supersedes an
    /// older waiting timer frame.
    private func publish(_ frame: SpectrumFrame) {
        pendingFrame = nil
        if frame != self.frame {
            self.frame = frame
        }
    }

    // MARK: Timer (background queue; drop-old-frames by construction)

    private func startTimer() {
        stopTimer()
        guard let tap, displayActive else { return }
        let interval: Double = shared.mutex.withLock {
            $0.reducedMotion ? Self.reducedInterval : Self.fullInterval
        }
        let shared = self.shared
        let box = DFTBox()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now(), repeating: interval)
        // Explicitly nonisolated: an inferred @MainActor closure would trap
        // when GCD invokes it off-main (verified the hard way).
        let handler: @Sendable () -> Void = { [shared, weak self] in
            let running = shared.mutex.withLock { $0.running }
            guard running else { return }
            // Newest frames only (the ring overwrites; stragglers drop).
            var frames = [Float]()
            tap.readLatest(&frames, count: SpectrumDSP.frameSize)
            let now = Date().timeIntervalSinceReferenceDate
            let snapshot = SpectrumAnalyzer.compute(
                frames: frames, now: now, shared: shared, box: box
            )
            Task { @MainActor [weak self] in
                self?.deliverTimerFrame(snapshot)
            }
        }
        timer.setEventHandler(handler: handler)
        timer.resume()
        self.timer = timer
    }

    private func stopTimer() {
        timer?.cancel()  // deinit would too; explicit beats lingering fires
        timer = nil
    }
}
