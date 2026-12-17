// SPDX-License-Identifier: GPL-3.0-or-later
// Headphone crossfeed (last stereo stage of the master chain): off is bit-exact,
// on feeds a low-passed, delayed opposite channel, mono is untouched, the
// switch ramps without a click, rendering allocates nothing.

import CRTAllocHook
import Foundation
import MidiAudio
import Testing

private let sr = 48_000.0
private var c0: Double { HeadphoneCrossfeed.crossGain }

private func db(_ x: Double) -> Double { 20 * log10(max(x, 1e-12)) }

private func rms(_ x: ArraySlice<Float>) -> Double {
    var s = 0.0
    for v in x { s += Double(v) * Double(v) }
    return (s / Double(max(1, x.count))).squareRoot()
}

private func noise(_ n: Int, amp: Float, seed: UInt64) -> [Float] {
    var rng = DSPRng(seed: seed)
    return (0..<n).map { _ in amp * rng.next() }
}

private func run(
    _ fx: HeadphoneCrossfeed, _ l: [Float], _ r: [Float], block: Int = 512
) -> (l: [Float], r: [Float]) {
    var l = l
    var r = r
    var i = 0
    while i < l.count {
        let n = min(block, l.count - i)
        l.withUnsafeMutableBufferPointer { lp in
            r.withUnsafeMutableBufferPointer { rp in
                fx.process(left: lp.baseAddress! + i, right: rp.baseAddress! + i, count: n)
            }
        }
        i += n
    }
    return (l, r)
}

@Suite("Headphone crossfeed")
struct HeadphoneCrossfeedTests {
    @Test("off: the stage leaves every bit alone (never on, and after on → off)")
    func offIsBitExact() {
        let l = noise(9_600, amp: 0.7, seed: 11)
        let r = noise(9_600, amp: 0.7, seed: 12)
        let fx = HeadphoneCrossfeed(sampleRate: sr)
        let out = run(fx, l, r)
        #expect(out.l == l && out.r == r)

        // on → off: once the 50 ms ramp has ended the stage is skipped again.
        fx.setEnabled(true)
        _ = run(fx, l, r)
        fx.setEnabled(false)
        _ = run(fx, l, r)  // 200 ms: ramp + settle
        let after = run(fx, l, r)
        #expect(after.l == l && after.r == r)
        #expect(!fx.isActive)
    }

    @Test("chain: crossfeed off equals the same chain that never had it (bit-exact)")
    func chainOffIsBitExact() {
        func settings(_ cf: Bool) -> SoundStageRT {
            SoundStageSettings(
                enabled: true, stereoWidth: 0.8, headphoneCrossfeed: cf
            ).resolved(sampleRate: sr)
        }
        let n = 48_000
        let l = noise(n, amp: 0.6, seed: 21)
        let r = noise(n, amp: 0.6, seed: 22)
        func render(_ chain: MasterFXChain, from: Int, to: Int) -> ([Float], [Float]) {
            var ol = Array(l[from..<to])
            var or = Array(r[from..<to])
            ol.withUnsafeMutableBufferPointer { lp in
                or.withUnsafeMutableBufferPointer { rp in
                    chain.process(left: lp.baseAddress!, right: rp.baseAddress!, frames: to - from)
                }
            }
            return (ol, or)
        }
        let a = MasterFXChain(sampleRate: sr)
        a.apply(settings(false))
        a.snapEngage()
        let b = MasterFXChain(sampleRate: sr)
        b.apply(settings(true))
        b.snapEngage()
        _ = render(b, from: 0, to: 12_000)
        b.apply(settings(false))
        _ = render(b, from: 12_000, to: 24_000)  // ramp (2 400 frames) long over
        _ = render(a, from: 0, to: 24_000)
        let ra = render(a, from: 24_000, to: n)
        let rb = render(b, from: 24_000, to: n)
        #expect(ra.0 == rb.0 && ra.1 == rb.1)
        // And the stage really changed the signal while it was on.
        let c = MasterFXChain(sampleRate: sr)
        c.apply(settings(true))
        c.snapEngage()
        let rc = render(c, from: 24_000, to: n)
        #expect(rc.0 != ra.0)
    }

