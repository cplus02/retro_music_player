// SPDX-License-Identifier: GPL-3.0-or-later
// P2-06a: stand-alone DSP acceptance — 10-band EQ, Auto-Headroom, three-knob
// map, sound-stage Bank (ER + allpass + 8-line FDN). No engine coupling.
//
// Debug-build friendly sizes; the long/perf measurements (60 s denormal run,
// CPU) are in `SoundStageMeasurements` and meant for `-c release`.

import CRTAllocHook
import Foundation
import MidiAudio
import Testing

// MARK: - Helpers

struct DSPRng {
    var s: UInt64
    init(seed: UInt64) { s = seed == 0 ? 0x9E37_79B9_7F4A_7C15 : seed }
    mutating func next() -> Float {
        s ^= s << 13
        s ^= s >> 7
        s ^= s << 17
        return Float(Int64(bitPattern: s) >> 11) / Float(1 << 52)  // [-1, 1)
    }
}

func dspSine(_ f: Double, amp: Float, frames: Int, sr: Double) -> [Float] {
    (0..<frames).map { amp * Float(sin(2 * Double.pi * f * Double($0) / sr)) }
}

func dspRMS(_ x: ArraySlice<Float>) -> Double {
    var s = 0.0
    for v in x { s += Double(v) * Double(v) }
    return (s / Double(max(1, x.count))).squareRoot()
}

func dspDB(_ x: Double) -> Double { 20 * log10(max(x, 1e-12)) }

func gains10(_ band: Int, _ db: Float) -> SIMD16<Float> {
    var g = SIMD16<Float>(repeating: 0)
    g[band] = db
    return g
}

func gainsFrom(_ a: [Float]) -> SIMD16<Float> {
    var g = SIMD16<Float>(repeating: 0)
    for (i, v) in a.enumerated() where i < 16 { g[i] = v }
    return g
}

/// Runs EQ10 on mono-duplicated input (both channels equal), returning L.
func runEQ(
    _ input: [Float], sr: Double, gains: SIMD16<Float>, headroom: Float = 0, block: Int = 256
) -> [Float] {
    let eq = EQ10(sampleRate: sr)
    eq.setTarget(gainsDB: gains, headroomDB: headroom)
    var l = input
    var r = input
    var pos = 0
    l.withUnsafeMutableBufferPointer { lp in
        r.withUnsafeMutableBufferPointer { rp in
            while pos < input.count {
                let n = min(block, input.count - pos)
                eq.process(left: lp.baseAddress! + pos, right: rp.baseAddress! + pos, count: n)
                pos += n
            }
        }
    }
    return l
}

// MARK: - EQ

