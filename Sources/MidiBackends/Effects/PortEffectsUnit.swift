// SPDX-License-Identifier: GPL-3.0-or-later
// E15: per-destination-port Reverb / Chorus / System Delay (§7.2 item 1).
//
// Architecture (spec-literal): FluidSynth renders 64 dry channels (built-in FX
// off); each port owns one unit fed by its 16 channels' dry signals through
// per-channel CC91/93/94 sends (E16 converts CC/127 linearly — §7.2 Phase 1
// curve — and calls `setChannelSend`). Sends sum into shared port processors,
// wet mixes with dry per port. Ports never share dry or effect state.
//
// Algorithms (clean-room, no GPL): Schroeder-Moorer reverb in the classic
// Freeverb structure (8 parallel lowpass-feedback combs → dual 4-stage
// allpass chains; delay lengths are the standard published tunings scaled to
// the sample rate), quadrature-LFO stereo chorus, stereo system delay with
// feedback + damping. Reverb types are coefficient sets (no resize, RT-safe);
// type switches land instantly like hardware. Effect tails ring through
// `mix` even with no new input; `reset` clears lines (Type 2 bounds, System
// Reset — never loop foldback, §6.4).
//
// Threading: configure() is control-side only (E19 calls under §7.4 ownership
// handoff); afterwards the unit is RT-exclusive to its driver (normally E16's
// render). All other methods are RT-safe, zero-alloc, lock-free. Parameters
// set before the first `mix` snap instantly (nothing has sounded — correct
// initialization, not a click); afterwards levels ramp over 5 ms.

import Foundation
import MidiCompat

public final class PortEffectsUnit: @unchecked Sendable {
    // MARK: - Private processors (clean-room Schroeder-Moorer structures)

    private struct CombFilter {
        var buf: UnsafeMutablePointer<Float> = UnsafeMutablePointer<Float>(bitPattern: 0x1)!
        var len: Int = 0
        var idx: Int = 0
        var filterStore: Float = 0

        /// Lowpass-feedback comb (Freeverb recurrence) + denormal guard.
        mutating func sample(_ input: Float, feedback: Float, damp1: Float, damp2: Float) -> Float {
            let out = buf[idx]
            filterStore = filterStore * damp1 + out * damp2 + 1e-18
            buf[idx] = input + filterStore * feedback
            idx += 1
            if idx >= len { idx = 0 }
            return out
        }
    }

    private struct AllpassFilter {
        var buf: UnsafeMutablePointer<Float> = UnsafeMutablePointer<Float>(bitPattern: 0x1)!
        var len: Int = 0
        var idx: Int = 0

        /// Schroeder allpass, g = 0.5 (state decays geometrically — no guard).
        mutating func sample(_ input: Float) -> Float {
            let delayed = buf[idx]
            buf[idx] = input + delayed * 0.5
            idx += 1
            if idx >= len { idx = 0 }
            return delayed - input * 0.5
        }
    }

    private struct ModDelayLine {
        var buf: UnsafeMutablePointer<Float> = UnsafeMutablePointer<Float>(bitPattern: 0x1)!
        var len: Int = 0
        var idx: Int = 0

        mutating func write(_ value: Float) {
            buf[idx] = value
            idx += 1
            if idx >= len { idx = 0 }
        }

        /// Fractional interpolated read `offset` samples behind the write head.
        func read(offset: Float) -> Float {
            let pos = Float(idx) - offset
            let base = floor(pos)
            let i0 = Int(base)
            let frac = pos - base
            // One modulo for the pair (i0, i0+1) instead of two double-`%`
            // round trips; the resulting indices are identical.
            var a0 = i0 % len
            if a0 < 0 { a0 += len }
            var a1 = a0 + 1
            if a1 >= len { a1 = 0 }
            let a = buf[a0]
            let b = buf[a1]
            return a + (b - a) * frac
        }
    }

    // Reference tunings @44.1 kHz (standard published Freeverb numbers,
    // scaled to the session rate in configure()).
    private static let combTunings = [1557, 1617, 1491, 1422, 1277, 1356, 1188, 1116]
    private static let allpassTunings = [556, 441, 341, 225]
    private static let stereoSpread = 23

