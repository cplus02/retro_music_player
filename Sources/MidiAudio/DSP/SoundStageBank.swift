// SPDX-License-Identifier: GPL-3.0-or-later
// P2-06a: one sound-stage "Bank" — pre-delay, early reflections, wet filters,
// 4-stage allpass diffusion, 8-line Householder FDN, late-tail tone shelf.
// Standalone DSP: no engine coupling. The chain (06b) owns two Banks (A/B)
// for preset cross-fades and hard-boundary clearing.
//
// Signal flow (per sample, stereo in → stereo WET out; dry is the chain's):
//   in → pre-delay ─┬→ ER taps (≤12, per-tap one-pole air absorption) ──────┐
//                   └→ wet HPF → wet LPF → 4×allpass (L/R) → FDN(8) → shelf ┴→ × amount
//
// Real-time rules: every buffer is allocated once in `init` (maximum size for
// 1.35× delay scale, 160 ms ER, 80 ms pre-delay, at the real sample rate);
// `apply` / `clear` / `process` never allocate or lock. Modulation phases are
// driven only by rendered frames since the last `clear()` (rotation
// oscillators, fixed initial phases, no wall clock/RNG), so any block
// partition of the same input is bit-identical and real-time matches offline.
import Foundation
import MidiEngineCore

/// Resolved, POD configuration for one Bank (seat applied, linear gains).
public struct SoundStageBankConfig: Sendable, Equatable {
    public var preDelaySeconds: Double
    public var rt60: Double
    public var hfRatio: Double
    public var delayScale: Double
    public var erTapCount: Int
    public var erMinSeconds: Double
    public var erMaxSeconds: Double
    public var erGain: Float  // linear, relative to dry at 100 % amount
    public var lateGain: Float  // linear, relative to dry at 100 % amount
    public var wetHPFHz: Double
    public var wetLPFHz: Double
    public var wetShelfDB: Double
    public var diffusion: Double  // allpass g (0.4 ... 0.7 customary)

    public init(
        preDelaySeconds: Double, rt60: Double, hfRatio: Double, delayScale: Double,
        erTapCount: Int, erMinSeconds: Double, erMaxSeconds: Double, erGain: Float,
        lateGain: Float, wetHPFHz: Double, wetLPFHz: Double, wetShelfDB: Double,
        diffusion: Double
    ) {
        self.preDelaySeconds = preDelaySeconds
        self.rt60 = rt60
        self.hfRatio = hfRatio
        self.delayScale = delayScale
        self.erTapCount = erTapCount
        self.erMinSeconds = erMinSeconds
        self.erMaxSeconds = erMaxSeconds
        self.erGain = erGain
        self.lateGain = lateGain
        self.wetHPFHz = wetHPFHz
        self.wetLPFHz = wetLPFHz
        self.wetShelfDB = wetShelfDB
        self.diffusion = diffusion
    }
}

public final class SoundStageBank: @unchecked Sendable {
    private static let lines = 8
    private static let apStages = 4

    public let sampleRate: Double
    private let srScale: Double  // sampleRate / 48000

    // Capacities (power of two → mask indexing).
    private let pdCap: Int
    private let erCap: Int
    private let fdnCap: Int
    private let pdMask: Int
    private let erMask: Int
    private let fdnMask: Int

    // Delay memory.
    private let pdL: UnsafeMutablePointer<Float>
    private let pdR: UnsafeMutablePointer<Float>
    private let erL: UnsafeMutablePointer<Float>
    private let erR: UnsafeMutablePointer<Float>
    private let fdn: UnsafeMutablePointer<Float>  // 8 × fdnCap
    private let apBuf: UnsafeMutablePointer<Float>  // 8 stages, offsets below
    private let apOffset: UnsafeMutablePointer<Int>
    private let apLen: UnsafeMutablePointer<Int>
    private let apIdx: UnsafeMutablePointer<Int>

    // Static tables copied once (no lazy statics touched on RT).
    private let tblJitter: UnsafeMutablePointer<Double>
    private let tblPan: UnsafeMutablePointer<Double>
    private let tblFdnBase: UnsafeMutablePointer<Double>
    private let primes: UnsafeMutablePointer<Int32>
    private let primeCount: Int
    private let maxFdnLength: Int
    private let modDepthSamples: Float