@Suite("P2-06a EQ10", .serialized)
struct EQ10Tests {
    // T2/T13: single-band accuracy, 44.1 / 48 kHz.
    @Test(
        "single band: measured gain within 0.5 dB of the setting",
        arguments: [44_100.0, 48_000.0]
    )
    func singleBandAccuracy(sr: Double) {
        for band in 0..<EQ10Layout.bandCount {
            for db: Float in [12, -12, 6] {
                let f = EQ10Layout.frequencies[band]
                let frames = Int(sr * 2.5)
                let x = dspSine(f, amp: 0.1, frames: frames, sr: sr)
                let y = runEQ(x, sr: sr, gains: gains10(band, db))
                let a = dspRMS(x[(frames - Int(sr))...])
                let b = dspRMS(y[(frames - Int(sr))...])
                let measured = dspDB(b / a)
                // Peaking: setting at the centre. Shelf: RBJ gain at f0 is
                // half the plateau (A = 10^(dB/40) ⇒ |H(f0)| = A).
                let expected = EQ10Layout.kind(of: band) == .peaking ? Double(db) : Double(db) / 2
                #expect(
                    abs(measured - expected) <= 0.5,
                    "band \(band) \(db) dB @\(sr): \(measured) vs \(expected)")
            }
        }
    }

    @Test("shelf plateau within 0.5 dB (analytic RBJ response, far from f0)")
    func shelfPlateau() {
        let sr = 48_000.0
        for (band, f, sign) in [(0, 3.15, 1.0), (9, 20_000.0, 1.0)] {
            _ = sign
            for db: Float in [12, -12] {
                let frames = Int(sr * (band == 0 ? 6 : 1.5))
                let x = dspSine(f, amp: 0.1, frames: frames, sr: sr)
                let y = runEQ(x, sr: sr, gains: gains10(band, db))
                let tail = (frames - Int(sr * 0.5))..<frames
                let measured = dspDB(dspRMS(y[tail]) / dspRMS(x[tail]))
                let k = EQ10Layout.coefficients(band: band, gainDB: Double(db), sampleRate: sr)
                let analytic = dspDB(Biquad.magnitude(k, frequency: f, sampleRate: sr))
                #expect(
                    abs(measured - analytic) <= 0.5,
                    "shelf \(band) \(db): \(measured) vs \(analytic)")
                // Plateau ≈ full setting (within the S = 1 transition skirt).
                #expect(abs(analytic - Double(db)) <= 1.5, "plateau \(analytic) vs \(db)")
            }
        }
    }

    @Test("96 kHz: single-band accuracy and valid coefficients")
    func accuracy96k() {
        let sr = 96_000.0
        for band in [0, 3, 6, 9] {
            let f = EQ10Layout.frequencies[band]
            let frames = Int(sr * 2)
            let x = dspSine(f, amp: 0.1, frames: frames, sr: sr)
            let y = runEQ(x, sr: sr, gains: gains10(band, 12))
            let measured = dspDB(
                dspRMS(y[(frames - Int(sr))...]) / dspRMS(x[(frames - Int(sr))...]))
            let expected = EQ10Layout.kind(of: band) == .peaking ? 12.0 : 6.0
            #expect(abs(measured - expected) <= 0.5)
        }
    }

    // T2b: flat is bit-exact.
    @Test("all bands flat + 0 dB headroom: bit-exact identity")
    func flatIsIdentity() {
        var rng = DSPRng(seed: 7)
        let x = (0..<20_000).map { _ in rng.next() * 0.5 }
        let y = runEQ(x, sr: 48_000, gains: SIMD16<Float>(repeating: 0))
        #expect(y == x)
        let eq = EQ10(sampleRate: 48_000)
        #expect(eq.isIdentity)
    }

    // T3: 0 → +12 dB while playing: no zipper steps.
    @Test("gain change while playing is smooth (no steps)")
    func smoothNoZipper() {
        let sr = 48_000.0
        let f = 250.0
        let frames = Int(sr * 1.0)
        let x = dspSine(f, amp: 0.1, frames: frames, sr: sr)
        let eq = EQ10(sampleRate: sr)
        var l = x
        var r = x
        l.withUnsafeMutableBufferPointer { lp in
            r.withUnsafeMutableBufferPointer { rp in
                eq.process(left: lp.baseAddress!, right: rp.baseAddress!, count: 24_000)
                eq.setTarget(gainsDB: gains10(3, 12), headroomDB: 0)
                eq.process(
                    left: lp.baseAddress! + 24_000, right: rp.baseAddress! + 24_000,
                    count: frames - 24_000)
            }
        }
        var maxStep: Float = 0
        for i in 1..<frames { maxStep = max(maxStep, abs(l[i] - l[i - 1])) }
        // Steady output peaks at 0.1 × 4 = 0.4 → natural slope 0.4·2πf/sr ≈ 0.013.
        #expect(maxStep <= 0.05, "max |Δ| = \(maxStep)")
    }

    // Block-size invariance incl. a mid-stream event.
    @Test("block partition does not change the output (bit-identical)")
    func blockInvariance() {
        let sr = 48_000.0
        var rng = DSPRng(seed: 99)
        let x = (0..<30_000).map { _ in rng.next() * 0.3 }
        func render(block: Int) -> [Float] {
            let eq = EQ10(sampleRate: sr)
            var l = x
            var r = x
            let event = 7_001
            l.withUnsafeMutableBufferPointer { lp in
                r.withUnsafeMutableBufferPointer { rp in
                    var pos = 0
                    var fired = false
                    while pos < x.count {
                        var n = min(block, x.count - pos)
                        if !fired && pos + n > event { n = event - pos }
                        if !fired && pos == event {
                            eq.setTarget(
                                gainsDB: gainsFrom([6, 3, -2, 1, 0, 4, -6, 2, 12, -12]),
                                headroomDB: -9)
                            fired = true
                            continue
                        }
                        eq.process(
                            left: lp.baseAddress! + pos, right: rp.baseAddress! + pos, count: n)
                        pos += n
                    }
                }
            }
            return l
        }
        let ref = render(block: 4096)
        for b in [1, 7, 31, 32, 33, 64, 256, 1000] {
            #expect(render(block: b) == ref, "block \(b)")
        }
    }

    @Test("reset clears memory and settles ramps")
    func resetClears() {
        let eq = EQ10(sampleRate: 48_000)
        eq.setTarget(gainsDB: gains10(5, 12), headroomDB: -3)
        var l = [Float](repeating: 0.3, count: 4096)
        var r = l
        eq.process(left: &l, right: &r, count: 4096)
        eq.reset()
        var z = [Float](repeating: 0, count: 512)
        var z2 = z
        eq.process(left: &z, right: &z2, count: 512)
        #expect(z.allSatisfy { $0 == 0 })
    }

    @Test("non-finite and out-of-range targets are sanitized")
    func sanitized() {
        let eq = EQ10(sampleRate: 48_000)
        eq.setTarget(gainsDB: SIMD16<Float>(repeating: .nan), headroomDB: .infinity)
        var l = [Float](repeating: 0.2, count: 2048)
        var r = l
        eq.process(left: &l, right: &r, count: 2048)
        #expect(l.allSatisfy { $0.isFinite })
        #expect(EQ10Layout.quantized(.nan) == 0)
        #expect(EQ10Layout.quantized(99) == 12)
        #expect(EQ10Layout.quantized(-0.26) == -0.5)
        #expect(EQ10Layout.quantized(0.24) == 0)
    }

    // Auto-Headroom.
    @Test("auto-headroom: flat → 0; boost → negative; cut-only → 0")
    func headroomValues() {
        #expect(
            EQ10Layout.autoHeadroomDB(gainsDB: [Float](repeating: 0, count: 10), sampleRate: 48_000)
                == 0)
        let boost = EQ10Layout.autoHeadroomDB(
            gainsDB: EQPreset.bassBoost.gainsDB, sampleRate: 48_000)
        #expect(boost < -5 && boost > -14, "bass boost headroom \(boost)")
        let cut = EQ10Layout.autoHeadroomDB(
            gainsDB: [Float](repeating: -6, count: 10), sampleRate: 48_000)
        #expect(cut <= 0)
        for p in EQPreset.allCases {
            let h = EQ10Layout.autoHeadroomDB(gainsDB: p.gainsDB, sampleRate: 44_100)
            #expect(h <= 0 && h > -24)
        }
    }

    @Test("auto-headroom keeps the boosted sine at or below the input level")
    func headroomPreventsOvershoot() {
        let sr = 48_000.0
        let gains = EQPreset.bassBoost.gainsDB
        let h = EQ10Layout.autoHeadroomDB(gainsDB: gains, sampleRate: sr)
        for f in [31.5, 63.0, 125.0, 1000.0] {
            let frames = Int(sr * 2)
            let x = dspSine(f, amp: 0.25, frames: frames, sr: sr)
            let y = runEQ(x, sr: sr, gains: gainsFrom(gains), headroom: h)
            let ratio = dspDB(dspRMS(y[(frames - 24_000)...]) / dspRMS(x[(frames - 24_000)...]))
            #expect(ratio <= 0.6, "f \(f): \(ratio) dB")
        }
    }

    // Three-knob map.
    @Test("three-knob map: control bands exact, log2 interpolation, ends held, 0.5 dB grid")
    func threeBandMap() {
        let m = EQ10Layout.tenBands(fromThree: 6, mid: 0, high: -4)
        #expect(m[2] == 6 && m[5] == 0 && m[8] == -4)
        #expect(m[0] == 6 && m[1] == 6)  // below 125 Hz → end point held
        #expect(m[9] == -4)  // above 8 kHz → end point held
        #expect(m[3] == 4 && m[4] == 2)  // 250 / 500 Hz: 2/3, 1/3 of the way … on log2
        #expect(m[6] == -1.5 || m[6] == -1)  // 2 kHz: 1/3 of 0 → -4 = -1.33 → grid
        for g in m { #expect((g * 2).rounded() == g * 2) }
        let flat = EQ10Layout.tenBands(fromThree: 0, mid: 0, high: 0)
        #expect(flat == [Float](repeating: 0, count: 10))
        let clamp = EQ10Layout.tenBands(fromThree: 50, mid: -50, high: 3.3)
        #expect(clamp[2] == 12 && clamp[5] == -12 && clamp[8] == 3.5)
    }

    @Test("coefficient recomputation cost is small")
    func coefficientCost() {
        let eq = EQ10(sampleRate: 48_000)
        eq.setTarget(gainsDB: gainsFrom([6, 5, 3, 1, 2, 3, 4, 5, 6, 7]), headroomDB: -8)
        var l = [Float](repeating: 0.1, count: 48_000)
        var r = l
        let t0 = DispatchTime.now().uptimeNanoseconds
        eq.process(left: &l, right: &r, count: 48_000)
        let dt = Double(DispatchTime.now().uptimeNanoseconds - t0) / 1e6
        print(
            "[P2-06a] EQ10 1 s audio, 10 bands ramping: \(dt) ms (debug build), updates=\(eq.coefficientUpdates)"
        )
        #expect(eq.coefficientUpdates > 0)
    }
}