    /// (feedback base, damping) per reverb type. `.delay` is a long bright
    /// hall-ish approximation (GS echo types have no reverb-unit equivalent).
    private static func reverbCoefficients(
        _ type: EffectParameters.ReverbType, time: Float
    ) -> (feedback: Float, damp: Float) {
        let base: Float
        let damp: Float
        switch type {
        case .off:
            base = 0.8
            damp = 0.3  // unused (wet forced to 0)
        case .room:
            base = 0.72
            damp = 0.55
        case .hall:
            base = 0.88
            damp = 0.35
        case .plate:
            base = 0.80
            damp = 0.12
        case .delay:
            base = 0.86
            damp = 0.28
        }
        let clamped = min(1, max(0, time))
        return (min(0.985, base + clamped * (0.985 - base)), damp)
    }

    // MARK: - State (buffers allocated in configure(), freed in deinit)

    private var slabs: [(base: UnsafeMutablePointer<Float>, count: Int)] = []
    /// Preallocated fixed-size processor arrays. `UnsafeMutablePointer` (not
    /// Swift arrays) keeps per-sample element mutation out of exclusivity /
    /// COW checks (E13 hot path). Counts are fixed after configure().
    private var combs: UnsafeMutablePointer<CombFilter>?
    private var combCount = 0
    private var allpassesL: UnsafeMutablePointer<AllpassFilter>?
    private var allpassesR: UnsafeMutablePointer<AllpassFilter>?
    private var allpassCount = 0
    private var chorusLines: UnsafeMutablePointer<ModDelayLine>?
    private var delayLines: UnsafeMutablePointer<ModDelayLine>?
    private var modLineCount = 0
    private var dryL: UnsafeMutablePointer<Float>?
    private var dryR: UnsafeMutablePointer<Float>?
    private var revIn: UnsafeMutablePointer<Float>?
    private var choL: UnsafeMutablePointer<Float>?
    private var choR: UnsafeMutablePointer<Float>?
    private var dlyL: UnsafeMutablePointer<Float>?
    private var dlyR: UnsafeMutablePointer<Float>?

    /// 16 channels × (rev, cho, dly), preallocated pointer (RT hot path).
    private var sendSmoothers: UnsafeMutablePointer<LinearSmoothedGain>?
    private var wetReverb = LinearSmoothedGain(sampleRate: 48_000)
    /// P2-06b: global in-song reverb-return scale (sound-stage cooperation).
    /// 1.0 is an exact identity (x * 1 == x); chorus / delay are untouched.
    private var reverbReturn = LinearSmoothedGain(
        value: 1, sampleRate: 48_000, smoothSeconds: 0.020)
    private var wetChorus = LinearSmoothedGain(sampleRate: 48_000)
    private var wetDelay = LinearSmoothedGain(sampleRate: 48_000)
    private var chorusRate = LinearSmoothedGain(sampleRate: 48_000)
    private var chorusDepth = LinearSmoothedGain(sampleRate: 48_000)
    private var delayTimeMs = LinearSmoothedGain(sampleRate: 48_000)
    private var delayFeedback = LinearSmoothedGain(sampleRate: 48_000)

    private var reverbFeedback: Float = 0.88
    private var reverbDamp1: Float = 0.35
    private var reverbDamp2: Float = 0.65
    private var lfoPhase: Float = 0
    private var dampPrevL: Float = 0
    private var dampPrevR: Float = 0
    /// Fixed delay-loop damping (GS exposes no such knob; documented).
    private let delayDamping: Float = 0.3
    private let chorusBaseSec: Float = 0.007

