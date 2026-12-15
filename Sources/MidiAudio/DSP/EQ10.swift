// SPDX-License-Identifier: GPL-3.0-or-later
// P2-06a: 10-band RBJ equalizer + Auto-Headroom (control math + RT processor).
//
// Contract (SPEC_P2_06 §06a):
// - Bands 31.5/63/125/250/500/1k/2k/4k/8k/16k Hz; the two ends are shelves
//   (S = 1), the middle eight are peaking (Q = √2). ±12 dB, UI step 0.5 dB.
// - Double coefficients and TDF-II state. Gain ramps are 20 ms, advanced by
//   the number of frames processed; coefficients are recomputed every 32
//   frames, phase preserved across blocks, so any block partition of the same
//   input gives the same output.
// - The RT processor never allocates or locks. Bands at exactly 0 dB are
//   skipped (after their state has rung out); with every band skipped and a
//   0 dB headroom the processor is a bit-exact identity.
// - Auto-Headroom: control side finds the peak of the composite response on
//   128 log-spaced points (20 Hz ... min(20 kHz, 0.45 fs)) and hands the RT
//   side a separate non-positive dB gain (also 20 ms smoothed).
import Foundation

// MARK: - Band table, presets, control-side math

public enum EQBandKind: Sendable { case lowShelf, peaking, highShelf }

public enum EQ10Layout {
    public static let bandCount = 10
    public static let frequencies: [Double] = [
        31.5, 63, 125, 250, 500, 1000, 2000, 4000, 8000, 16000,
    ]
    public static let peakingQ: Double = 2.0.squareRoot()
    public static let shelfSlope: Double = 1.0
    public static let maxGainDB: Float = 12
    public static let stepDB: Float = 0.5

    public static func kind(of band: Int) -> EQBandKind {
        band == 0 ? .lowShelf : (band == bandCount - 1 ? .highShelf : .peaking)
    }

    /// Coefficients for one band (Double). Exactly 0 dB returns the identity.
    public static func coefficients(
        band: Int, gainDB: Double, sampleRate: Double
    ) -> BiquadCoefficients {
        if abs(gainDB) < 1e-9 { return .identity }
        let f = frequencies[band]
        switch kind(of: band) {
        case .lowShelf:
            return Biquad.lowShelf(
                frequency: f, gainDB: gainDB, slope: shelfSlope, sampleRate: sampleRate)
        case .highShelf:
            return Biquad.highShelf(
                frequency: f, gainDB: gainDB, slope: shelfSlope, sampleRate: sampleRate)
        case .peaking:
            return Biquad.peaking(
                frequency: f, gainDB: gainDB, q: peakingQ, sampleRate: sampleRate)
        }
    }

    /// Finite-checks, clamps to ±12 dB and rounds to the 0.5 dB UI grid.
    public static func quantized(_ db: Float) -> Float {
        guard db.isFinite else { return 0 }
        let clamped = min(max(db, -maxGainDB), maxGainDB)
        return (clamped / stepDB).rounded() * stepDB
    }

    /// Composite response (dB) of all bands at the given frequencies.
    public static func compositeResponseDB(
        gainsDB: [Float], sampleRate: Double, frequencies freqs: [Double]
    ) -> [Double] {
        var coefs: [BiquadCoefficients] = []
        for b in 0..<bandCount {
            let g = b < gainsDB.count ? Double(gainsDB[b]) : 0
            coefs.append(coefficients(band: b, gainDB: g, sampleRate: sampleRate))
        }
        return freqs.map { f in
            var sum = 0.0
            for c in coefs {
                sum +=
                    20
                    * log10(max(Biquad.magnitude(c, frequency: f, sampleRate: sampleRate), 1e-12))
            }
            return sum
        }
    }

    /// 128 log-spaced analysis points (20 Hz ... min(20 kHz, 0.45 fs)).
    public static func headroomAnalysisFrequencies(sampleRate: Double) -> [Double] {
        let lo = 20.0
        let hi = min(20_000.0, 0.45 * sampleRate)
        let n = 128
        return (0..<n).map { i in lo * pow(hi / lo, Double(i) / Double(n - 1)) }
    }