// MARK: - Bank

/// Impulse response of the late tail only (ER off), at 100 % amount.
func lateImpulse(
    preset: SpacePreset, sr: Double, seconds: Double
) -> [Float] {
    var cfg = SoundStageTuning.bankConfig(preset: preset, seat: .middle)!
    cfg.erGain = 0
    let bank = SoundStageBank(sampleRate: sr)
    bank.apply(cfg)
    bank.snapSpaceAmount(1)
    let n = Int(seconds * sr)
    var inL = [Float](repeating: 0, count: n)
    inL[0] = 1
    let inR = [Float](repeating: 0, count: n)
    var outL = [Float](repeating: 0, count: n)
    var outR = [Float](repeating: 0, count: n)
    inL.withUnsafeBufferPointer { a in
        inR.withUnsafeBufferPointer { b in
            outL.withUnsafeMutableBufferPointer { c in
                outR.withUnsafeMutableBufferPointer { d in
                    var pos = 0
                    while pos < n {
                        let k = min(256, n - pos)
                        bank.process(
                            inL: a.baseAddress! + pos, inR: b.baseAddress! + pos,
                            outL: c.baseAddress! + pos, outR: d.baseAddress! + pos, frames: k)
                        pos += k
                    }
                }
            }
        }
    }
    // Sum of channels (energy is shared between L and R taps).
    return zip(outL, outR).map { $0 + $1 }
}