    private var sampleRateValue: Double = 48_000
    private var maxBlockValue: Int = 0
    private var fedMask: UInt16 = 0
    private var accumulating = false
    private var hasRendered = false
    /// Idle-port skip: has this unit received any dry input since the last
    /// reset? State of a never-fed unit is identically zero, so its effect
    /// chain can be skipped immediately (single-port songs spend 3 of 4
    /// ports here for their whole length).
    private var everFed = false
    /// Frames since the last block with input (only meaningful while
    /// `everFed`). Skip/reset begins once the state bound has decayed below
    /// the documented epsilon for this many frames.
    private var quietFrames = 0
    /// Largest |dry sample| seen since the last reset; the decay bound is
    /// relative to this peak (conservative: every effect input is bounded by
    /// the dry peak).
    private var tailPeak: Float = 0
    /// Frames of silence after which every effect state is provably below
    /// `idleEpsilon`, recomputed from the current tail parameters.
    private var idleHoldFrames = 0
    /// Applied target values used by the idle decay bound (smoothers may be
    /// mid-ramp, so the target, not the current value, is the safe bound).
    private var boundDelayTimeMs: Float = 300
    private var boundDelayFeedback: Float = 0.35
    /// The skip threshold: state < 1e-8 of the input peak. Even with a 1.5×
    /// reverb-return gain this is ≈ −156 dBFS, far below the −120 dBFS
    /// acceptance bound for this item.
    private static let idleEpsilon = 1e-8

    public init() {}

    deinit {
        freeAll()
    }

    // MARK: - Configuration (control side only, never RT)

    /// Preallocates every delay line + temp buffer. E19 calls this under §7.4
    /// ownership handoff; afterwards the unit is RT-exclusive. Fresh units
    /// snap the first parameters instantly (see `hasRendered` contract).
    public func configure(sampleRate: Double, maxBlockFrames: Int = 4096) {
        precondition(sampleRate > 0, "sampleRate must be positive")
        precondition(maxBlockFrames > 0, "maxBlockFrames must be positive")
        freeAll()
        sampleRateValue = sampleRate
        maxBlockValue = maxBlockFrames
        let scale = sampleRate / 44100.0
        func scaled(_ ref: Int) -> Int {
            max(16, Int((Double(ref) * scale).rounded()))
        }
        combs = Self.allocateProcessors(
            count: Self.combTunings.count,
            make: { i in
                var c = CombFilter()
                c.len = scaled(Self.combTunings[i])
                c.buf = alloc(count: c.len)
                return c
            })
        combCount = Self.combTunings.count
        allpassesL = Self.allocateProcessors(
            count: Self.allpassTunings.count,
            make: { i in
                var a = AllpassFilter()
                a.len = scaled(Self.allpassTunings[i])
                a.buf = alloc(count: a.len)
                return a
            })
        allpassesR = Self.allocateProcessors(
            count: Self.allpassTunings.count,
            make: { i in
                var a = AllpassFilter()
                a.len = scaled(Self.allpassTunings[i])
                    + max(1, Int((Double(Self.stereoSpread) * scale).rounded()))
                a.buf = alloc(count: a.len)
                return a
            })
        allpassCount = Self.allpassTunings.count
        let chorusLen = max(64, Int((0.016 * sampleRate).rounded()))  // 7 ms base + 5 ms depth + margin
        chorusLines = Self.allocateProcessors(
            count: 2,
            make: { _ in
                var l = ModDelayLine()
                l.len = chorusLen
                l.buf = alloc(count: l.len)
                return l
            })
        let delayLen = max(64, Int((1.0 * sampleRate).rounded())) + 64  // 1000 ms + margin
        delayLines = Self.allocateProcessors(
            count: 2,
            make: { _ in
                var l = ModDelayLine()
                l.len = delayLen
                l.buf = alloc(count: l.len)
                return l
            })
        modLineCount = 2
        dryL = alloc(count: maxBlockFrames)
        dryR = alloc(count: maxBlockFrames)
        revIn = alloc(count: maxBlockFrames)
        choL = alloc(count: maxBlockFrames)
        choR = alloc(count: maxBlockFrames)
        dlyL = alloc(count: maxBlockFrames)
        dlyR = alloc(count: maxBlockFrames)
        let smoothers = UnsafeMutablePointer<LinearSmoothedGain>.allocate(capacity: 48)
        for i in 0..<48 {
            (smoothers + i).initialize(to: LinearSmoothedGain(sampleRate: sampleRate))
        }
        sendSmoothers = smoothers
        wetReverb = LinearSmoothedGain(sampleRate: sampleRate)
        reverbReturn = LinearSmoothedGain(value: 1, sampleRate: sampleRate, smoothSeconds: 0.020)
        wetChorus = LinearSmoothedGain(sampleRate: sampleRate)
        wetDelay = LinearSmoothedGain(sampleRate: sampleRate)
        chorusRate = LinearSmoothedGain(value: 0.9, sampleRate: sampleRate)
        chorusDepth = LinearSmoothedGain(value: 1.8, sampleRate: sampleRate)
        delayTimeMs = LinearSmoothedGain(value: 300, sampleRate: sampleRate)
        delayFeedback = LinearSmoothedGain(value: 0.35, sampleRate: sampleRate)
        lfoPhase = 0
        dampPrevL = 0
        dampPrevR = 0
        fedMask = 0
        accumulating = false
        hasRendered = false
        everFed = false
        quietFrames = 0
        tailPeak = 0
        boundDelayTimeMs = 300
        boundDelayFeedback = 0.35
        recomputeIdleHoldFrames()
    }