    // Parameters (set by `apply`).
    private var pdSamples = 0
    private var erCount = 0
    private let erDelay: UnsafeMutablePointer<Int>
    private let erGainL: UnsafeMutablePointer<Float>
    private let erGainR: UnsafeMutablePointer<Float>
    private let erPole: UnsafeMutablePointer<Float>  // one-pole feedback coef
    private let erState: UnsafeMutablePointer<Float>
    private let fdnLen: UnsafeMutablePointer<Float>  // nominal delay (Float)
    private var fdnGain = SIMD8<Float>(repeating: 0)  // gs * (1 - p)
    private var fdnPole = SIMD8<Float>(repeating: 0)
    private var fdnFilt = SIMD8<Float>(repeating: 0)  // decay-filter state
    private var apG: Float = 0.6
    private var lateScale: Float = 0

    // Wet filters (Double): per channel HPF, LPF, then late shelf per channel.
    private var hpf = BiquadCoefficients.identity
    private var lpf = BiquadCoefficients.identity
    private var shelf = BiquadCoefficients.identity
    private var shelfActive = false
    private let filtState: UnsafeMutablePointer<Double>  // [ch][hpf z1 z2, lpf z1 z2, shelf z1 z2]

    // Modulation oscillators (Double rotation, fixed phases).
    private let oscC: UnsafeMutablePointer<Double>
    private let oscS: UnsafeMutablePointer<Double>
    private let rotC: UnsafeMutablePointer<Double>
    private let rotS: UnsafeMutablePointer<Double>

    // Write cursors / frame counter.
    private var pdW = 0
    private var erW = 0
    private var fdnW = 0
    private var frameCounter: UInt64 = 0

    private var spaceGain: LinearSmoothedGain

    /// Frames rendered since the last `clear()`.
    public var renderedFrames: UInt64 { frameCounter }

    // MARK: init (control side: all allocation happens here)

    public init(sampleRate: Double) {
        precondition(sampleRate >= 8_000 && sampleRate <= 384_000, "unsupported sample rate")
        self.sampleRate = sampleRate
        self.srScale = sampleRate / 48_000
        func nextPow2(_ n: Int) -> Int {
            var p = 1
            while p < n { p <<= 1 }
            return p
        }
        pdCap = nextPow2(Int((SoundStageTuning.maxPreDelaySeconds * sampleRate).rounded(.up)) + 8)
        erCap = nextPow2(
            Int((SoundStageTuning.maxEarlyReflectionSeconds * sampleRate).rounded(.up)) + 8)
        let depth = SoundStageTuning.modulationDepth48k * (sampleRate / 48_000)
        modDepthSamples = Float(depth)
        let maxBase = Double(SoundStageTuning.fdnBaseLengths.max() ?? 2897)
        let maxNominal = Int(
            (maxBase * SoundStageTuning.maxDelayScale * sampleRate / 48_000).rounded(.up))
        // nominal + prime slack + modulation + interpolation guard
        fdnCap = nextPow2(maxNominal + 64 + Int(depth.rounded(.up)) + 8)
        maxFdnLength = fdnCap - Int(depth.rounded(.up)) - 8
        pdMask = pdCap - 1
        erMask = erCap - 1
        fdnMask = fdnCap - 1

        pdL = .allocate(capacity: pdCap)
        pdR = .allocate(capacity: pdCap)
        erL = .allocate(capacity: erCap)
        erR = .allocate(capacity: erCap)
        fdn = .allocate(capacity: Self.lines * fdnCap)
        var total = 0
        apOffset = .allocate(capacity: 8)
        apLen = .allocate(capacity: 8)
        apIdx = .allocate(capacity: 8)
        let baseLens = SoundStageTuning.allpassLengthsL + SoundStageTuning.allpassLengthsR
        for s in 0..<8 {
            let len = max(2, Int((Double(baseLens[s]) * sampleRate / 48_000).rounded()))
            apOffset[s] = total
            apLen[s] = len
            apIdx[s] = 0
            total += len
        }
        apBuf = .allocate(capacity: total)
        tblJitter = .allocate(capacity: SoundStageTuning.maxERTaps)
        tblPan = .allocate(capacity: SoundStageTuning.maxERTaps)
        for k in 0..<SoundStageTuning.maxERTaps {
            tblJitter[k] = SoundStageTuning.erJitterMs[k]
            tblPan[k] = SoundStageTuning.erPanToLeft[k]
        }
        tblFdnBase = .allocate(capacity: 8)
        for i in 0..<8 { tblFdnBase[i] = Double(SoundStageTuning.fdnBaseLengths[i]) }
        // Prime table up to the largest legal FDN length.
        var sieve = [Bool](repeating: true, count: maxFdnLength + 1)
        sieve[0] = false
        if maxFdnLength >= 1 { sieve[1] = false }
        var i = 2
        while i * i <= maxFdnLength {
            if sieve[i] {
                var j = i * i
                while j <= maxFdnLength {
                    sieve[j] = false
                    j += i
                }
            }
            i += 1
        }
        let plist = (2...maxFdnLength).filter { sieve[$0] }
        primeCount = plist.count
        primes = .allocate(capacity: plist.count)
        for (n, p) in plist.enumerated() { primes[n] = Int32(p) }

        erDelay = .allocate(capacity: SoundStageTuning.maxERTaps)
        erGainL = .allocate(capacity: SoundStageTuning.maxERTaps)
        erGainR = .allocate(capacity: SoundStageTuning.maxERTaps)
        erPole = .allocate(capacity: SoundStageTuning.maxERTaps)
        erState = .allocate(capacity: SoundStageTuning.maxERTaps)
        fdnLen = .allocate(capacity: 8)
        filtState = .allocate(capacity: 12)
        oscC = .allocate(capacity: 8)
        oscS = .allocate(capacity: 8)
        rotC = .allocate(capacity: 8)
        rotS = .allocate(capacity: 8)
        spaceGain = LinearSmoothedGain(value: 1, sampleRate: sampleRate, smoothSeconds: 0.020)

        erDelay.initialize(repeating: 1, count: SoundStageTuning.maxERTaps)
        erGainL.initialize(repeating: 0, count: SoundStageTuning.maxERTaps)
        erGainR.initialize(repeating: 0, count: SoundStageTuning.maxERTaps)
        erPole.initialize(repeating: 0, count: SoundStageTuning.maxERTaps)
        fdnLen.initialize(repeating: 1000, count: 8)
        for l in 0..<8 {
            let hz =
                SoundStageTuning.modulationBaseHz + SoundStageTuning.modulationStepHz * Double(l)
            let d = 2 * Double.pi * hz / sampleRate
            rotC[l] = cos(d)
            rotS[l] = sin(d)
        }
        clear()
    }