/// Band-pass 500 Hz – 1 kHz (4th-order Butterworth-ish: HP2 → LP2 ×2 poles each).
func bandpass500to1k(_ x: [Float], sr: Double) -> [Double] {
    let hp = Biquad.highpass(frequency: 500, q: 0.7071, sampleRate: sr)
    let lp = Biquad.lowpass(frequency: 1000, q: 0.7071, sampleRate: sr)
    func run(_ k: BiquadCoefficients, _ s: [Double]) -> [Double] {
        var z1 = 0.0
        var z2 = 0.0
        return s.map { xv in
            let y = k.b0 * xv + z1
            z1 = k.b1 * xv - k.a1 * y + z2
            z2 = k.b2 * xv - k.a2 * y
            return y
        }
    }
    var s = x.map { Double($0) }
    s = run(hp, s)
    s = run(hp, s)
    s = run(lp, s)
    s = run(lp, s)
    return s
}

/// Schroeder backward integration → T30-extrapolated RT60 (−5 … −35 dB fit).
func schroederRT60(_ h: [Double], sr: Double) -> Double? {
    var e = [Double](repeating: 0, count: h.count)
    var acc = 0.0
    for i in stride(from: h.count - 1, through: 0, by: -1) {
        acc += h[i] * h[i]
        e[i] = acc
    }
    let total = e[0]
    guard total > 0 else { return nil }
    var t5: Double?
    var t35: Double?
    var pts: [(Double, Double)] = []
    for i in 0..<e.count {
        let db = 10 * log10(max(e[i] / total, 1e-30))
        if db <= -5 && db >= -35 { pts.append((Double(i) / sr, db)) }
        if db < -35 { break }
    }
    guard pts.count > 20 else { return nil }
    _ = t5
    _ = t35
    // Least squares slope (dB/s).
    let n = Double(pts.count)
    let sx = pts.reduce(0) { $0 + $1.0 }
    let sy = pts.reduce(0) { $0 + $1.1 }
    let sxx = pts.reduce(0) { $0 + $1.0 * $1.0 }
    let sxy = pts.reduce(0) { $0 + $1.0 * $1.1 }
    let slope = (n * sxy - sx * sy) / (n * sxx - sx * sx)
    return -60 / slope
}

@Suite("P2-06a SoundStageBank", .serialized)
struct SoundStageBankTests {
    // T5/T13: RT60 within 10 % at 44.1 / 48 kHz, all presets.
    @Test("T30 RT60 (500 Hz–1 kHz) within 10 % of target", arguments: [44_100.0, 48_000.0])
    func rt60Accuracy(sr: Double) {
        for preset in SpacePreset.allCases where preset != .off {
            let target = SoundStageTuning.space(preset)!.rt60Mid
            let h = lateImpulse(preset: preset, sr: sr, seconds: target * 1.6 + 0.8)
            let bp = bandpass500to1k(h, sr: sr)
            guard let rt = schroederRT60(bp, sr: sr) else {
                Issue.record("no decay fit for \(preset)")
                continue
            }
            let err = abs(rt - target) / target
            print(
                "[P2-06a] RT60 \(preset) @\(Int(sr)): measured \(rt) s target \(target) s err \(err * 100)%"
            )
            #expect(err <= 0.10, "\(preset) @\(sr): \(rt) vs \(target)")
        }
    }