    public var sampleRate: Double { sampleRateValue }
    public var maxBlockFrames: Int { maxBlockValue }

    private func alloc(count: Int) -> UnsafeMutablePointer<Float> {
        let p = UnsafeMutablePointer<Float>.allocate(capacity: count)
        p.initialize(repeating: 0, count: count)
        slabs.append((p, count))
        return p
    }

    private static func allocateProcessors<T>(
        count: Int, make: (Int) -> T
    ) -> UnsafeMutablePointer<T> {
        let p = UnsafeMutablePointer<T>.allocate(capacity: count)
        for i in 0..<count {
            (p + i).initialize(to: make(i))
        }
        return p
    }

    private func freeAll() {
        for slab in slabs {
            slab.base.deinitialize(count: slab.count)
            slab.base.deallocate()
        }
        slabs.removeAll()
        dryL = nil
        dryR = nil
        revIn = nil
        choL = nil
        choR = nil
        dlyL = nil
        dlyR = nil
        if let combs {
            combs.deinitialize(count: combCount)
            combs.deallocate()
        }
        combs = nil
        combCount = 0
        if let allpassesL {
            allpassesL.deinitialize(count: allpassCount)
            allpassesL.deallocate()
        }
        allpassesL = nil
        if let allpassesR {
            allpassesR.deinitialize(count: allpassCount)
            allpassesR.deallocate()
        }
        allpassesR = nil
        allpassCount = 0
        if let chorusLines {
            chorusLines.deinitialize(count: modLineCount)
            chorusLines.deallocate()
        }
        chorusLines = nil
        if let delayLines {
            delayLines.deinitialize(count: modLineCount)
            delayLines.deallocate()
        }
        delayLines = nil
        modLineCount = 0
        if let sendSmoothers {
            sendSmoothers.deinitialize(count: 48)
            sendSmoothers.deallocate()
        }
        sendSmoothers = nil
    }

    // MARK: - RT-safe control (may be called from the render thread)

    /// Clears all delay lines, temps, and LFO/damping state (Type 2 segment
    /// bounds, System Reset). Levels/sends persist (only lines clear).
    /// RT-safe: memsets only, zero-alloc.
    public func reset() {
        for slab in slabs {
            slab.base.initialize(repeating: 0, count: slab.count)
        }
        for i in 0..<combCount {
            combs![i].idx = 0
            combs![i].filterStore = 0
        }
        for i in 0..<allpassCount {
            allpassesL![i].idx = 0
            allpassesR![i].idx = 0
        }
        for i in 0..<modLineCount {
            chorusLines![i].idx = 0
            delayLines![i].idx = 0
        }
        lfoPhase = 0
        dampPrevL = 0
        dampPrevR = 0
        fedMask = 0
        accumulating = false
        everFed = false
        quietFrames = 0
        tailPeak = 0
        idleHoldFrames = 0
    }