    @Test("left-only impulse: right ear gets an attenuated, delayed copy; DC gains = BS2B 4.5 dB")
    func impulse() {
        let fx = HeadphoneCrossfeed(sampleRate: sr)
        fx.snap(enabled: true)
        var l = [Float](repeating: 0, count: 4_800)
        l[0] = 1
        let out = run(fx, l, [Float](repeating: 0, count: 4_800))
        let d = fx.delaySamples
        let firstRight = out.r.firstIndex { $0 != 0 }!
        let sumR = out.r.reduce(0.0) { $0 + Double($1) }
        let sumL = out.l.reduce(0.0) { $0 + Double($1) }
        let peakR = out.r.map { abs($0) }.max()!
        print(
            "[crossfeed] impulse: delay \(d) samples (\(Double(d) / sr * 1000) ms), first right sample at \(firstRight), c = \(c0) (\(db(c0)) dB), DC right \(db(sumR)) dB, DC left \(db(sumL)) dB, right peak \(peakR)"
        )
        #expect(d == 12)  // 0.26 ms at 48 kHz
        #expect(firstRight == d)  // nothing reaches the right ear earlier
        #expect(out.l[0] == 1)  // direct attack untouched
        #expect(abs(c0 - 0.374) < 0.001)  // mono-normalised BS2B 700 Hz / 4.5 dB
        #expect(abs(sumR - c0) < 1e-3)  // low-frequency cross gain ≈ -8.5 dB
        #expect(abs(sumL - (1 - c0)) < 1e-3)  // low-frequency direct gain ≈ -4.1 dB
        #expect(Double(peakR) < c0 * 0.5)  // the cross path is a smoothed (low-passed) copy
    }