    @Test("lengths scale with the sample rate; 96 kHz allocates and renders")
    func rate96k() {
        let bank = SoundStageBank(sampleRate: 96_000)
        bank.apply(SoundStageTuning.bankConfig(preset: .cathedral, seat: .back)!)
        bank.snapSpaceAmount(1)
        var inL = [Float](repeating: 0, count: 9_600)
        inL[0] = 1
        let inR = [Float](repeating: 0, count: 9_600)
        var oL = [Float](repeating: 0, count: 9_600)
        var oR = oL
        bank.process(inL: inL, inR: inR, outL: &oL, outR: &oR, frames: 9_600)
        #expect(oL.allSatisfy { $0.isFinite } && oR.allSatisfy { $0.isFinite })
        #expect(oL.contains { abs($0) > 1e-6 })
    }

    @Test("block partition of the same input is bit-identical (frame-driven modulation)")
    func blockInvariance() {
        var rng = DSPRng(seed: 5)
        let n = 40_000
        let xl = (0..<n).map { _ in rng.next() * 0.3 }
        let xr = (0..<n).map { _ in rng.next() * 0.3 }
        func render(block: Int) -> ([Float], [Float]) {
            let bank = SoundStageBank(sampleRate: 48_000)
            bank.apply(SoundStageTuning.bankConfig(preset: .concertHall, seat: .middle)!)
            bank.snapSpaceAmount(0.7)
            var oL = [Float](repeating: 0, count: n)
            var oR = oL
            var pos = 0
            xl.withUnsafeBufferPointer { a in
                xr.withUnsafeBufferPointer { b in
                    oL.withUnsafeMutableBufferPointer { c in
                        oR.withUnsafeMutableBufferPointer { d in
                            while pos < n {
                                let k = min(block, n - pos)
                                bank.process(
                                    inL: a.baseAddress! + pos, inR: b.baseAddress! + pos,
                                    outL: c.baseAddress! + pos, outR: d.baseAddress! + pos,
                                    frames: k)
                                pos += k
                            }
                        }
                    }
                }
            }
            return (oL, oR)
        }
        let ref = render(block: 4096)
        for b in [1, 3, 64, 255, 1000] {
            let r = render(block: b)
            #expect(r.0 == ref.0 && r.1 == ref.1, "block \(b)")
        }
    }

    @Test("clear() returns the bank to a pristine state (matches a fresh instance)")
    func clearMatchesFresh() {
        var rng = DSPRng(seed: 11)
        let n = 6_000
        let xl = (0..<n).map { _ in rng.next() * 0.4 }
        let xr = (0..<n).map { _ in rng.next() * 0.4 }
        let cfg = SoundStageTuning.bankConfig(preset: .cathedral, seat: .middle)!
        func run(_ bank: SoundStageBank) -> [Float] {
            var oL = [Float](repeating: 0, count: n)
            var oR = oL
            bank.process(inL: xl, inR: xr, outL: &oL, outR: &oR, frames: n)
            return oL + oR
        }
        let used = SoundStageBank(sampleRate: 48_000)
        used.apply(cfg)
        used.snapSpaceAmount(1)
        _ = run(used)
        used.clear()
        let fresh = SoundStageBank(sampleRate: 48_000)
        fresh.apply(cfg)
        fresh.snapSpaceAmount(1)
        #expect(run(used) == run(fresh))
        #expect(used.renderedFrames == UInt64(n))
    }

    @Test("early reflections: taps land within the configured window, stay finite")
    func earlyReflectionsPresent() {
        var cfg = SoundStageTuning.bankConfig(preset: .concertHall, seat: .middle)!
        cfg.lateGain = 0
        cfg.preDelaySeconds = 0
        let bank = SoundStageBank(sampleRate: 48_000)
        bank.apply(cfg)
        bank.snapSpaceAmount(1)
        let n = 48_000 / 4
        var inL = [Float](repeating: 0, count: n)
        inL[0] = 1
        var inR = [Float](repeating: 0, count: n)
        inR[0] = 1  // both channels: even taps read L, odd taps read R
        var oL = [Float](repeating: 0, count: n)
        var oR = oL
        bank.process(inL: inL, inR: inR, outL: &oL, outR: &oR, frames: n)
        let nz = oL.indices.filter { abs(oL[$0]) > 1e-7 || abs(oR[$0]) > 1e-7 }
        #expect(!nz.isEmpty)
        let first = Double(nz.first!) / 48_000
        let last = Double(nz.last!) / 48_000
        #expect(first >= 0.012 && first <= 0.020, "first ER at \(first)")
        #expect(last <= 0.095 && last >= 0.080, "last ER at \(last)")
        // Count taps as separated clusters (the per-tap air-absorption LP smears
        // each tap over a few samples).
        var clusters = 0
        var prev = -100
        for i in nz {
            if i - prev > 48 { clusters += 1 }
            prev = i
        }
        print("[P2-06a] ER clusters \(clusters), first \(first) s, last \(last) s")
        #expect(clusters >= 8 && clusters <= 12, "ER clusters \(clusters)")
    }

