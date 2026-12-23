// SPDX-License-Identifier: GPL-3.0-or-later
// per-destination-port Reverb / Chorus / System Delay (§7.2 item 1).
//
// FluidSynth uses only the CC91 bus for explicitly selected Plate / GS delay.
// A preset describes the returns; only explicit channel sends feed them.
// No input is stored while the corresponding effect is disabled.
//
// Portable algorithms: Schroeder-Moorer reverb in the classic
// Freeverb structure (8 parallel lowpass-feedback combs → dual 4-stage
// allpass chains; delay lengths are the standard published tunings scaled to
// the sample rate), quadrature-LFO stereo chorus, stereo system delay with
// feedback + damping. GS reverb Delay (6) stays centered; Panning Delay (7)
// reads two taps of the same feedback line.
// Both use CC91, independent of the CC94 system delay. Type switches land
// instantly. Effect tails ring through `mix` even with no new input; `reset`
// clears lines (Type 2 bounds, System Reset — never loop foldback, §6.4).
//
// Threading: configure() is control-side only (MIDIPlayerEngine calls under §7.4 ownership
// handoff); afterwards the unit is RT-exclusive to its driver (normally FluidSynthBackend's
// render). All other methods are RT-safe, zero-alloc, lock-free. Parameters
// set before the first `mix` snap instantly (nothing has sounded — correct
// initialization, not a click); afterwards levels ramp over 5 ms.