    /// Port-level parameters (GS/XG macro translation). RT-safe: coefficient
    /// swaps + smoother retargets (snaps before the first render, 5 ms ramps
    /// after). `.off` fades the wet to silence (no click, tails fade).
    public func updateParameters(_ params: EffectParameters) {
        let (feedback, damp) = Self.reverbCoefficients(params.reverbType, time: params.reverbTime)
        reverbFeedback = feedback
        reverbDamp1 = damp
        reverbDamp2 = 1 - damp
        let wet = params.reverbType == .off ? 0 : clamp01(params.reverbLevel)
        apply(wet, to: &wetReverb)
        apply(clamp01(params.chorusLevel), to: &wetChorus)
        apply(min(10, max(0.05, params.chorusRateHz)), to: &chorusRate)
        apply(min(5, max(0, params.chorusDepthMs)), to: &chorusDepth)
        apply(clamp01(params.delayLevel), to: &wetDelay)
        apply(min(1000, max(1, params.delayTimeMs)), to: &delayTimeMs)
        apply(min(0.95, max(0, params.delayFeedback)), to: &delayFeedback)
        boundDelayTimeMs = min(1000, max(1, params.delayTimeMs))
        boundDelayFeedback = min(0.95, max(0, params.delayFeedback))
        recomputeIdleHoldFrames()
    }

    /// Instant parameter set (System Reset discontinuity — E16 calls this
    /// right after `reset()`; lines are silent, so snapping is click-free and
    /// correct, unlike a 5 ms ramp into a fresh state). RT-safe.
    public func snapParameters(_ params: EffectParameters) {
        let (feedback, damp) = Self.reverbCoefficients(params.reverbType, time: params.reverbTime)
        reverbFeedback = feedback
        reverbDamp1 = damp
        reverbDamp2 = 1 - damp
        wetReverb.snapTo(params.reverbType == .off ? 0 : clamp01(params.reverbLevel))
        wetChorus.snapTo(clamp01(params.chorusLevel))
        chorusRate.snapTo(min(10, max(0.05, params.chorusRateHz)))
        chorusDepth.snapTo(min(5, max(0, params.chorusDepthMs)))
        wetDelay.snapTo(clamp01(params.delayLevel))
        delayTimeMs.snapTo(min(1000, max(1, params.delayTimeMs)))
        delayFeedback.snapTo(min(0.95, max(0, params.delayFeedback)))
        boundDelayTimeMs = min(1000, max(1, params.delayTimeMs))
        boundDelayFeedback = min(0.95, max(0, params.delayFeedback))
        recomputeIdleHoldFrames()
    }

    /// In-song reverb return scale (0 ... 1.5, 20 ms ramp). RT-safe; the RT
    /// owner calls it. Non-finite / out-of-range values are clamped.
    public func setReverbReturnScale(_ scale: Float) {
        reverbReturn.setTarget(scale.isFinite ? min(max(scale, 0), 1.5) : 1)
    }

    /// Per-channel send levels, 0...1 (E16 passes CC91/93/94 ÷ 127, linear —
    /// §7.2). Channels ≥ 16 are ignored (defensive). RT-safe.
    public func setChannelSend(channel: UInt8, reverb: Float, chorus: Float, delay: Float) {
        guard channel < 16, let sendSmoothers else { return }
        let base = Int(channel) * 3
        apply(clamp01(reverb), to: &sendSmoothers[base])
        apply(clamp01(chorus), to: &sendSmoothers[base + 1])
        apply(clamp01(delay), to: &sendSmoothers[base + 2])
    }

    public func snapChannelSend(channel: UInt8, reverb: Float, chorus: Float, delay: Float) {
        guard channel < 16, let sendSmoothers else { return }
        let base = Int(channel) * 3
        sendSmoothers[base].snapTo(clamp01(reverb))
        sendSmoothers[base + 1].snapTo(clamp01(chorus))
        sendSmoothers[base + 2].snapTo(clamp01(delay))
    }

    private func apply(_ value: Float, to smoother: inout LinearSmoothedGain) {
        if hasRendered {
            smoother.setTarget(value)
        } else {
            smoother.snapTo(value)
        }
    }

    private func clamp01(_ value: Float) -> Float {
        min(1, max(0, value))
    }