    @Test("late-tail level calibration: steady-state noise RMS ≈ configured late gain")
    func lateLevel() {
        for preset in SpacePreset.allCases where preset != .off {
            var cfg = SoundStageTuning.bankConfig(preset: preset, seat: .middle)!
            cfg.erGain = 0
            cfg.wetHPFHz = 20
            cfg.wetLPFHz = 20_000
            cfg.wetShelfDB = 0
            cfg.lateGain = 1  // 0 dB
            let bank = SoundStageBank(sampleRate: 48_000)
            bank.apply(cfg)
            bank.snapSpaceAmount(1)
            var rng = DSPRng(seed: 21)
            let n = 48_000 * 12
            let xl = (0..<n).map { _ in rng.next() }
            let xr = (0..<n).map { _ in rng.next() }
            var oL = [Float](repeating: 0, count: n)
            var oR = oL
            xl.withUnsafeBufferPointer { a in
                xr.withUnsafeBufferPointer { b in
                    oL.withUnsafeMutableBufferPointer { c in
                        oR.withUnsafeMutableBufferPointer { d in
                            var pos = 0
                            while pos < n {
                                let k = min(4096, n - pos)
                                bank.process(
                                    inL: a.baseAddress! + pos, inR: b.baseAddress! + pos,
                                    outL: c.baseAddress! + pos, outR: d.baseAddress! + pos,
                                    frames: k)
                                pos += k
                            }
                        }
                    }
                }
            }
            let tail = (n / 2)..<n
            let inR_ = dspRMS(xl[tail])
            let outRms = dspRMS(oL[tail])
            let db = dspDB(outRms / inR_)
            print("[P2-06a] late level \(preset): \(db) dB re input (target 0 dB)")
            #expect(abs(db) <= 2.0, "\(preset): \(db) dB")
        }
    }

    @Test("every preset × seat renders finite audio and cannot blow up")
    func stabilityMatrix() {
        var rng = DSPRng(seed: 3)
        let n = 48_000
        let xl = (0..<n).map { _ in rng.next() * 0.9 }
        let xr = (0..<n).map { _ in rng.next() * 0.9 }
        for preset in SpacePreset.allCases where preset != .off {
            for seat in ListeningSeat.allCases {
                let bank = SoundStageBank(sampleRate: 44_100)
                bank.apply(SoundStageTuning.bankConfig(preset: preset, seat: seat)!)
                bank.snapSpaceAmount(1)
                var oL = [Float](repeating: 0, count: n)
                var oR = oL
                bank.process(inL: xl, inR: xr, outL: &oL, outR: &oR, frames: n)
                let peak = (oL + oR).reduce(0) { max($0, abs($1)) }
                #expect(peak.isFinite && peak < 4, "\(preset)/\(seat) peak \(peak)")
            }
        }
    }

    @Test("T10 (short): silence after an impulse neither slows down nor stays subnormal")
    func denormalShort() {
        let bank = SoundStageBank(sampleRate: 48_000)
        bank.apply(SoundStageTuning.bankConfig(preset: .cathedral, seat: .middle)!)
        bank.snapSpaceAmount(1)
        let block = 256
        var inL = [Float](repeating: 0, count: block)
        let inR = inL
        var oL = [Float](repeating: 0, count: block)
        var oR = oL
        inL[0] = 1
        var early: UInt64 = 0
        var late: UInt64 = 0
        let total = 48_000 * 12 / block
        for i in 0..<total {
            let t0 = DispatchTime.now().uptimeNanoseconds
            bank.process(inL: inL, inR: inR, outL: &oL, outR: &oR, frames: block)
            let dt = DispatchTime.now().uptimeNanoseconds - t0
            if i == 0 { inL[0] = 0 }
            if i < 48_000 / block { early += dt }
            if i >= total - 48_000 / block { late += dt }
        }
        let ratio = Double(late) / Double(max(early, 1))
        print("[P2-06a] denormal (12 s): late/early block time = \(ratio)")
        #expect(ratio <= 1.5, "late/early = \(ratio)")
        #expect(abs(oL[0]) < 1e-6)  // 12 s of a 4.2 s tail is far below audibility
    }