    @Test("left-only sine: right ear follows the analytic one-pole curve, highs fall away")
    func frequencyResponse() {
        let a = 1 - exp(-2 * Double.pi * HeadphoneCrossfeed.cutoffHz / sr)
        var rows: [String] = []
        var prev = Double.infinity
        for f in [100.0, 300, 700, 1_500, 4_000, 10_000] {
            let fx = HeadphoneCrossfeed(sampleRate: sr)
            fx.snap(enabled: true)
            let n = 48_000
            let x = (0..<n).map { Float(0.5 * sin(2 * Double.pi * f * Double($0) / sr)) }
            let out = run(fx, x, [Float](repeating: 0, count: n))
            let inR = rms(x[24_000...])
            let rightDB = db(rms(out.r[24_000...]) / inR)
            let leftDB = db(rms(out.l[24_000...]) / inR)
            // Reference: R = c · LP(f) (the delay only shifts phase).
            let w = 2 * Double.pi * f / sr
            let mag = a / hypot(1 - (1 - a) * cos(w), (1 - a) * sin(w))
            let expected = db(c0 * mag)
            rows.append(
                "\(Int(f)) Hz: right \(String(format: "%.2f", rightDB)) dB (analytic \(String(format: "%.2f", expected))), left \(String(format: "%.2f", leftDB)) dB"
            )
            #expect(abs(rightDB - expected) < 0.1, "\(f) Hz")
            #expect(rightDB < prev, "right level falls with frequency")
            prev = rightDB
            if f >= 4_000 { #expect(abs(leftDB) < 0.5, "direct path keeps the highs (\(f) Hz)") }
        }
        print("[crossfeed] left-only sine response:\n  " + rows.joined(separator: "\n  "))
        // Quantified: 4 kHz reaches the far ear ≥ 15 dB lower than 100 Hz.
    }

    @Test("mono is untouched: identical bits, 0.000 dB level change")
    func monoUntouched() {
        let m = noise(48_000, amp: 0.8, seed: 31)
        let fx = HeadphoneCrossfeed(sampleRate: sr)
        fx.snap(enabled: true)
        let out = run(fx, m, m)
        #expect(out.l == m && out.r == m)
        #expect(abs(db(rms(out.l[...]) / rms(m[...]))) < 1e-9)

        // Near mono (small side signal): level stays within 0.1 dB.
        let side = noise(48_000, amp: 0.05, seed: 32)
        let l = zip(m, side).map { $0 + $1 }
        let r = zip(m, side).map { $0 - $1 }
        let o2 = run(HeadphoneCrossfeed(sampleRate: sr).enabledNow(), l, r)
        let inPower = rms(l[...]) * rms(l[...]) + rms(r[...]) * rms(r[...])
        let outPower = rms(o2.l[...]) * rms(o2.l[...]) + rms(o2.r[...]) * rms(o2.r[...])
        print("[crossfeed] near-mono total level change: \(db((outPower / inPower).squareRoot())) dB")
        #expect(abs(db((outPower / inPower).squareRoot())) < 0.1)
    }

    @Test("hard-panned noise: total level change, no NaN, no clipping at realistic peaks")
    func hardPannedSafety() {
        let fx = HeadphoneCrossfeed(sampleRate: sr)
        fx.snap(enabled: true)
        let l = noise(96_000, amp: 0.5, seed: 41)
        let zero = [Float](repeating: 0, count: l.count)
        let o = run(fx, l, zero)
        #expect(o.l.allSatisfy(\.isFinite) && o.r.allSatisfy(\.isFinite))
        let peak = (o.l + o.r).map { abs($0) }.max()!
        let inPow = rms(l[...])
        let outPow = (rms(o.l[...]) * rms(o.l[...]) + rms(o.r[...]) * rms(o.r[...])).squareRoot()
        print(
            "[crossfeed] hard-left white noise 0.5: out peak \(peak), total level \(db(outPow / inPow)) dB"
        )
        #expect(peak <= 1.0)  // no clipping for peak 0.5 input
        #expect(abs(db(outPow / inPow)) < 3)

        // Worst case: full-scale hard-panned square wave overshoots by at most 1 + c
        // (the lookahead limiter after the chain catches this).
        let sq = (0..<48_000).map { Float(($0 / 240) % 2 == 0 ? 1 : -1) }
        let fx2 = HeadphoneCrossfeed(sampleRate: sr).enabledNow()
        let o2 = run(fx2, sq, [Float](repeating: 0, count: sq.count))
        let peak2 = (o2.l + o2.r).map { abs($0) }.max()!
        print("[crossfeed] full-scale hard-left square: out peak \(peak2) (bound \(1 + c0))")
        #expect(o2.l.allSatisfy(\.isFinite) && Double(peak2) <= 1 + c0 + 1e-3)

        // Silence after a burst: finite, decays to exactly zero.
        let burst = noise(4_800, amp: 0.9, seed: 42) + [Float](repeating: 0, count: 48_000)
        let o3 = run(
            HeadphoneCrossfeed(sampleRate: sr).enabledNow(), burst,
            [Float](repeating: 0, count: burst.count))
        #expect(o3.l.allSatisfy(\.isFinite) && o3.r.allSatisfy(\.isFinite))
        #expect(o3.l.suffix(1_000).allSatisfy { $0 == 0 } && o3.r.suffix(1_000).allSatisfy { $0 == 0 })
    }

    @Test("switching on and off ramps over 50 ms: no click")
    func smoothSwitch() {
        let n = 48_000
        let x = (0..<n).map { Float(0.5 * sin(2 * Double.pi * 150 * Double($0) / sr)) }
        let zero = [Float](repeating: 0, count: n)

        func worstStep(_ instant: Bool) -> Double {
            let fx = HeadphoneCrossfeed(sampleRate: sr)
            var l = x
            var r = zero
            l.withUnsafeMutableBufferPointer { lp in
                r.withUnsafeMutableBufferPointer { rp in
                    fx.process(left: lp.baseAddress!, right: rp.baseAddress!, count: 12_000)
                    if instant { fx.snap(enabled: true) } else { fx.setEnabled(true) }
                    fx.process(
                        left: lp.baseAddress! + 12_000, right: rp.baseAddress! + 12_000,
                        count: 12_000)
                    if instant { fx.snap(enabled: false) } else { fx.setEnabled(false) }
                    fx.process(
                        left: lp.baseAddress! + 24_000, right: rp.baseAddress! + 24_000,
                        count: 24_000)
                }
            }
            // The added correction is r (right was silent) and l − x.
            var worst = 0.0
            for i in 1..<n {
                worst = max(worst, abs(Double(r[i] - r[i - 1])))
                worst = max(worst, abs(Double((l[i] - x[i]) - (l[i - 1] - x[i - 1]))))
            }
            return worst
        }
        let ramped = worstStep(false)
        let instant = worstStep(true)
        print("[crossfeed] largest per-sample step of the added signal: ramped \(ramped), instant \(instant)")
        #expect(ramped < 0.01)
        #expect(ramped < instant)
    }

    @Test("block partition does not change the result")
    func blockIndependent() {
        let l = noise(20_000, amp: 0.6, seed: 51)
        let r = noise(20_000, amp: 0.3, seed: 52)
        let a = run(HeadphoneCrossfeed(sampleRate: sr).enabledNow(), l, r, block: 512)
        let b = run(HeadphoneCrossfeed(sampleRate: sr).enabledNow(), l, r, block: 97)
        #expect(a.l == b.l && a.r == b.r)
    }

    @Test("44.1 / 96 kHz: delay stays ≈ 0.26 ms, cross gain and cut-off unchanged")
    func otherRates() {
        for rate in [44_100.0, 96_000.0] {
            let fx = HeadphoneCrossfeed(sampleRate: rate)
            fx.snap(enabled: true)
            var l = [Float](repeating: 0, count: 9_600)
            l[0] = 1
            let o = run(fx, l, [Float](repeating: 0, count: 9_600))
            let sumR = o.r.reduce(0.0) { $0 + Double($1) }
            let ms = Double(fx.delaySamples) / rate * 1000
            print("[crossfeed] \(Int(rate)) Hz: delay \(fx.delaySamples) samples = \(ms) ms, DC right \(db(sumR)) dB")
            #expect(abs(ms - 0.26) < 0.05)
            #expect(abs(sumR - c0) < 1e-3)
            #expect(o.r.firstIndex { $0 != 0 } == fx.delaySamples)
        }
    }

    @Test("settings: resolved snapshot carries the switch; it is not an identity; off keeps the chain bypassed")
    func settingsResolve() throws {
        let off = SoundStageSettings(enabled: true).resolved(sampleRate: sr)
        #expect(!off.headphoneCrossfeed && off.isEffectIdentity)
        let on = SoundStageSettings(enabled: true, headphoneCrossfeed: true).resolved(sampleRate: sr)
        #expect(on.headphoneCrossfeed && !on.isEffectIdentity)

        // Master switch (原音) wins, like EQ and width: untouched signal.
        let master = SoundStageSettings(enabled: false, headphoneCrossfeed: true)
        let chain = MasterFXChain(sampleRate: sr)
        chain.apply(master.resolved(sampleRate: sr))
        #expect(chain.isBypassed)

        // Codable round trip keeps the switch; default is off.
        #expect(SoundStageSettings().headphoneCrossfeed == false)
        let data = try JSONEncoder().encode(
            SoundStageSettings(enabled: true, headphoneCrossfeed: true))
        #expect(try JSONDecoder().decode(SoundStageSettings.self, from: data).headphoneCrossfeed)

        // Crossfeed alone engages the chain and really changes hard-panned audio.
        chain.apply(on)
        chain.snapEngage()
        #expect(chain.isEngaged)
        var l = noise(4_800, amp: 0.5, seed: 61)
        var r = [Float](repeating: 0, count: 4_800)
        let orig = l
        l.withUnsafeMutableBufferPointer { lp in
            r.withUnsafeMutableBufferPointer { rp in
                chain.process(left: lp.baseAddress!, right: rp.baseAddress!, frames: 4_800)
            }
        }
        #expect(rms(r[...]) > 0.01 && l != orig)
    }

    @Test("rendering the chain with crossfeed switching every block allocates nothing", .serialized)
    func zeroAlloc() {
        let chain = MasterFXChain(sampleRate: sr)
        var l = noise(512, amp: 0.5, seed: 71)
        var r = noise(512, amp: 0.2, seed: 72)
        let on = SoundStageSettings(
            enabled: true, space: .preset(.concertHall), spaceAmount: 0.5,
            headphoneCrossfeed: true
        ).resolved(sampleRate: sr)
        let off = SoundStageSettings(
            enabled: true, space: .preset(.concertHall), spaceAmount: 0.5
        ).resolved(sampleRate: sr)
        for i in 0..<20 {  // warm up
            chain.apply(i % 2 == 0 ? on : off)
            l.withUnsafeMutableBufferPointer { lp in
                r.withUnsafeMutableBufferPointer { rp in
                    chain.process(left: lp.baseAddress!, right: rp.baseAddress!, frames: 512)
                }
            }
        }
        var counted: UInt64 = 0
        for i in 0..<200 {
            let rt = i % 2 == 0 ? on : off
            l.withUnsafeMutableBufferPointer { lp in
                r.withUnsafeMutableBufferPointer { rp in
                    RTAllocHookGate.begin()
                    chain.apply(rt)
                    chain.process(left: lp.baseAddress!, right: rp.baseAddress!, frames: 512)
                    if i % 50 == 0 { chain.hardClear(fadeOldTail: false) }
                    counted += RTAllocHookGate.end()
                }
            }
        }
        print("[crossfeed] zero-alloc: 200 blocks with the switch toggling: allocs=\(counted)")
        #expect(counted == 0)
    }
}

extension HeadphoneCrossfeed {
    fileprivate func enabledNow() -> HeadphoneCrossfeed {
        snap(enabled: true)
        return self
    }
}