    /// Conservative silence duration after which every recursive effect state
    /// is below `idleEpsilon` relative to the loudest dry sample since the
    /// last reset. Uses the slowest decay (longest comb / delay period) and
    /// the applied parameter targets (smoothers may still be ramping).
    private func recomputeIdleHoldFrames() {
        let peak = Double(max(tailPeak, 1))
        func framesToDecay(_ gain: Float, period: Double) -> Double {
            guard period > 0 else { return 0 }
            let g = min(Double(max(gain, 0)), 0.999)
            if g <= 0 { return period }
            let n = period * log(Self.idleEpsilon / peak) / log(g)
            return max(period, n)
        }
        var combPeriod: Double = 1
        if let combs {
            for i in 0..<combCount {
                if combs[i].len > Int(combPeriod) { combPeriod = Double(combs[i].len) }
            }
        }
        let delayPeriod = Double(max(2, boundDelayTimeMs)) * sampleRateValue / 1000
        let reverb = framesToDecay(reverbFeedback, period: combPeriod)
        let delay = framesToDecay(boundDelayFeedback, period: delayPeriod)
        idleHoldFrames = max(0, Int(max(reverb, delay).rounded(.up)))
    }

    /// Advances every block-smoothed control at the same rate as `mix` would
    /// (the LFO phase needs its per-sample rate, so it is stepped explicitly).
    /// Keeps skip and process paths bit-identical on resume.
    private func advanceIdleSmoothers(by count: Int, rate: Float) {
        wetReverb.advance(by: count)
        reverbReturn.advance(by: count)
        wetChorus.advance(by: count)
        wetDelay.advance(by: count)
        chorusDepth.advance(by: count)
        delayTimeMs.advance(by: count)
        delayFeedback.advance(by: count)
        for _ in 0..<count {
            lfoPhase += 2 * Float.pi * chorusRate.next() / rate
            if lfoPhase > 2 * Float.pi { lfoPhase -= 2 * Float.pi }
        }
    }

    // MARK: - RT-safe audio (the render path)

    /// Accumulates one channel's dry signal and feeds the shared port sends
    /// (any subset per block; silent channels may be skipped). The first call
    /// after a `mix` zeroes the temps. RT-safe, zero-alloc.
    public func addChannelDry(
        channel: UInt8, left: UnsafePointer<Float>, right: UnsafePointer<Float>, count: Int
    ) {
        guard channel < 16, let sendSmoothers else { return }
        precondition(count <= maxBlockValue, "block exceeds configure()d maxBlockFrames (E16 bug)")
        guard let dryL, let dryR, let revIn, let choL, let choR, let dlyL, let dlyR else {
            return  // unconfigured (E16 always configures; defensive)
        }
        if !accumulating {
            dryL.initialize(repeating: 0, count: count)
            dryR.initialize(repeating: 0, count: count)
            revIn.initialize(repeating: 0, count: count)
            choL.initialize(repeating: 0, count: count)
            choR.initialize(repeating: 0, count: count)
            dlyL.initialize(repeating: 0, count: count)
            dlyR.initialize(repeating: 0, count: count)
            fedMask = 0
            accumulating = true
        }
        everFed = true
        fedMask |= 1 << channel
        let base = Int(channel) * 3
        var blockPeak: Float = 0
        for i in 0..<count {
            let l = left[i]
            let r = right[i]
            blockPeak = max(blockPeak, abs(l), abs(r))
            dryL[i] += l
            dryR[i] += r
            revIn[i] += (l + r) * 0.5 * sendSmoothers[base].next()
            let cs = sendSmoothers[base + 1].next()
            choL[i] += l * cs
            choR[i] += r * cs
            let ds = sendSmoothers[base + 2].next()
            dlyL[i] += l * ds
            dlyR[i] += r * ds
        }
        if blockPeak > tailPeak { tailPeak = blockPeak }
    }