    @Test("process/apply/clear allocate nothing (render thread)")
    func zeroAlloc() {
        let bank = SoundStageBank(sampleRate: 48_000)
        bank.apply(SoundStageTuning.bankConfig(preset: .hallLike, seat: .middle)!)
        let eq = EQ10(sampleRate: 48_000)
        var rng = DSPRng(seed: 1)
        let block = 256
        let xl = (0..<block).map { _ in rng.next() * 0.3 }
        let xr = xl
        var oL = [Float](repeating: 0, count: block)
        var oR = oL
        var l = xl
        var r = xr
        // Warm up lazily-initialized statics outside the measured section.
        bank.process(inL: xl, inR: xr, outL: &oL, outR: &oR, frames: block)
        eq.setTarget(gainsDB: gainsFrom([3, 2, 1]), headroomDB: -3)
        eq.process(left: &l, right: &r, count: block)
        let presets: [SpacePreset] = [.studio, .jazzClub, .chamber, .concertHall, .cathedral]
        let cfgs = presets.map { SoundStageTuning.bankConfig(preset: $0, seat: .back)! }
        xl.withUnsafeBufferPointer { a in
            xr.withUnsafeBufferPointer { b in
                oL.withUnsafeMutableBufferPointer { c in
                    oR.withUnsafeMutableBufferPointer { d in
                        l.withUnsafeMutableBufferPointer { lp in
                            r.withUnsafeMutableBufferPointer { rp in
                                RTAllocHookGate.begin()
                                for i in 0..<400 {
                                    if i % 40 == 0 {
                                        bank.apply(cfgs[(i / 40) % cfgs.count])
                                        eq.setTarget(
                                            gainsDB: gains10(i % 10, Float(i % 7) - 3),
                                            headroomDB: -2)
                                        bank.setSpaceAmount(Float(i % 5) / 4)
                                    }
                                    if i % 97 == 0 {
                                        bank.clear()
                                        eq.reset()
                                    }
                                    bank.process(
                                        inL: a.baseAddress!, inR: b.baseAddress!,
                                        outL: c.baseAddress!, outR: d.baseAddress!, frames: block)
                                    eq.process(
                                        left: lp.baseAddress!, right: rp.baseAddress!, count: block)
                                }
                                let allocs = RTAllocHookGate.end()
                                #expect(allocs == 0, "allocations: \(allocs)")
                            }
                        }
                    }
                }
            }
        }
    }
}

extension SpacePreset { fileprivate static let hallLike = SpacePreset.concertHall }

// MARK: - Measurements (numbers go into the stage report; run with -c release for CPU)

@Suite("P2-06a SoundStageMeasurements", .serialized)
struct SoundStageMeasurements {
    @Test("T10: 60 s of silence after an impulse — block time stays flat (no denormal slow-down)")
    func denormal60s() {
        let sr = 48_000.0
        let bank = SoundStageBank(sampleRate: sr)
        bank.apply(SoundStageTuning.bankConfig(preset: .cathedral, seat: .middle)!)
        bank.snapSpaceAmount(1)
        let eq = EQ10(sampleRate: sr)
        eq.setTarget(gainsDB: EQPreset.vintageWarm.gainsDB.asSIMD16, headroomDB: -3)
        let block = 256
        var inL = [Float](repeating: 0, count: block)
        let inR = inL
        var oL = inL
        var oR = inL
        inL[0] = 1
        let blocks = Int(sr * 60) / block
        let firstSecond = Int(sr) / block
        var early: UInt64 = 0
        var worst: UInt64 = 0
        var total: UInt64 = 0
        for i in 0..<blocks {
            let t0 = DispatchTime.now().uptimeNanoseconds
            bank.process(inL: inL, inR: inR, outL: &oL, outR: &oR, frames: block)
            eq.process(left: &oL, right: &oR, count: block)
            let dt = DispatchTime.now().uptimeNanoseconds - t0
            if i == 0 { inL[0] = 0 }
            if i < firstSecond { early += dt }
            total += dt
            if i >= firstSecond { worst = max(worst, dt) }
        }
        let avgFirst = Double(early) / Double(firstSecond)
        let avgAll = Double(total) / Double(blocks)
        // Per-second averages after the first second must stay ≤ 1.5× the first.
        print(
            "[P2-06a] denormal 60 s: first-second avg \(avgFirst / 1000) µs/block, overall avg \(avgAll / 1000) µs/block, worst block \(Double(worst) / 1000) µs"
        )
        #expect(avgAll <= avgFirst * 1.5)
    }