    /// Auto-Headroom (≤ 0 dB): minus the composite response peak, floored at
    /// 0 so a cut-only curve needs no compensation.
    public static func autoHeadroomDB(gainsDB: [Float], sampleRate: Double) -> Float {
        let freqs = headroomAnalysisFrequencies(sampleRate: sampleRate)
        let resp = compositeResponseDB(gainsDB: gainsDB, sampleRate: sampleRate, frequencies: freqs)
        let peak = max(0, resp.max() ?? 0)
        return Float(-peak)
    }

    /// Simple 3-knob (125 Hz / 1 kHz / 8 kHz = bands 3, 6, 9) → 10 bands.
    /// Linear interpolation on log2(frequency), end points held constant
    /// outside, quantized to 0.5 dB. The three control bands reproduce the
    /// knob values exactly.
    public static func tenBands(fromThree low: Float, mid: Float, high: Float) -> [Float] {
        let pts: [(x: Double, y: Double)] = [
            (log2(125.0), Double(quantized(low))),
            (log2(1000.0), Double(quantized(mid))),
            (log2(8000.0), Double(quantized(high))),
        ]
        return frequencies.map { f in
            let x = log2(f)
            let y: Double
            if x <= pts[0].x {
                y = pts[0].y
            } else if x >= pts[2].x {
                y = pts[2].y
            } else {
                let (a, b) = x <= pts[1].x ? (pts[0], pts[1]) : (pts[1], pts[2])
                y = a.y + (b.y - a.y) * (x - a.x) / (b.x - a.x)
            }
            return quantized(Float(y))
        }
    }
}

/// Built-in EQ presets (starting values; tuned by ear later).
public enum EQPreset: String, CaseIterable, Sendable, Codable {
    case flat, classical, jazz, vintageWarm, bassBoost, vocalClarity, nightQuiet, custom

    /// Gains for 31.5/63/125/250/500/1k/2k/4k/8k/16k; `.custom` is flat here
    /// (the user's own values live in the settings).
    public var gainsDB: [Float] {
        switch self {
        case .flat, .custom: return [0, 0, 0, 0, 0, 0, 0, 0, 0, 0]
        case .classical: return [1, 1, 0.5, 0, 0, 0, 0, 0.5, 1, 1]
        case .jazz: return [2, 1.5, 0.5, 1, 0, 0, 0.5, 1, 1.5, 1]
        case .vintageWarm: return [2, 2, 1.5, 1, 0, -0.5, -1, -2, -3, -4]
        case .bassBoost: return [6, 5, 3, 1, 0, 0, 0, 0, 0, 0]
        case .vocalClarity: return [-2, -1.5, -1, -0.5, 0, 1, 2.5, 2, 0.5, 0]
        case .nightQuiet: return [3, 2, 1, 0, 0, 0, 0, 1, 2, 2]
        }
    }
}

// MARK: - RT processor

/// Stereo 10-band EQ with Auto-Headroom. RT-exclusive after `init`.
public final class EQ10: @unchecked Sendable {
    public static let updateInterval = 32
    private static let bands = EQ10Layout.bandCount

    private let sampleRate: Double
    private let rampFrames: Int
    private let gCur: UnsafeMutablePointer<Double>
    private let gTgt: UnsafeMutablePointer<Double>
    private let gStep: UnsafeMutablePointer<Double>
    private let rem: UnsafeMutablePointer<Int>
    private let active: UnsafeMutablePointer<Bool>
    private let coef: UnsafeMutablePointer<Double>  // 5 per band
    private let z: UnsafeMutablePointer<Double>  // 4 per band: L z1 z2, R z1 z2
    private let scratchL: UnsafeMutablePointer<Double>
    private let scratchR: UnsafeMutablePointer<Double>
    private var hCur: Double = 0
    private var hTgt: Double = 0
    private var hStep: Double = 0
    private var hRem: Int = 0
    private var hPrevLin: Float = 1
    private var hNowLin: Float = 1
    private var counter: UInt64 = 0
    /// Number of times the chain executed filter math (tests: identity cost).
    public private(set) var processedBlocks: Int = 0
    /// Coefficient recomputations (cost measurement).
    public private(set) var coefficientUpdates: Int = 0