    /// Renders the port mix (dry + all three wet processors) into stereo out.
    /// Effect tails ring even with no new input (temps zero, lines persist).
    /// RT-safe, zero-alloc.
    public func mix(
        intoLeft outL: UnsafeMutablePointer<Float>, intoRight outR: UnsafeMutablePointer<Float>,
        count: Int
    ) {
        precondition(count <= maxBlockValue, "block exceeds configure()d maxBlockFrames (E16 bug)")
        guard let dryL, let dryR, let revIn, let choL, let choR, let dlyL, let dlyR,
            let sendSmoothers, let combs, let allpassesL, let allpassesR,
            let chorusLines, let delayLines
        else {
            return  // unconfigured (E16 always configures; defensive)
        }
        let rate = Float(sampleRateValue)
        // Silent channels' send ramps still complete in wall time (exact chunk
        // advance — no signal, so no zipper either way).
        for ch in 0..<16 where fedMask & (1 << ch) == 0 {
            sendSmoothers[ch * 3].advance(by: count)
            sendSmoothers[ch * 3 + 1].advance(by: count)
            sendSmoothers[ch * 3 + 2].advance(by: count)
        }
        let hadInput = fedMask != 0
        fedMask = 0
        accumulating = false
        if !hadInput {
            // Wall-time control ramps must progress exactly as the process
            // path would advance them, or the first block after resume would
            // see stale gains / LFO phase.
            advanceIdleSmoothers(by: count, rate: rate)
            if !everFed {
                // Identically zero state (fresh unit / never fed): full skip.
                hasRendered = true
                outL.initialize(repeating: 0, count: count)
                outR.initialize(repeating: 0, count: count)
                return
            }
            if quietFrames == 0 { recomputeIdleHoldFrames() }
            if quietFrames >= idleHoldFrames {
                // The decay bound proves every recursive state is below the
                // -156 dBFS epsilon after this much silence. Drop the
                // inaudible residual (exact zero state) and stop processing.
                reset()
                hasRendered = true
                outL.initialize(repeating: 0, count: count)
                outR.initialize(repeating: 0, count: count)
                return
            }
            quietFrames += count
            dryL.initialize(repeating: 0, count: count)
            dryR.initialize(repeating: 0, count: count)
            revIn.initialize(repeating: 0, count: count)
            choL.initialize(repeating: 0, count: count)
            choR.initialize(repeating: 0, count: count)
            dlyL.initialize(repeating: 0, count: count)
            dlyR.initialize(repeating: 0, count: count)
        } else {
            quietFrames = 0
        }
        for i in 0..<count {
            let wetR = wetReverb.next() * reverbReturn.next()
            let wetC = wetChorus.next()
            let wetD = wetDelay.next()
            let cRate = chorusRate.next()
            let cDepthSec = chorusDepth.next() / 1000
            let dOffset = delayTimeMs.next() * rate / 1000
            let dFb = delayFeedback.next()
            // Reverb: 8 parallel combs → dual 4-stage allpass chains.
            var revSum: Float = 0
            for c in 0..<combCount {
                revSum += combs[c].sample(
                    revIn[i], feedback: reverbFeedback, damp1: reverbDamp1, damp2: reverbDamp2)
            }
            revSum *= 1.0 / Float(max(1, combCount))
            var revL = revSum
            var revR = revSum
            for a in 0..<allpassCount {
                revL = allpassesL[a].sample(revL)
                revR = allpassesR[a].sample(revR)
            }
            // Chorus: quadrature-LFO stereo modulated delay (feedforward).
            lfoPhase += 2 * Float.pi * cRate / rate
            if lfoPhase > 2 * Float.pi { lfoPhase -= 2 * Float.pi }
            let choOffL = (chorusBaseSec + cDepthSec * sin(lfoPhase)) * rate
            let choOffR = (chorusBaseSec + cDepthSec * sin(lfoPhase + Float.pi / 2)) * rate
            let choOutL = chorusLines[0].read(offset: max(2, choOffL))
            let choOutR = chorusLines[1].read(offset: max(2, choOffR))
            chorusLines[0].write(choL[i])
            chorusLines[1].write(choR[i])
            // System delay: interpolated read + damped feedback loop.
            let dlyOutL = delayLines[0].read(offset: max(2, dOffset))
            let dlyOutR = delayLines[1].read(offset: max(2, dOffset))
            dampPrevL += delayDamping * (dlyOutL - dampPrevL)
            dampPrevR += delayDamping * (dlyOutR - dampPrevR)
            delayLines[0].write(dlyL[i] + dampPrevL * dFb + 1e-18)
            delayLines[1].write(dlyR[i] + dampPrevR * dFb + 1e-18)
            outL[i] = dryL[i] + revL * wetR + choOutL * wetC + dlyOutL * wetD
            outR[i] = dryR[i] + revR * wetR + choOutR * wetC + dlyOutR * wetD
        }
        hasRendered = true
    }
}
