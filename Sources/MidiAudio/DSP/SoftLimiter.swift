// SPDX-License-Identifier: GPL-3.0-or-later
// E17: lookahead peak limiter (§7.3 output protection).
//
// Stereo-linked (one mono gain preserves the image): exact windowed peak over
// the lookahead buffer, instant attack (the transient is still in the delay —
// no click), 50 ms release (smooth recovery, no pumping), plus a 5 ms bypass
// crossfade (A/B without clicks). Signals ≤ 0 dBFS pass bit-transparent
// (gain exactly 1.0); the ceiling is strict while engaged (|out| ≤ 1.0,
// ulp-guarded on the wet path). Bypass lifts the ceiling by definition
// (settled bypass passes the original bit-exactly; the 5 ms transition may
// transiently overshoot).
//
// Ceiling proof: gain[i] = 1/peak[i] with peak[i] = max over [i-N, i]; the
// emitted sample d = in[i-N] is inside that window, so |d|×gain ≤ 1 exactly
// (attack is instant; release only lowers gain further — the safe direction).
import Foundation
import MidiBackends
import Synchronization

/// Lookahead peak limiter. RT-exclusive after `init` (E17 owns one);
/// `isBypassed` is the only cross-thread control (atomic).
public final class SoftLimiter: @unchecked Sendable {
    private let delayL: UnsafeMutablePointer<Float>
    private let delayR: UnsafeMutablePointer<Float>
    private let magnitudes: UnsafeMutablePointer<Float>
    private let lookahead: Int
    private var cursor: Int = 0
    private var gain: Float = 1
    private let releaseCoef: Float
    private var bypassMix = LinearSmoothedGain(sampleRate: 48_000)
    private var bypassMixTarget: Float = 1
    /// Cross-thread bypass state (control writes, RT reads; the smoother
    /// itself is retargeted on RT only — no shared-mutable race).
    private let bypassedFlag = Atomic(false)

    public init(
        sampleRate: Double, lookaheadSeconds: Double = 0.005, releaseSeconds: Double = 0.05
    ) {
        precondition(sampleRate > 0, "sampleRate must be positive")
        self.lookahead = max(1, Int((lookaheadSeconds * sampleRate).rounded()))
        self.delayL = UnsafeMutablePointer<Float>.allocate(capacity: lookahead)
        self.delayR = UnsafeMutablePointer<Float>.allocate(capacity: lookahead)
        self.magnitudes = UnsafeMutablePointer<Float>.allocate(capacity: lookahead)
        delayL.initialize(repeating: 0, count: lookahead)
        delayR.initialize(repeating: 0, count: lookahead)
        magnitudes.initialize(repeating: 0, count: lookahead)
        self.releaseCoef = Float(exp(-1 / max(1e-6, releaseSeconds * sampleRate)))
        self.bypassMix = LinearSmoothedGain(value: 1.0, sampleRate: sampleRate)
    }

    deinit {
        delayL.deinitialize(count: lookahead)
        delayL.deallocate()
        delayR.deinitialize(count: lookahead)
        delayR.deallocate()
        magnitudes.deinitialize(count: lookahead)
        magnitudes.deallocate()
    }

    /// Render latency in frames (E17 feeds the playback clock).
    public var latencyFrames: Int { lookahead }

    /// Bypass switch (A/B + regression). Sets a flag; RT retargets the 5 ms
    /// wet/dry crossfade itself (race-free). The delay line stays engaged
    /// (constant latency, valid A/B).
    public var isBypassed: Bool {
        get { bypassedFlag.load(ordering: .relaxed) }
        set { bypassedFlag.store(newValue, ordering: .relaxed) }
    }
    /// Clears lines + gain (RT-safe, memsets only).
    public func reset() {
        delayL.initialize(repeating: 0, count: lookahead)
        delayR.initialize(repeating: 0, count: lookahead)
        magnitudes.initialize(repeating: 0, count: lookahead)
        cursor = 0
        gain = 1
    }

    /// In-place stereo limiting (RT-safe, zero-alloc).
    public func process(
        left: UnsafeMutablePointer<Float>, right: UnsafeMutablePointer<Float>, count: Int
    ) {
        // RT-side bypass retarget (once per block; the flag is the only
        // cross-thread state, and it is atomic).
        let wantMix: Float = bypassedFlag.load(ordering: .relaxed) ? 0 : 1
        if wantMix != bypassMixTarget {
            bypassMixTarget = wantMix
            bypassMix.setTarget(wantMix)
        }
        for i in 0..<count {
            let l = left[i]
            let r = right[i]
            magnitudes[cursor] = max(abs(l), abs(r))
            let delayedL = delayL[cursor]
            let delayedR = delayR[cursor]
            delayL[cursor] = l
            delayR[cursor] = r
            cursor += 1
            if cursor >= lookahead { cursor = 0 }
            // Exact windowed peak (brute force: 240 taps — trivial CPU).
            var peak: Float = 0
            for k in 0..<lookahead {
                peak = max(peak, magnitudes[k])
            }
            let target: Float = peak > 1 ? 1 / peak : 1
            if target < gain {
                gain = target  // instant attack (transient still delayed — safe)
            } else {
                gain += (target - gain) * (1 - releaseCoef)
                if gain > target { gain = target }
            }
            let mix = bypassMix.next()
            // Ulp guard on the wet path only (proof-exact math, float dust
            // clamped — transparent). The dry path stays unclamped so settled
            // bypass passes the original bit-exactly; during the 5 ms bypass
            // transition the mix may transiently exceed 0 dBFS (documented,
            // bypass = unprocessed by definition).
            let wetL = min(1, max(-1, delayedL * gain))
            let wetR = min(1, max(-1, delayedR * gain))
            left[i] = wetL * mix + delayedL * (1 - mix)
            right[i] = wetR * mix + delayedR * (1 - mix)
        }
    }
}