    public init(sampleRate: Double) {
        precondition(sampleRate > 0, "sampleRate must be positive")
        self.sampleRate = sampleRate
        self.rampFrames = max(1, Int((0.020 * sampleRate).rounded()))
        let n = Self.bands
        gCur = .allocate(capacity: n)
        gTgt = .allocate(capacity: n)
        gStep = .allocate(capacity: n)
        rem = .allocate(capacity: n)
        active = .allocate(capacity: n)
        coef = .allocate(capacity: n * 5)
        z = .allocate(capacity: n * 4)
        scratchL = .allocate(capacity: Self.updateInterval)
        scratchR = .allocate(capacity: Self.updateInterval)
        gCur.initialize(repeating: 0, count: n)
        gTgt.initialize(repeating: 0, count: n)
        gStep.initialize(repeating: 0, count: n)
        rem.initialize(repeating: 0, count: n)
        active.initialize(repeating: false, count: n)
        coef.initialize(repeating: 0, count: n * 5)
        z.initialize(repeating: 0, count: n * 4)
        scratchL.initialize(repeating: 0, count: Self.updateInterval)
        scratchR.initialize(repeating: 0, count: Self.updateInterval)
        for b in 0..<n { storeCoefficients(b, .identity) }
    }

    deinit {
        gCur.deallocate()
        gTgt.deallocate()
        gStep.deallocate()
        rem.deallocate()
        active.deallocate()
        coef.deallocate()
        z.deallocate()
        scratchL.deallocate()
        scratchR.deallocate()
    }

    private func storeCoefficients(_ band: Int, _ k: BiquadCoefficients) {
        let p = coef + band * 5
        p[0] = k.b0
        p[1] = k.b1
        p[2] = k.b2
        p[3] = k.a1
        p[4] = k.a2
    }

    /// True while the processor is a bit-exact identity.
    public var isIdentity: Bool {
        if hRem != 0 || hPrevLin != 1 || hNowLin != 1 { return false }
        for b in 0..<Self.bands where active[b] || rem[b] != 0 { return false }
        return true
    }

    /// New targets (RT-safe, no allocation). Non-finite values are treated as
    /// 0 dB; gains clamp to ±12 dB; headroom clamps to [-24, 0]. Only bands
    /// whose target changed restart their 20 ms ramp.
    public func setTarget(gainsDB: SIMD16<Float>, headroomDB: Float) {
        for b in 0..<Self.bands {
            let raw = gainsDB[b]
            let t = Double(raw.isFinite ? min(max(raw, -12), 12) : 0)
            if t != gTgt[b] {
                gTgt[b] = t
                gStep[b] = (t - gCur[b]) / Double(rampFrames)
                rem[b] = rampFrames
            }
        }
        let h = Double(headroomDB.isFinite ? min(max(headroomDB, -24), 0) : 0)
        if h != hTgt {
            hTgt = h
            hStep = (h - hCur) / Double(rampFrames)
            hRem = rampFrames
        }
    }

    /// Settles every ramp at its target and clears filter memory + the
    /// update phase (hard boundary). No allocation.
    public func reset() {
        let n = Self.bands
        for b in 0..<n {
            gCur[b] = gTgt[b]
            rem[b] = 0
            gStep[b] = 0
            storeCoefficients(
                b, EQ10Layout.coefficients(band: b, gainDB: gCur[b], sampleRate: sampleRate))
            active[b] = gCur[b] != 0
        }
        z.initialize(repeating: 0, count: n * 4)
        hCur = hTgt
        hRem = 0
        hStep = 0
        hNowLin = Float(AudioMath.linearGain(fromDB: hCur))
        hPrevLin = hNowLin
        counter = 0
    }

