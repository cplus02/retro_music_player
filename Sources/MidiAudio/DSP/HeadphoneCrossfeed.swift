// SPDX-License-Identifier: GPL-3.0-or-later
// Headphone crossfeed: the last stereo stage of the master chain (after width
// and trim, before the engage mix, so the limiter that follows the chain sees
// the final signal).
//
// Why: old game music often hard-pans instruments to one side. On speakers
// each ear hears both speakers; on headphones the left ear hears only the left
// channel, which sounds "inside the head" and tires the listener. Crossfeed
// mixes a little low-passed, slightly delayed opposite channel into each ear.
//
// Method (Bauer 1961 / Linkwitz / Chu Moy / Meier family; BS2B numbers):
//   lpL, lpR = one-pole low-pass of L, R (fc = 700 Hz)
//   s        = z^-D (lpR - lpL)            D = 0.26 ms (interaural time delay)
//   outL     = L + c * s
//   outR     = R - c * s
// i.e. each ear gets  own - c·LP(own) + c·LP(other, delayed):  the low-passed,
// delayed opposite channel is added and the same low band of the own channel
// is taken out. Consequences:
//   - L == R (mono / centre) is untouched, bit for bit, at every frequency
//     (the correction depends only on the left/right difference).
//   - Low-frequency channel separation drops to (1 - 2c) of the original;
//     above ~1.5 kHz the channels stay separate (head shadow).
//   - It is linear and uses only 1 delay line and 2 one-pole filters.
//
// Parameters:
//   - fc = 700 Hz and feed level = 4.5 dB (direct minus cross at low
//     frequency) are the BS2B library defaults (BS2B_DEFAULT_CLEVEL,
//     libbs2b bs2b.h). With BS2B's own gain normalisation the low-frequency
//     direct / cross gains are 0.626 / 0.374; here c = 0.374 is derived from
//     the same formula, so the mono level is exactly preserved.
//   - D = 0.26 ms: Woodworth interaural time difference, a/c·(θ + sin θ) with
//     head radius a = 8.75 cm, c = 343 m/s, θ = 30° (the usual speaker angle).
//     BS2B itself has no delay; Linkwitz and Meier crossfeeds use ~0.25–0.3 ms.
//
// Toggling: the amount ramps linearly over 50 ms (0 ↔ 1), so a switch never
// clicks. Settled at 0 the stage is skipped entirely (output bit-exact,
// zero cost); its state is cleared when it is switched on again.
//
// Real-time rules: everything is allocated in `init`; `process`, `setEnabled`,
// `snap` and `reset` are allocation-free and lock-free.
import Foundation

public final class HeadphoneCrossfeed: @unchecked Sendable {
    public static let cutoffHz = 700.0
    public static let feedDB = 4.5
    public static let delaySeconds = 0.26e-3
    public static let rampSeconds = 0.050

    /// Cross gain `c` at low frequency, from the BS2B formula:
    /// G_lo = 10^((-5/6·feed - 3)/20), direct = 10^((feed/6 - 3)/20),
    /// c = G_lo / (direct + G_lo)  (mono-normalised).
    public static let crossGain: Double = {
        let gLo = pow(10, (feedDB * -5 / 6 - 3) / 20)
        let direct = pow(10, (feedDB / 6 - 3) / 20)
        return gLo / (direct + gLo)
    }()

    public let sampleRate: Double
    /// Delay in whole samples (≥ 1).
    public let delaySamples: Int

    private let a: Double  // one-pole coefficient: lp += a · (x − lp)
    private let ring: UnsafeMutablePointer<Double>
    private let mask: Int
    private var write = 0
    private var lpL = 0.0
    private var lpR = 0.0

    private var amount = 0.0  // 0 ... 1, current
    private var target = 0.0
    private var step = 0.0
    private var rampRemaining = 0
    private let rampFrames: Int

    public init(sampleRate: Double) {
        precondition(sampleRate > 0)
        self.sampleRate = sampleRate
        delaySamples = max(1, Int((Self.delaySeconds * sampleRate).rounded()))
        a = 1 - exp(-2 * Double.pi * Self.cutoffHz / sampleRate)
        var cap = 1
        while cap < delaySamples + 2 { cap <<= 1 }
        mask = cap - 1
        ring = UnsafeMutablePointer<Double>.allocate(capacity: cap)
        ring.initialize(repeating: 0, count: cap)
        rampFrames = max(1, Int((Self.rampSeconds * sampleRate).rounded()))
    }

    deinit { ring.deallocate() }

    /// True while the stage changes the signal or is still ramping out.
    public var isActive: Bool { amount > 0 || target > 0 || rampRemaining > 0 }

    /// Clears filter and delay memory (hard boundary: no old content leaks).
    public func reset() {
        for i in 0...mask { ring[i] = 0 }
        write = 0
        lpL = 0
        lpR = 0
    }

    /// Jumps to the final state at once (export / launch / hard boundary).
    public func snap(enabled: Bool) {
        reset()
        amount = enabled ? 1 : 0
        target = amount
        step = 0
        rampRemaining = 0
    }

    /// Ramps to on / off over 50 ms. Switching on from a settled 0 starts
    /// from clean filter memory.
    public func setEnabled(_ enabled: Bool) {
        let t = enabled ? 1.0 : 0.0
        guard t != target else { return }
        if t > 0, amount == 0, rampRemaining == 0 { reset() }
        target = t
        let d = t - amount
        rampRemaining = max(1, Int((abs(d) * Double(rampFrames)).rounded()))
        step = d / Double(rampRemaining)
    }

    /// In-place stereo processing; returns immediately when the stage is off.
    public func process(
        left: UnsafeMutablePointer<Float>, right: UnsafeMutablePointer<Float>, count: Int
    ) {
        guard isActive, count > 0 else { return }
        let c0 = Self.crossGain
        let readOffset = delaySamples
        for i in 0..<count {
            if rampRemaining > 0 {
                amount += step
                rampRemaining -= 1
                if rampRemaining == 0 { amount = target }
            }
            let l = Double(left[i])
            let r = Double(right[i])
            lpL += a * (l - lpL)
            lpR += a * (r - lpR)
            ring[write & mask] = lpR - lpL
            let s = ring[(write &- readOffset) & mask]
            write &+= 1
            let g = c0 * amount * s
            left[i] = Float(l + g)
            right[i] = Float(r - g)
        }
        // Flush denormals once per block (cheaper than per sample).
        if abs(lpL) < 1e-30 { lpL = 0 }
        if abs(lpR) < 1e-30 { lpR = 0 }
        if rampRemaining == 0, target == 0 {
            amount = 0
        }
    }
}
