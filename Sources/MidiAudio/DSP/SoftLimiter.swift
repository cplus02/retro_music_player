// SPDX-License-Identifier: GPL-3.0-or-later
// lookahead peak limiter (§7.3 output protection).
//
// Stereo-linked (one mono gain preserves the image): the required gain is the
// exact windowed minimum over the lookahead, then smoothed by a moving average
// of the same length — a linear 5 ms ramp that reaches the target exactly when
// the peak leaves the delay (a stepped gain would itself click on a loud
// waveform). 50 ms release (smooth recovery, no pumping), plus a 5 ms bypass
// crossfade (A/B without clicks). Signals ≤ 0 dBFS pass bit-transparent
// (gain exactly 1.0); the ceiling is strict while engaged (|out| ≤ 1.0,
// ulp-guarded on the wet path). Bypass lifts the ceiling by definition
// (settled bypass passes the original bit-exactly; the 5 ms transition may
// transiently overshoot).
//
// Ceiling proof: req[j] = min(1, 1/|in[j]|); hold[j] = min req over the W =
// N+1 samples ending at j; smooth[i] = mean of hold over the W samples ending
// at i. The emitted sample d = in[i-N] lies inside every one of those windows
// (j ∈ [i-N, i] ⇒ [j-N, j] ∋ i-N), so every hold ≤ req[i-N] and the mean is
// too: |d|×gain ≤ 1 (release only lowers gain further — the safe direction).
import Foundation
import MidiEngineCore
import Synchronization

/// Lookahead peak limiter. RT-exclusive after `init` (AudioEngine owns one);
/// `isBypassed` is the only cross-thread control (atomic).
public final class SoftLimiter: @unchecked Sendable {
    private let delayL: UnsafeMutablePointer<Float>
    private let delayR: UnsafeMutablePointer<Float>
    private let required: UnsafeMutablePointer<Float>  // per-sample required gain
    private let holds: UnsafeMutablePointer<Float>  // windowed min of `required`
    private let window: Int  // lookahead + 1
    private let lookahead: Int
    private var cursor: Int = 0
    private var wcursor: Int = 0
    private var gain: Float = 1
    /// Number of entries in the `required` ring that are not exactly 1. When
    /// zero the windowed minimum is exactly 1 without scanning.
    private var nonUnityRequired: Int = 0
    /// Number of entries in the `holds` ring that are not exactly 1. When zero
    /// the moving average sums to exactly `window` (every term is 1.0, and
    /// float addition of ones is exact), so the sum scan is skipped without
    /// changing one bit. The two rings age out at different times, so both
    /// counters are needed.
    private var nonUnityHolds: Int = 0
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
        self.window = lookahead + 1
        self.required = UnsafeMutablePointer<Float>.allocate(capacity: window)
        self.holds = UnsafeMutablePointer<Float>.allocate(capacity: window)
        delayL.initialize(repeating: 0, count: lookahead)
        delayR.initialize(repeating: 0, count: lookahead)
        required.initialize(repeating: 1, count: window)
        holds.initialize(repeating: 1, count: window)
        self.releaseCoef = Float(exp(-1 / max(1e-6, releaseSeconds * sampleRate)))
        self.bypassMix = LinearSmoothedGain(value: 1.0, sampleRate: sampleRate)
    }

    deinit {
        delayL.deinitialize(count: lookahead)
        delayL.deallocate()
        delayR.deinitialize(count: lookahead)
        delayR.deallocate()
        required.deinitialize(count: window)
        required.deallocate()
        holds.deinitialize(count: window)
        holds.deallocate()
    }

    /// Render latency in frames (AudioEngine feeds the playback clock).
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
        required.initialize(repeating: 1, count: window)
        holds.initialize(repeating: 1, count: window)
        cursor = 0
        wcursor = 0
        gain = 1
        nonUnityRequired = 0
        nonUnityHolds = 0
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
            let mag = max(abs(l), abs(r))
            // Track the rings' non-unity populations so all-unity windows can
            // take the exact fast paths below.
            if required[wcursor] != 1 { nonUnityRequired -= 1 }
            let req: Float = mag > 1 ? 1 / mag : 1
            required[wcursor] = req
            if req != 1 { nonUnityRequired += 1 }
            let delayedL = delayL[cursor]
            let delayedR = delayR[cursor]
            delayL[cursor] = l
            delayR[cursor] = r
            cursor += 1
            if cursor >= lookahead { cursor = 0 }
            // Exact windowed minimum (brute force: 241 taps) unless every
            // required entry is 1 (then the minimum is exactly 1).
            let hold: Float
            if nonUnityRequired == 0 {
                hold = 1
            } else {
                var minimum: Float = 1
                for k in 0..<window {
                    minimum = min(minimum, required[k])
                }
                hold = minimum
            }
            if holds[wcursor] != 1 { nonUnityHolds -= 1 }
            holds[wcursor] = hold
            if hold != 1 { nonUnityHolds += 1 }
            let target: Float
            if nonUnityHolds == 0 {
                target = 1
            } else {
                // Moving average of the holds = linear ramp (all-ones sums
                // exactly, so signals ≤ 0 dBFS keep gain == 1.0 bit-exactly).
                var sum: Float = 0
                for k in 0..<window {
                    sum += holds[k]
                }
                target = sum / Float(window)
            }
            wcursor += 1
            if wcursor >= window { wcursor = 0 }
            if target < gain {
                gain = target  // smooth ramp by construction — follows it down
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