    /// In-place stereo processing (RT-safe, zero-alloc).
    public func process(
        left: UnsafeMutablePointer<Float>, right: UnsafeMutablePointer<Float>, count: Int
    ) {
        guard count > 0 else { return }
        var done = 0
        let interval = Self.updateInterval
        while done < count {
            let phase = Int(counter & UInt64(interval - 1))
            if phase == 0 { updateRamps() }
            let n = min(count - done, interval - phase)
            processChunk(left + done, right + done, count: n, phase: phase)
            counter &+= UInt64(n)
            done += n
        }
    }

    private func updateRamps() {
        let interval = Self.updateInterval
        hPrevLin = hNowLin
        if hRem > 0 {
            let n = min(interval, hRem)
            hCur += hStep * Double(n)
            hRem -= n
            if hRem == 0 { hCur = hTgt }
            hNowLin = hCur == 0 ? 1 : Float(AudioMath.linearGain(fromDB: hCur))
        }
        for b in 0..<Self.bands where rem[b] > 0 {
            let n = min(interval, rem[b])
            gCur[b] += gStep[b] * Double(n)
            rem[b] -= n
            if rem[b] == 0 { gCur[b] = gTgt[b] }
            storeCoefficients(
                b, EQ10Layout.coefficients(band: b, gainDB: gCur[b], sampleRate: sampleRate))
            coefficientUpdates += 1
            active[b] = true
        }
    }

    private func processChunk(
        _ left: UnsafeMutablePointer<Float>, _ right: UnsafeMutablePointer<Float>,
        count n: Int, phase: Int
    ) {
        var anyBand = false
        for b in 0..<Self.bands where active[b] {
            anyBand = true
            break
        }
        let hrFlat = hPrevLin == 1 && hNowLin == 1
        if !anyBand && hrFlat { return }  // bit-exact identity
        processedBlocks += 1
        let sl = scratchL
        let sr = scratchR
        if hrFlat {
            for i in 0..<n {
                sl[i] = Double(left[i])
                sr[i] = Double(right[i])
            }
        } else {
            let from = hPrevLin
            let delta = hNowLin - hPrevLin
            let inv = 1 / Float(Self.updateInterval)
            for i in 0..<n {
                let g = from + delta * Float(phase + i + 1) * inv
                sl[i] = Double(left[i] * g)
                sr[i] = Double(right[i] * g)
            }
        }
        for b in 0..<Self.bands where active[b] {
            let c = coef + b * 5
            let b0 = c[0]
            let b1 = c[1]
            let b2 = c[2]
            let a1 = c[3]
            let a2 = c[4]
            let s = z + b * 4
            var l1 = s[0]
            var l2 = s[1]
            var r1 = s[2]
            var r2 = s[3]
            for i in 0..<n {
                let xl = sl[i]
                let yl = b0 * xl + l1
                l1 = b1 * xl - a1 * yl + l2
                l2 = b2 * xl - a2 * yl
                sl[i] = yl
                let xr = sr[i]
                let yr = b0 * xr + r1
                r1 = b1 * xr - a1 * yr + r2
                r2 = b2 * xr - a2 * yr
                sr[i] = yr
            }
            s[0] = l1
            s[1] = l2
            s[2] = r1
            s[3] = r2
        }
        for i in 0..<n {
            left[i] = Float(sl[i])
            right[i] = Float(sr[i])
        }
        // Housekeeping only on whole 32-frame intervals so that the result is
        // independent of how the caller partitions the stream into blocks.
        guard phase + n == Self.updateInterval else { return }
        // A band at exactly 0 dB keeps running until its ring-out is tiny,
        // then drops out (zero state = exact identity state).
        for b in 0..<Self.bands where active[b] && rem[b] == 0 && gCur[b] == 0 {
            let s = z + b * 4
            if abs(s[0]) < 1e-12 && abs(s[1]) < 1e-12 && abs(s[2]) < 1e-12
                && abs(s[3]) < 1e-12
            {
                s[0] = 0
                s[1] = 0
                s[2] = 0
                s[3] = 0
                active[b] = false
            }
        }
        flushDenormals()
    }

    /// Denormal guard (no reliance on FTZ), run once per 32-frame interval.
    private func flushDenormals() {
        for i in 0..<(Self.bands * 4) where abs(z[i]) < 1e-25 {
            z[i] = 0
        }
    }
}