import Foundation
import MidiCompat
import MidiEngineCore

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
            // Flush tiny state instead of injecting a bias into an unused bus.
            filterStore = filterStore * damp1 + out * damp2
            if abs(filterStore) < Float.leastNormalMagnitude { filterStore = 0 }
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

        /// Whole samples before the next write (GS reads both taps first).
        func read(frames: Int) -> Float {
            let position = idx - frames
            return buf[position < 0 ? position + len : position]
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

    private struct FeedbackDelayLine {
        var line = ModDelayLine()
        var damped: Float = 0

        mutating func readAndDamp(offset: Float, damping: Float) -> Float {
            let output = line.read(offset: offset)
            damped += damping * (output - damped)
            if abs(damped) < Float.leastNormalMagnitude { damped = 0 }
            return output
        }

        mutating func sample(
            _ input: Float, offset: Float, feedback: Float, damping: Float
        ) -> Float {
            let output = readAndDamp(offset: offset, damping: damping)
            line.write(input + damped * feedback)
            return output
        }

        mutating func reset(clearBuffer: Bool = false) {
            if clearBuffer, line.len > 0 {
                line.buf.initialize(repeating: 0, count: line.len)
            }
            line.idx = 0
            damped = 0
        }
    }

    // Swift adaptation of spessasus/spessasynth_core (Apache-2.0),
    // 4a6935c3fedc48eb47b378d462e4bd26529c7779: gs/implementation/reverb.ts,
    // dsp/blocks/send_input.ts and first_order_filter.ts. Both macros use
    // PRE-LPF and pre-delay 0. Reuse the portable echo's preallocated ring.
    private struct GSEcho {
        var period = 0  // zero selects the portable path
        var leftTap = 0
        let gain: Double
        let pole: Double
        private var previousInput = 0.0
        private var previousOutput = 0.0

        init(sampleRate: Double = 48_000) {
            let t = tan(.pi * min(19.88, sampleRate * 0.49) / sampleRate)
            gain = 1 / (1 + t)
            pole = (1 - t) / (1 + t)
        }

        mutating func clear() {
            previousInput = 0
            previousOutput = 0
        }

        mutating func filter(_ input: Float) -> Double {
            let x = Double(input)
            let y = gain * x - gain * previousInput + pole * previousOutput
            previousInput = x
            previousOutput = abs(y) < 1e-30 ? 0 : y
            return previousOutput
        }
    }

    // Reference tunings @44.1 kHz (standard published Freeverb numbers,
    // scaled to the session rate in configure()).
    private static let combTunings = [1557, 1617, 1491, 1422, 1277, 1356, 1188, 1116]
    private static let allpassTunings = [556, 441, 341, 225]
    private static let stereoSpread = 23

    /// (feedback base, damping) per diffuse reverb type.
    private static func reverbCoefficients(
        _ type: EffectParameters.ReverbType, time: Float
    ) -> (feedback: Float, damp: Float) {
        let base: Float
        let damp: Float
        switch type {
        case .off, .delay:
            base = 0.8
            damp = 0.3  // unused (the diffuse return is silent)
        case .room:
            base = 0.72
            damp = 0.55
        case .hall:
            base = 0.88
            damp = 0.35
        case .plate:
            base = 0.80
            damp = 0.12
        }
        let clamped = min(1, max(0, time))
        return (min(0.985, base + clamped * (0.985 - base)), damp)
    }

    // MARK: - State (buffers allocated in configure(), freed in deinit)

    private var slabs: [(base: UnsafeMutablePointer<Float>, count: Int)] = []
    /// Preallocated fixed-size processor arrays. `UnsafeMutablePointer` (not
    /// Swift arrays) keeps per-sample element mutation out of exclusivity /
    /// COW checks (SequencerEngine hot path). Counts are fixed after configure().
    private var combs: UnsafeMutablePointer<CombFilter>?
    private var combCount = 0
    private var allpassesL: UnsafeMutablePointer<AllpassFilter>?
    private var allpassesR: UnsafeMutablePointer<AllpassFilter>?
    private var allpassCount = 0
    private var chorusLines: UnsafeMutablePointer<ModDelayLine>?
    private var delayLines: UnsafeMutablePointer<FeedbackDelayLine>?
    private var reverbEcho = FeedbackDelayLine()
    private var gsEcho = GSEcho()
    private var reverbPreLPF = GSSendFilter()
    private var reverbEchoRight = FeedbackDelayLine()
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
    private var acceptsReverb = false
    private var acceptsChorus = false
    private var acceptsDelay = false
    private var wetReverb = LinearSmoothedGain(sampleRate: 48_000)
    /// global in-song reverb-return scale (sound-stage cooperation).
    /// 1.0 is an exact identity (x * 1 == x); chorus / delay are untouched.
    private var reverbReturn = LinearSmoothedGain(
        value: 1, sampleRate: 48_000, smoothSeconds: 0.020)
    private var wetChorus = LinearSmoothedGain(sampleRate: 48_000)
    private var wetDelay = LinearSmoothedGain(sampleRate: 48_000)
    private var reverbDelayFeedback = LinearSmoothedGain(sampleRate: 48_000)
    private var chorusRate = LinearSmoothedGain(sampleRate: 48_000)
    private var chorusDepth = LinearSmoothedGain(sampleRate: 48_000)
    private var delayTimeMs = LinearSmoothedGain(sampleRate: 48_000)
    private var delayFeedback = LinearSmoothedGain(sampleRate: 48_000)

    private var reverbFeedback: Float = 0.88
    private var reverbDamp1: Float = 0.35
    private var reverbDamp2: Float = 0.65
    private var lfoPhase: Float = 0
    private var usesReverbEcho = false
    private var reverbDelayPanning = false
    private var reverbDelayTimeMs: Float = 280
    private var boundReverbDelayFeedback: Float = 0.35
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
    /// Target values bound the idle tail only after the delay ramps settle.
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

    /// Preallocates every delay line + temp buffer. MIDIPlayerEngine calls this under §7.4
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
                a.len =
                    scaled(Self.allpassTunings[i])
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
                FeedbackDelayLine(line: ModDelayLine(buf: alloc(count: delayLen), len: delayLen))
            })
        reverbEcho = FeedbackDelayLine(
            line: ModDelayLine(buf: alloc(count: delayLen), len: delayLen))
        reverbEchoRight = FeedbackDelayLine(
            line: ModDelayLine(buf: alloc(count: delayLen), len: delayLen))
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
        fedMask = 0
        accumulating = false
        everFed = false
        quietFrames = 0
        tailPeak = 0
        resetControls()
    }

    /// A reset must match a fresh unit even if silence precedes the first event.
    private func resetControls() {
        let sampleRate = sampleRateValue
        hasRendered = false
        reverbFeedback = 0.88
        reverbDamp1 = 0.35
        reverbDamp2 = 0.65
        reverbDelayTimeMs = 280
        gsEcho = GSEcho(sampleRate: sampleRate)
        reverbPreLPF = GSSendFilter()
        boundReverbDelayFeedback = 0.35
        acceptsReverb = false
        acceptsChorus = false
        acceptsDelay = false
        wetReverb = LinearSmoothedGain(sampleRate: sampleRate)
        reverbReturn = LinearSmoothedGain(value: 1, sampleRate: sampleRate, smoothSeconds: 0.020)
        wetChorus = LinearSmoothedGain(sampleRate: sampleRate)
        wetDelay = LinearSmoothedGain(sampleRate: sampleRate)
        reverbDelayFeedback = LinearSmoothedGain(value: 0.35, sampleRate: sampleRate)
        chorusRate = LinearSmoothedGain(value: 0.9, sampleRate: sampleRate)
        chorusDepth = LinearSmoothedGain(value: 1.8, sampleRate: sampleRate)
        delayTimeMs = LinearSmoothedGain(value: 300, sampleRate: sampleRate)
        delayFeedback = LinearSmoothedGain(value: 0.35, sampleRate: sampleRate)
        lfoPhase = 0
        usesReverbEcho = false
        reverbDelayPanning = false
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
        reverbEcho = FeedbackDelayLine()
        reverbEchoRight = FeedbackDelayLine()
        modLineCount = 0
        if let sendSmoothers {
            sendSmoothers.deinitialize(count: 48)
            sendSmoothers.deallocate()
        }
        sendSmoothers = nil
    }

    // MARK: - RT-safe control (may be called from the render thread)

    /// Type 2 boundary or System Reset: no routing carries into the next song.
    public func reset() {
        clearTails()
        if let sendSmoothers {
            for i in 0..<48 { sendSmoothers[i].snapTo(0) }
        }
        resetControls()
    }

    /// Idle tail reclamation must not forget the song's parameters or sends.
    private func clearTails() {
        for slab in slabs {
            slab.base.initialize(repeating: 0, count: slab.count)
        }
        resetDiffuseReverb()
        reverbEcho.reset()
        gsEcho.clear()
        reverbPreLPF.clear()
        reverbEchoRight.reset()
        for i in 0..<modLineCount {
            chorusLines![i].idx = 0
            delayLines![i].reset()
        }
        fedMask = 0
        accumulating = false
        everFed = false
        quietFrames = 0
        tailPeak = 0
        idleHoldFrames = 0
    }

    private func resetDiffuseReverb(clearBuffers: Bool = false) {
        for i in 0..<combCount {
            if clearBuffers {
                combs![i].buf.initialize(repeating: 0, count: combs![i].len)
            }
            combs![i].idx = 0
            combs![i].filterStore = 0
        }
        for i in 0..<allpassCount {
            if clearBuffers {
                allpassesL![i].buf.initialize(repeating: 0, count: allpassesL![i].len)
                allpassesR![i].buf.initialize(repeating: 0, count: allpassesR![i].len)
            }
            allpassesL![i].idx = 0
            allpassesR![i].idx = 0
        }
    }

    /// Port-level parameters (GS macro translation). RT-safe: coefficient
    /// swaps + smoother retargets (snaps before the first render, 5 ms ramps
    /// after). `.off` fades the return; switching algorithms clears the old tail.
    public func updateParameters(_ params: EffectParameters) {
        setParameters(params, snap: !hasRendered)
    }

    /// Restore parameters without a ramp at a discontinuity. Does not set sends.
    public func snapParameters(_ params: EffectParameters) {
        setParameters(params, snap: true)
    }

    private func setParameters(_ params: EffectParameters, snap: Bool) {
        let useEcho = params.reverbType == .delay
        let panning = useEcho && params.reverbDelayPanning
        let gsDelay = useEcho && params.gsReverbDelay
        let wasGS = gsEcho.period > 0
        // Only a change of algorithm discards the line and input filter.
        if usesReverbEcho && (!useEcho || panning != reverbDelayPanning || gsDelay != wasGS) {
            reverbEcho.reset(clearBuffer: true)
            gsEcho.clear()
            reverbPreLPF.clear()
            if reverbDelayPanning && !wasGS { reverbEchoRight.reset(clearBuffer: true) }
        } else if useEcho && !usesReverbEcho {
            resetDiffuseReverb(clearBuffers: true)
            reverbPreLPF.clear()
        }
        reverbPreLPF.setPreLowPass(
            params.gsReverbPreLPF <= 7 ? params.gsReverbPreLPF : 0, sampleRate: sampleRateValue)
        usesReverbEcho = useEcho
        reverbDelayPanning = panning
        if !gsDelay { gsEcho.period = 0 }
        if gsDelay {
            // Half the step, not half the total: both taps include the 13-sample base.
            let step = sampleRateValue / 32_000
            let ticks = Double(min(127, params.gsReverbTime)) * 112
            let period = max(1, Int(((13 + ticks) * step).rounded()))
            let feedback = min(0, max(-0.95, params.reverbDelayFeedback))
            if gsEcho.period != period || feedback != boundReverbDelayFeedback { quietFrames = 0 }
            gsEcho.period = period
            gsEcho.leftTap = max(1, Int(((13 + ticks / 2) * step).rounded()))
            boundReverbDelayFeedback = feedback
            reverbDelayFeedback.snapTo(0.35)  // keep the portable smoother settled and nonnegative
        } else if useEcho {
            reverbDelayTimeMs = min(1000, max(1, params.reverbDelayTimeMs))
            boundReverbDelayFeedback = min(0.95, max(0, params.reverbDelayFeedback))
            apply(boundReverbDelayFeedback, to: &reverbDelayFeedback, snap: snap)
        } else {
            let (feedback, damp) = Self.reverbCoefficients(
                params.reverbType, time: params.reverbTime)
            reverbFeedback = feedback
            reverbDamp1 = damp
            reverbDamp2 = 1 - damp
        }
        let limit: Float = gsDelay ? 127 / 64 : 1
        let reverb = params.reverbType == .off ? 0 : min(limit, max(0, params.reverbLevel))
        let chorus = clamp01(params.chorusLevel)
        let delay = clamp01(params.delayLevel)
        // Stop new input immediately, even while old returns are fading out.
        acceptsReverb = reverb > 0
        acceptsChorus = chorus > 0
        acceptsDelay = delay > 0
        // GS Plate: median wet/dry excess +12.65 dB vs 88Emu (Scripts/gs-reference/reverb.md).
        // Trim only the return, after Level, including live writes and restored state.
        let plateTrim: Float = params.gsPlateMacro && params.reverbType == .plate ? 0.23 : 1
        apply(reverb * plateTrim, to: &wetReverb, snap: snap)
        apply(chorus, to: &wetChorus, snap: snap)
        apply(min(10, max(0.05, params.chorusRateHz)), to: &chorusRate, snap: snap)
        apply(min(5, max(0, params.chorusDepthMs)), to: &chorusDepth, snap: snap)
        apply(delay, to: &wetDelay, snap: snap)
        boundDelayTimeMs = min(1000, max(1, params.delayTimeMs))
        boundDelayFeedback = min(0.95, max(0, params.delayFeedback))
        apply(boundDelayTimeMs, to: &delayTimeMs, snap: snap)
        apply(boundDelayFeedback, to: &delayFeedback, snap: snap)
        recomputeIdleHoldFrames()
    }

    /// In-song reverb return scale (0 ... 1.5, 20 ms ramp). RT-safe; the RT
    /// owner calls it. Non-finite / out-of-range values are clamped.
    public func setReverbReturnScale(_ scale: Float) {
        reverbReturn.setTarget(scale.isFinite ? min(max(scale, 0), 1.5) : 1)
    }

    /// Explicit per-channel sends, 0...1. Channels ≥ 16 are ignored. RT-safe.
    public func setChannelSend(channel: UInt8, reverb: Float, chorus: Float, delay: Float) {
        guard channel < 16, let sendSmoothers else { return }
        let base = Int(channel) * 3
        // Zero disconnects new input immediately; existing tails remain in the lines.
        let snap = !hasRendered
        apply(clamp01(reverb), to: &sendSmoothers[base], snap: snap || reverb <= 0)
        apply(clamp01(chorus), to: &sendSmoothers[base + 1], snap: snap || chorus <= 0)
        apply(clamp01(delay), to: &sendSmoothers[base + 2], snap: snap || delay <= 0)
    }

    public func snapChannelSend(channel: UInt8, reverb: Float, chorus: Float, delay: Float) {
        guard channel < 16, let sendSmoothers else { return }
        let base = Int(channel) * 3
        sendSmoothers[base].snapTo(clamp01(reverb))
        sendSmoothers[base + 1].snapTo(clamp01(chorus))
        sendSmoothers[base + 2].snapTo(clamp01(delay))
    }

    private func apply(_ value: Float, to smoother: inout LinearSmoothedGain, snap: Bool) {
        if snap {
            smoother.snapTo(value)
        } else {
            smoother.setTarget(value)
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
        let reverb: Double
        if gsEcho.period > 0 {
            // Inverted repeats decay by magnitude. Allow the input high-pass to
            // settle (~31 time constants), then drain the final delayed samples.
            let period = Double(gsEcho.period)
            reverb = 0.25 * sampleRateValue + period
                + framesToDecay(abs(boundReverbDelayFeedback), period: period)
        } else if usesReverbEcho {
            let echoPeriod = Double(max(2, reverbDelayTimeMs)) * sampleRateValue / 1000
            reverb = framesToDecay(boundReverbDelayFeedback, period: echoPeriod)
        } else {
            var combPeriod: Double = 1
            if let combs {
                for i in 0..<combCount {
                    if combs[i].len > Int(combPeriod) { combPeriod = Double(combs[i].len) }
                }
            }
            reverb = framesToDecay(reverbFeedback, period: combPeriod)
        }
        let delayPeriod = Double(max(2, boundDelayTimeMs)) * sampleRateValue / 1000
        let delay = framesToDecay(boundDelayFeedback, period: delayPeriod)
        // The chorus can outlast both short echoes. Its ring covers the full LFO sweep.
        let chorus = chorusLines?[0].len ?? 0
        idleHoldFrames = max(chorus, Int(max(reverb, delay).rounded(.up)))
    }

    /// Advances every block-smoothed control at the same rate as `mix` would
    /// (the LFO phase needs its per-sample rate, so it is stepped explicitly).
    /// Keeps skip and process paths bit-identical on resume.
    private func advanceIdleSmoothers(by count: Int, rate: Float) {
        wetReverb.advance(by: count)
        if usesReverbEcho { reverbDelayFeedback.advance(by: count) }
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
        channel: UInt8, left: UnsafePointer<Float>, right: UnsafePointer<Float>, count: Int,
        sendOnly: Bool = false, reverbInputGain: Float = 1, preScaledReverb: Bool = false
    ) {
        guard channel < 16, let sendSmoothers else { return }
        precondition(count <= maxBlockValue, "block exceeds configure()d maxBlockFrames (E16 bug)")
        guard let dryL, let dryR, let revIn, let choL, let choR, let dlyL, let dlyR else {
            return  // unconfigured (FluidSynthBackend always configures; defensive)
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
        if !preScaledReverb { fedMask |= 1 << channel }
        let base = Int(channel) * 3
        var blockPeak: Float = 0
        for i in 0..<count {
            let l = left[i]
            let r = right[i]
            blockPeak = max(blockPeak, abs(l), abs(r))
            if !sendOnly {
                dryL[i] += l
                dryR[i] += r
            }
            // Advance send ramps even when an effect is bypassed.
            let rs: Float = preScaledReverb ? 1 : sendSmoothers[base].next()
            let cs: Float = preScaledReverb ? 0 : sendSmoothers[base + 1].next()
            let ds: Float = preScaledReverb ? 0 : sendSmoothers[base + 2].next()
            if acceptsReverb { revIn[i] += (l + r) * 0.5 * rs * reverbInputGain }
            if acceptsChorus {
                choL[i] += l * cs
                choR[i] += r * cs
            }
            if acceptsDelay {
                dlyL[i] += l * ds
                dlyR[i] += r * ds
            }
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
            return  // unconfigured (FluidSynthBackend always configures; defensive)
        }
        let rate = Float(sampleRateValue)
        // Silent channels' send ramps still complete in wall time (exact chunk
        // advance — no signal, so no zipper either way).
        for ch in 0..<16 where fedMask & (1 << ch) == 0 {
            sendSmoothers[ch * 3].advance(by: count)
            sendSmoothers[ch * 3 + 1].advance(by: count)
            sendSmoothers[ch * 3 + 2].advance(by: count)
        }
        let hadInput = accumulating
        fedMask = 0
        accumulating = false
        if !hadInput {
            // Feedback can still write another echo while fading to zero. Start
            // counting the target's decay time only after the last ramp block.
            let delayRamping = !delayFeedback.isSettled || !delayTimeMs.isSettled
                || (usesReverbEcho && !reverbDelayFeedback.isSettled)
            if delayRamping { quietFrames = 0 }
            if everFed && quietFrames == 0 { recomputeIdleHoldFrames() }
            if !everFed || quietFrames >= idleHoldFrames {
                if everFed { clearTails() }
                // Only the skipped path needs this: active tails advance per sample below.
                advanceIdleSmoothers(by: count, rate: rate)
                hasRendered = true
                outL.initialize(repeating: 0, count: count)
                outR.initialize(repeating: 0, count: count)
                return
            }
            if !delayRamping { quietFrames += count }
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
        let echoOffset = usesReverbEcho ? max(2, reverbDelayTimeMs * rate / 1000) : 0
        for i in 0..<count {
            let wetR = wetReverb.next() * reverbReturn.next()
            let wetC = wetChorus.next()
            let wetD = wetDelay.next()
            let cRate = chorusRate.next()
            let cDepthSec = chorusDepth.next() / 1000
            let dOffset = delayTimeMs.next() * rate / 1000
            let dFb = delayFeedback.next()
            // Filter the summed send once, after the GS echo DC blocker but
            // before any reverb feedback. Dry audio and CC93/94 stay untouched.
            let send = gsEcho.period > 0 ? gsEcho.filter(revIn[i]) : Double(revIn[i])
            let input = Float(reverbPreLPF.process(send))
            let revL: Float
            let revR: Float
            if gsEcho.period > 0 {
                revR = reverbEcho.line.read(frames: gsEcho.period)
                revL = reverbDelayPanning ? reverbEcho.line.read(frames: gsEcho.leftTap) : revR
                reverbEcho.line.write(input + boundReverbDelayFeedback * revR)
            } else if reverbDelayPanning {
                // Ping-pong approximation: inject on the left, then cross-feed
                // each damped tap once per echo period, even during silent tails.
                let feedback = reverbDelayFeedback.next()
                revL = reverbEcho.readAndDamp(offset: echoOffset, damping: delayDamping)
                revR = reverbEchoRight.readAndDamp(offset: echoOffset, damping: delayDamping)
                reverbEcho.line.write(input + reverbEchoRight.damped * feedback)
                reverbEchoRight.line.write(reverbEcho.damped * feedback)
            } else if usesReverbEcho {
                let echo = reverbEcho.sample(
                    input, offset: echoOffset, feedback: reverbDelayFeedback.next(),
                    damping: delayDamping)
                revL = echo
                revR = echo
            } else {
                // Reverb: 8 parallel combs → dual 4-stage allpass chains.
                var revSum: Float = 0
                for c in 0..<combCount {
                    revSum += combs[c].sample(
                        input, feedback: reverbFeedback, damp1: reverbDamp1, damp2: reverbDamp2)
                }
                revSum *= 1.0 / Float(max(1, combCount))
                var left = revSum
                var right = revSum
                for a in 0..<allpassCount {
                    left = allpassesL[a].sample(left)
                    right = allpassesR[a].sample(right)
                }
                revL = left
                revR = right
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
            let offset = max(2, dOffset)
            let dlyOutL = delayLines[0].sample(
                dlyL[i], offset: offset, feedback: dFb, damping: delayDamping)
            let dlyOutR = delayLines[1].sample(
                dlyR[i], offset: offset, feedback: dFb, damping: delayDamping)
            outL[i] = dryL[i] + revL * wetR + choOutL * wetC + dlyOutL * wetD
            outR[i] = dryR[i] + revR * wetR + choOutR * wetC + dlyOutR * wetD
        }
        hasRendered = true
    }
}