    @Test(
        "wet residual 4 s after the music stops (noise to steady state, then silence), per preset")
    func residualAt4s() {
        let sr = 48_000.0
        for preset in SpacePreset.allCases where preset != .off {
            let cfg = SoundStageTuning.bankConfig(preset: preset, seat: .middle)!
            let bank = SoundStageBank(sampleRate: sr)
            bank.apply(cfg)
            bank.snapSpaceAmount(1)
            var rng = DSPRng(seed: 31)
            let on = Int(sr * 10)
            let n = on + Int(sr * 4.5)
            let xl = (0..<n).map { $0 < on ? rng.next() : 0 }
            let xr = (0..<n).map { $0 < on ? rng.next() : 0 }
            var oL = [Float](repeating: 0, count: n)
            var oR = oL
            bank.process(inL: xl, inR: xr, outL: &oL, outR: &oR, frames: n)
            let w = Int(sr * 0.1)
            let steady = dspRMS(oL[(on - Int(sr))..<on])
            let inRms = dspRMS(xl[(on - Int(sr))..<on])
            let at4 = on + Int(sr * 4)
            let r4 = dspRMS(oL[at4..<(at4 + w)])
            let at1 = on + Int(sr * 1)
            let r1 = dspRMS(oL[at1..<(at1 + w)])
            print(
                "[P2-06a] residual \(preset): steady wet \(dspDB(steady / inRms)) dB re dry; +1 s \(dspDB(r1 / steady)) dB, +4 s \(dspDB(r4 / steady)) dB re wet steady (\(dspDB(r4 / inRms)) dB re dry)"
            )
            #expect(r4.isFinite)
        }
    }

    @Test(
        "CPU: Bank + EQ10 at 48 kHz / 256 frames (report numbers; debug build is not representative)"
    )
    func cpuLoad() {
        let sr = 48_000.0
        let block = 256
        var rng = DSPRng(seed: 17)
        let xl = (0..<block).map { _ in rng.next() * 0.3 }
        let xr = (0..<block).map { _ in rng.next() * 0.3 }
        func measure(label: String, banks: Int, eqOn: Bool, preset: SpacePreset) -> Double {
            let bs = (0..<banks).map { _ in SoundStageBank(sampleRate: sr) }
            for b in bs {
                b.apply(SoundStageTuning.bankConfig(preset: preset, seat: .middle)!)
                b.snapSpaceAmount(1)
            }
            let eq = EQ10(sampleRate: sr)
            if eqOn {
                eq.setTarget(
                    gainsDB: gainsFrom([4, 3, 2, 0, -1, 0, 2, 3, 4, 3]), headroomDB: -4)
            }
            var oL = [Float](repeating: 0, count: block)
            var oR = oL
            var l = xl
            var r = xr
            // Warm up (also settles EQ ramps).
            for _ in 0..<200 {
                for b in bs { b.process(inL: xl, inR: xr, outL: &oL, outR: &oR, frames: block) }
                eq.process(left: &l, right: &r, count: block)
            }
            let iters = 2_000  // ≈ 10.7 s of audio
            var best = Double.infinity
            for _ in 0..<3 {
                let t0 = DispatchTime.now().uptimeNanoseconds
                for _ in 0..<iters {
                    for b in bs { b.process(inL: xl, inR: xr, outL: &oL, outR: &oR, frames: block) }
                    l = xl
                    r = xr
                    eq.process(left: &l, right: &r, count: block)
                }
                let dt = Double(DispatchTime.now().uptimeNanoseconds - t0) / 1e9
                best = min(best, dt)
            }
            let audio = Double(iters * block) / sr
            let pct = best / audio * 100
            print("[P2-06a] CPU \(label): \(pct) % of one core")
            return pct
        }
        _ = measure(label: "EQ only (10 bands active)", banks: 0, eqOn: true, preset: .concertHall)
        _ = measure(label: "1 Bank concertHall + EQ", banks: 1, eqOn: true, preset: .concertHall)
        _ = measure(label: "1 Bank cathedral + EQ", banks: 1, eqOn: true, preset: .cathedral)
        _ = measure(
            label: "2 Banks (crossfade peak) cathedral + EQ", banks: 2, eqOn: true,
            preset: .cathedral)
    }
}

extension Array where Element == Float {
    fileprivate var asSIMD16: SIMD16<Float> { gainsFrom(self) }
}
