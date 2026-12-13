// SPDX-License-Identifier: GPL-3.0-or-later
// E15: de-zippering linear gain smoother (5 ms default, §5.2 item 3).
//
// Sample-exact linear ramps: `setTarget` retriggers from the current value
// (never jumps), `advance` fast-forwards silent owners by whole blocks, and
// `snapTo` sets instantly (initial state before the first render — nothing
// has sounded yet, so no click is possible). Struct, RT-exclusive per owner.

/// Linear ramp smoother. Zero-alloc after `init`; all stepping is RT-safe.
public struct LinearSmoothedGain: Sendable {
    private var currentValue: Float
    private var targetValue: Float
    private var step: Float
    private var remaining: Int
    private let rampSamples: Int

    /// Settled at `value` (no ramp until the first `setTarget`).
    public init(value: Float = 0, sampleRate: Double, smoothSeconds: Double = 0.005) {
        precondition(sampleRate > 0, "sampleRate must be positive")
        precondition(smoothSeconds >= 0, "smoothSeconds must be non-negative")
        self.currentValue = value
        self.targetValue = value
        self.step = 0
        self.remaining = 0
        self.rampSamples = max(1, Int((smoothSeconds * sampleRate).rounded()))
    }

    /// Instant set (pre-render initialization; never ramps).
    public mutating func snapTo(_ value: Float) {
        currentValue = value
        targetValue = value
        step = 0
        remaining = 0
    }

    /// Ramps from the current value to `target` over the smooth interval
    /// (retriggerable mid-ramp without discontinuity).
    public mutating func setTarget(_ target: Float) {
        targetValue = target
        step = (target - currentValue) / Float(rampSamples)
        remaining = rampSamples
    }

    /// One smoothed sample (RT-safe).
    public mutating func next() -> Float {
        if remaining > 0 {
            currentValue += step
            remaining -= 1
            if remaining == 0 { currentValue = targetValue }
        }
        return currentValue
    }

    /// Fast-forwards the ramp by whole blocks (RT-safe, exact: identical to
    /// stepping `next()` sample by sample). For owners with no signal.
    public mutating func advance(by samples: Int) {
        let n = min(max(0, samples), remaining)
        if n > 0 {
            currentValue += step * Float(n)
            remaining -= n
            if remaining == 0 { currentValue = targetValue }
        }
    }

    /// Fills a block (RT-safe).
    public mutating func fill(_ dst: UnsafeMutableBufferPointer<Float>) {
        for i in 0..<dst.count {
            dst[i] = next()
        }
    }

    public var current: Float { currentValue }
    public var isSettled: Bool { remaining == 0 }
}