    deinit {
        pdL.deallocate()
        pdR.deallocate()
        erL.deallocate()
        erR.deallocate()
        fdn.deallocate()
        apBuf.deallocate()
        apOffset.deallocate()
        apLen.deallocate()
        apIdx.deallocate()
        tblJitter.deallocate()
        tblPan.deallocate()
        tblFdnBase.deallocate()
        primes.deallocate()
        erDelay.deallocate()
        erGainL.deallocate()
        erGainR.deallocate()
        erPole.deallocate()
        erState.deallocate()
        fdnLen.deallocate()
        filtState.deallocate()
        oscC.deallocate()
        oscS.deallocate()
        rotC.deallocate()
        rotS.deallocate()
    }

    // MARK: clear (RT-safe: memsets + scalar resets, never frees)

    /// Zeroes every delay line, filter and smoother memory, resets the
    /// modulation phase and the frame counter. Parameters are kept.
    public func clear() {
        pdL.initialize(repeating: 0, count: pdCap)
        pdR.initialize(repeating: 0, count: pdCap)
        erL.initialize(repeating: 0, count: erCap)
        erR.initialize(repeating: 0, count: erCap)
        fdn.initialize(repeating: 0, count: Self.lines * fdnCap)
        var total = 0
        for s in 0..<8 {
            total += apLen[s]
            apIdx[s] = 0
        }
        apBuf.initialize(repeating: 0, count: total)
        erState.initialize(repeating: 0, count: SoundStageTuning.maxERTaps)
        filtState.initialize(repeating: 0, count: 12)
        fdnFilt = SIMD8<Float>(repeating: 0)
        pdW = 0
        erW = 0
        fdnW = 0
        frameCounter = 0
        for l in 0..<8 {
            let phase = 2 * Double.pi * Self.fract(Double(l) * 0.6180339887498949)
            oscC[l] = cos(phase)
            oscS[l] = sin(phase)
        }
    }

    @inline(__always)
    private static func fract(_ x: Double) -> Double { x - x.rounded(.down) }

    // MARK: space amount (wet gain smoother, 20 ms)

    public func setSpaceAmount(_ amount: Float) {
        spaceGain.setTarget(amount.isFinite ? min(max(amount, 0), 1) : 0)
    }

    public func snapSpaceAmount(_ amount: Float) {
        spaceGain.snapTo(amount.isFinite ? min(max(amount, 0), 1) : 0)
    }

    // MARK: apply (RT-safe, allocation-free)

    private func nearestPrime(_ target: Double) -> Int {
        let t = max(2, min(Int(target.rounded()), maxFdnLength))
        var lo = 0
        var hi = primeCount - 1
        while lo < hi {
            let mid = (lo + hi) >> 1
            if Int(primes[mid]) < t { lo = mid + 1 } else { hi = mid }
        }
        var best = Int(primes[lo])
        if lo > 0, abs(Int(primes[lo - 1]) - t) <= abs(best - t) { best = Int(primes[lo - 1]) }
        return best
    }

    /// Steady-state energy gain of one FDN line for white input, from the
    /// per-pass response |H(ω)|² = (gs(1−p))² / (1 − 2p·cos ω + p²):
    /// mean over ω of |H|²/(1 − |H|²) (output is taken after the first pass). Control-side math only (no allocation).
    static func lineEnergyGain(gs: Double, p: Double) -> Double {
        let a2 = (gs * (1 - p)) * (gs * (1 - p))
        let points = 128
        var acc = 0.0
        for k in 0..<points {
            let w = Double.pi * (Double(k) + 0.5) / Double(points)
            let h2 = a2 / (1 - 2 * p * cos(w) + p * p)
            acc += h2 / max(1 - h2, 1e-6)  // output is taken after one pass
        }
        return acc / Double(points)
    }

    /// Installs a configuration. Meant for a cleared (idle) Bank: lengths and
    /// gains change at once and the recursive memory is left untouched.
    public func apply(_ c: SoundStageBankConfig) {
        let sr = sampleRate
        let maxPD = Int((SoundStageTuning.maxPreDelaySeconds * sr).rounded())
        pdSamples = min(max(0, Int((max(0, c.preDelaySeconds) * sr).rounded())), maxPD)

        // Early reflections.
        let taps = min(max(c.erTapCount, 0), SoundStageTuning.maxERTaps)
        erCount = taps
        let tMin = max(0.0005, c.erMinSeconds)
        let tMax = max(tMin, c.erMaxSeconds)
        let tau = SoundStageTuning.erDecayTauRatio * tMax
        let maxT = Double(erCap - 4) / sr
        var sumSq = 0.0
        for k in 0..<taps {
            let frac =
                taps > 1 ? pow(Double(k) / Double(taps - 1), SoundStageTuning.erSpacingExponent) : 0
            var t = tMin + (tMax - tMin) * frac + tblJitter[k] / 1000
            t = min(max(t, 0.0005), maxT)
            erDelay[k] = max(1, Int((t * sr).rounded()))
            let a = exp(-t / tau)
            erGainL[k] = Float(a)  // temporary: raw amplitude
            sumSq += a * a
            let fc = max(2500, 8000 * exp(-t / 0.120))
            erPole[k] = Float(exp(-2 * Double.pi * fc / sr))
        }
        let norm = sumSq > 0 ? Double(c.erGain) / sumSq.squareRoot() : 0
        for k in 0..<taps {
            let a = Double(erGainL[k]) * norm
            erGainL[k] = Float(a * tblPan[k])
            erGainR[k] = Float(a * (1 - tblPan[k]))
        }

        // Wet filters.
        hpf = Biquad.highpass(
            frequency: c.wetHPFHz, q: 2.0.squareRoot() / 2, sampleRate: sr)
        lpf = Biquad.lowpass(
            frequency: c.wetLPFHz, q: 2.0.squareRoot() / 2, sampleRate: sr)
        shelfActive = abs(c.wetShelfDB) > 1e-9
        shelf =
            shelfActive
            ? Biquad.lowShelf(frequency: 200, gainDB: c.wetShelfDB, slope: 1, sampleRate: sr)
            : .identity
        apG = Float(min(max(c.diffusion, 0.2), 0.8))

        // FDN lengths + Jot decay filters.
        let rt60 = max(c.rt60, 0.05)
        let hf = min(max(c.hfRatio, 0.05), 1)
        let w750 = 2 * Double.pi * 750 / sr
        var gv = SIMD8<Float>(repeating: 0)
        var pv = SIMD8<Float>(repeating: 0)
        var energy = 0.0
        for i in 0..<8 {
            let nominal = tblFdnBase[i] * c.delayScale * srScale
            let d = nearestPrime(nominal)
            fdnLen[i] = Float(d)
            let g = pow(10, -3 * Double(d) / (sr * rt60))
            let r = pow(g, 1 / hf - 1)
            let p = (1 - r) / (1 + r)
            let mag750 = (1 - p) / (1 - 2 * p * cos(w750) + p * p).squareRoot()
            let gs = min(g / mag750, 0.9995)
            gv[i] = Float(gs * (1 - p))
            pv[i] = Float(p)
            energy += Self.lineEnergyGain(gs: gs, p: p)
        }
        energy /= 8
        fdnGain = gv
        fdnPole = pv
        // Each output channel sums 4 independent lines, each fed with
        // unit-power input and amplified by the line energy gain, so
        // RMS(out)/RMS(in) = 2·sqrt(E)·lateScale. Dividing that out makes
        // `lateGain` the steady-state level re dry for every preset and rate.
        lateScale = Float(Double(c.lateGain) / (2 * energy.squareRoot()))
    }

    // MARK: process (RT)

    @inline(__always)
    private static func hermite(
        _ xm1: Float, _ x0: Float, _ x1: Float, _ x2: Float, _ t: Float
    ) -> Float {
        let c1 = 0.5 * (x1 - xm1)
        let c2 = xm1 - 2.5 * x0 + 2 * x1 - 0.5 * x2
        let c3 = 0.5 * (x2 - xm1) + 1.5 * (x0 - x1)
        return ((c3 * t + c2) * t + c1) * t + x0
    }

    /// Renders the WET signal of `frames` frames (dry is not included).
    /// `inL/inR` and `outL/outR` must not alias. Zero-allocation.
    public func process(
        inL: UnsafePointer<Float>, inR: UnsafePointer<Float>,
        outL: UnsafeMutablePointer<Float>, outR: UnsafeMutablePointer<Float>, frames: Int
    ) {
        guard frames > 0 else { return }
        let pdL = self.pdL
        let pdR = self.pdR
        let erL = self.erL
        let erR = self.erR
        let fdn = self.fdn
        let apBuf = self.apBuf
        let pdMask = self.pdMask
        let erMask = self.erMask
        let fdnMask = self.fdnMask
        let fdnCap = self.fdnCap
        let pdSamples = self.pdSamples
        let erCount = self.erCount
        let erDelay = self.erDelay
        let erGainL = self.erGainL
        let erGainR = self.erGainR
        let erPole = self.erPole
        let erState = self.erState
        let fdnLen = self.fdnLen
        let fdnGain = self.fdnGain
        let fdnPole = self.fdnPole
        let oscC = self.oscC
        let oscS = self.oscS
        let rotC = self.rotC
        let rotS = self.rotS
        let apOffset = self.apOffset
        let apLen = self.apLen
        let apIdx = self.apIdx
        let g = self.apG
        let depth = self.modDepthSamples
        let lateScale = self.lateScale
        let shelfActive = self.shelfActive
        let hp = self.hpf
        let lp = self.lpf
        let sh = self.shelf
        let fs = self.filtState

        var pdW = self.pdW
        var erW = self.erW
        var fdnW = self.fdnW
        var counter = self.frameCounter
        var filt = self.fdnFilt
        var spaceGain = self.spaceGain

        for n in 0..<frames {
            let xl = inL[n]
            let xr = inR[n]

            // Pre-delay (integer, per channel).
            pdL[pdW] = xl
            pdR[pdW] = xr
            let pi = (pdW &- pdSamples) & pdMask
            let pl = pdL[pi]
            let pr = pdR[pi]
            pdW = (pdW &+ 1) & pdMask

            // Early reflections.
            erL[erW] = pl
            erR[erW] = pr
            var eL: Float = 0
            var eR: Float = 0
            var k = 0
            while k < erCount {
                let idx = (erW &- erDelay[k]) & erMask
                let s = (k & 1) == 0 ? erL[idx] : erR[idx]
                let a = erPole[k]
                let y = s + a * (erState[k] - s)  // one-pole LP
                erState[k] = y
                eL += y * erGainL[k]
                eR += y * erGainR[k]
                k += 1
            }
            erW = (erW &+ 1) & erMask

            // Wet input filters (Double state): HPF then LPF, per channel.
            var wl = Double(pl)
            var wr = Double(pr)
            do {
                let yl = hp.b0 * wl + fs[0]
                fs[0] = hp.b1 * wl - hp.a1 * yl + fs[1]
                fs[1] = hp.b2 * wl - hp.a2 * yl
                let yr = hp.b0 * wr + fs[6]
                fs[6] = hp.b1 * wr - hp.a1 * yr + fs[7]
                fs[7] = hp.b2 * wr - hp.a2 * yr
                let zl = lp.b0 * yl + fs[2]
                fs[2] = lp.b1 * yl - lp.a1 * zl + fs[3]
                fs[3] = lp.b2 * yl - lp.a2 * zl
                let zr = lp.b0 * yr + fs[8]
                fs[8] = lp.b1 * yr - lp.a1 * zr + fs[9]
                fs[9] = lp.b2 * yr - lp.a2 * zr
                wl = zl
                wr = zr
            }

            // Diffusion allpass chain (L: stages 0-3, R: stages 4-7).
            var al = Float(wl)
            var ar = Float(wr)
            for s in 0..<4 {
                let o = apOffset[s]
                let i = apIdx[s]
                let d = apBuf[o + i]
                let w = al + g * d
                apBuf[o + i] = w
                al = d - g * w
                apIdx[s] = i + 1 == apLen[s] ? 0 : i + 1
                let o2 = apOffset[s + 4]
                let i2 = apIdx[s + 4]
                let d2 = apBuf[o2 + i2]
                let w2 = ar + g * d2
                apBuf[o2 + i2] = w2
                ar = d2 - g * w2
                apIdx[s + 4] = i2 + 1 == apLen[s + 4] ? 0 : i2 + 1
            }

            // FDN: modulated Hermite reads.
            var y = SIMD8<Float>(repeating: 0)
            for l in 0..<8 {
                let sv = oscS[l]
                let cv = oscC[l]
                oscS[l] = sv * rotC[l] + cv * rotS[l]
                oscC[l] = cv * rotC[l] - sv * rotS[l]
                let dly = fdnLen[l] + depth * Float(sv)
                let i0 = Int(dly)
                let t = dly - Float(i0)
                let base = l * fdnCap
                let p = fdnW &- i0
                let xm1 = fdn[base + ((p &+ 1) & fdnMask)]
                let x0 = fdn[base + (p & fdnMask)]
                let x1 = fdn[base + ((p &- 1) & fdnMask)]
                let x2 = fdn[base + ((p &- 2) & fdnMask)]
                y[l] = Self.hermite(xm1, x0, x1, x2, t)
            }
            // Per-line decay (one-pole LP, gain-matched at 750 Hz).
            let f = fdnGain * y + fdnPole * filt
            filt = f
            let sum = f.sum()
            let fb = f - SIMD8<Float>(repeating: sum * 0.25)
            // Anti-denormal: ±1e-18 alternating (−360 dBFS), keeps the
            // recursion off the subnormal range during long silence.
            let dn: Float = (counter & 1) == 0 ? 1e-18 : -1e-18
            let inj = SIMD8<Float>(al, -ar, al, -ar, al, -ar, al, -ar)
            let wv = fb + inj + SIMD8<Float>(repeating: dn)
            for l in 0..<8 {
                fdn[l * fdnCap + (fdnW & fdnMask)] = wv[l]
            }
            fdnW = (fdnW &+ 1) & fdnMask
            counter &+= 1
            if (counter & 63) == 0 {
                // Denormal guard for the Double wet-filter memory. Frame-count
                // driven (not block-end) so any block partition is identical.
                for i in 0..<12 where abs(fs[i]) < 1e-25 { fs[i] = 0 }
            }
            if (counter & 4095) == 0 {
                // Fixed-interval renormalization (frame-count driven).
                for l in 0..<8 {
                    let m = (oscC[l] * oscC[l] + oscS[l] * oscS[l]).squareRoot()
                    oscC[l] /= m
                    oscS[l] /= m
                }
            }
            var lateL = Double(f[0] + f[2] + f[4] + f[6])
            var lateR = -Double(f[1] + f[3] + f[5] + f[7])

            if shelfActive {
                let yl = sh.b0 * lateL + fs[4]
                fs[4] = sh.b1 * lateL - sh.a1 * yl + fs[5]
                fs[5] = sh.b2 * lateL - sh.a2 * yl
                let yr = sh.b0 * lateR + fs[10]
                fs[10] = sh.b1 * lateR - sh.a1 * yr + fs[11]
                fs[11] = sh.b2 * lateR - sh.a2 * yr
                lateL = yl
                lateR = yr
            }
            let amount = spaceGain.next()
            outL[n] = (eL + Float(lateL) * lateScale) * amount
            outR[n] = (eR + Float(lateR) * lateScale) * amount
        }

        self.pdW = pdW
        self.erW = erW
        self.fdnW = fdnW
        self.frameCounter = counter
        self.fdnFilt = filt
        self.spaceGain = spaceGain
    }
}
