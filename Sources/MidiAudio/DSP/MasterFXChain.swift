// SPDX-License-Identifier: GPL-3.0-or-later
// P2-06b: master effect chain (EQ → space → stereo width → crossfeed) inserted in the
// render sub-block callback after the backend mix and before master gain,
// limiter and tap.
//
// Signal flow (per sub-block, in place):
//   x  = EQ10(in)                       (Auto-Headroom folded into EQ)
//   wet = Σ slotGain_k · Bank_k(x)       (≤ 2 Banks: crossfade / hard fade)
//   y  = (dry · x + wet · tailFade) → M/S width → headphone crossfeed → trim
//        (crossfeed is the last stereo stage: it sees the final left/right
//        image and the limiter after the chain sees its output)
//   out = (1 − w)·in + w·y               (w: 50 ms equal-gain engage/disengage)
//
// Bypass: when `w == 0` and nothing is engaged the chain returns without
// touching the buffers (bit-exact Phase 1 output).
//
// Everything is preallocated in `init`; `apply`, `hardClear` and `process`
// are allocation-free. Chunks are split at every internal transition (end
// of crossfade / engage ramp), so the output does not depend on how the
// caller partitions the blocks.
import Foundation
import MidiEngineCore

public final class MasterFXChain: @unchecked Sendable {
    /// Preset / seat crossfade (equal-power).
    public static let crossfadeSeconds = 0.100
    /// Engage / disengage fade (equal-gain).
    public static let engageSeconds = 0.050
    /// Old-tail fade at a hard boundary with an existing mute window.
    public static let hardFadeSeconds = 0.005
    /// Natural-end cap and its final wet fade.
    public static let tailCapSeconds = 4.0
    public static let tailFadeSeconds = 0.5

    public let sampleRate: Double
    public let maxBlockFrames: Int

    private struct SlotTarget: Equatable {
        var config: SoundStageBankConfig?
        var amount: Float
    }

    private enum CrossfadeKind { case equalPower, linearOut }

    private let eq: EQ10
    private let crossfeed: HeadphoneCrossfeed
    private let banks: [SoundStageBank]
    private var active = 0  // slot receiving the current content
    private var outgoing: Int?  // slot fading out
    private var current = SlotTarget(config: nil, amount: 0)  // active slot's target
    private var desired = SlotTarget(config: nil, amount: 0)  // latest request
    private var xfKind = CrossfadeKind.equalPower
    private var xfTotal = 0
    private var xfRemaining = 0
    private var outgoingFed = true

    // Engage ramp.
    private var w: Float = 0
    private var wTarget: Float = 0
    private var wRem = 0
    private var wStep: Float = 0
    private let engageFrames: Int
    private let crossfadeFrames: Int
    private let hardFadeFrames: Int
    private var wantActive = false

    private var dry: LinearSmoothedGain
    private var width: LinearSmoothedGain
    private var trim: LinearSmoothedGain
    private var latest = SoundStageRT()

    private let rawL: UnsafeMutablePointer<Float>
    private let rawR: UnsafeMutablePointer<Float>
    private let wetL: UnsafeMutablePointer<Float>  // 2 slots × 2 channels
    private let wetR: UnsafeMutablePointer<Float>
    private let zero: UnsafeMutablePointer<Float>

    /// Bank passes executed (tests: zero-cost bypass check).
    public private(set) var bankBlocks = 0
    public private(set) var processedBlocks = 0
    public private(set) var hardClears = 0

    public init(sampleRate: Double, maxBlockFrames: Int = 4096) {
        precondition(sampleRate > 0 && maxBlockFrames > 0)
        self.sampleRate = sampleRate
        self.maxBlockFrames = maxBlockFrames
        eq = EQ10(sampleRate: sampleRate)
        crossfeed = HeadphoneCrossfeed(sampleRate: sampleRate)
        banks = [SoundStageBank(sampleRate: sampleRate), SoundStageBank(sampleRate: sampleRate)]
        engageFrames = max(1, Int((Self.engageSeconds * sampleRate).rounded()))
        crossfadeFrames = max(1, Int((Self.crossfadeSeconds * sampleRate).rounded()))
        hardFadeFrames = max(1, Int((Self.hardFadeSeconds * sampleRate).rounded()))
        dry = LinearSmoothedGain(value: 1, sampleRate: sampleRate, smoothSeconds: 0.020)
        width = LinearSmoothedGain(value: 1, sampleRate: sampleRate, smoothSeconds: 0.020)
        trim = LinearSmoothedGain(value: 1, sampleRate: sampleRate, smoothSeconds: 0.020)
        func buf(_ n: Int) -> UnsafeMutablePointer<Float> {
            let p = UnsafeMutablePointer<Float>.allocate(capacity: n)
            p.initialize(repeating: 0, count: n)
            return p
        }
        rawL = buf(maxBlockFrames)
        rawR = buf(maxBlockFrames)
        wetL = buf(maxBlockFrames * 2)
        wetR = buf(maxBlockFrames * 2)
        zero = buf(maxBlockFrames)
    }

    deinit {
        for p in [rawL, rawR, wetL, wetR, zero] { p.deallocate() }
    }

    // MARK: Introspection (tests / UI diagnostics)

    /// True while the chain leaves the buffers untouched (Identity state).
    public var isBypassed: Bool { w == 0 && wRem == 0 && !wantActive }
    public var isEngaged: Bool { !isBypassed }
    public var generation: UInt32 { latest.generation }

    // MARK: Settings (RT-safe)

    /// Installs a validated snapshot (block start). Latest request wins; a
    /// config change while a crossfade runs is queued (one slot).
    public func apply(_ rt: SoundStageRT) {
        latest = rt
        let wantNow = rt.enabled && !rt.isEffectIdentity
        let target = SlotTarget(config: rt.bank, amount: rt.spaceAmount)
        if wantNow {
            if isBypassed {
                // Identity → engage: install at once, the 50 ms fade hides it.
                clearBanks()
                eq.setTarget(gainsDB: rt.eqGainsDB, headroomDB: rt.eqHeadroomDB)
                eq.reset()
                crossfeed.snap(enabled: rt.headphoneCrossfeed)
                installActive(target)
                dry.snapTo(rt.dryGain)
                width.snapTo(rt.stereoWidth)
                trim.snapTo(Self.linear(rt.outputTrimDB))
            } else {
                eq.setTarget(gainsDB: rt.eqGainsDB, headroomDB: rt.eqHeadroomDB)
                crossfeed.setEnabled(rt.headphoneCrossfeed)
                dry.setTarget(rt.dryGain)
                width.setTarget(rt.stereoWidth)
                trim.setTarget(Self.linear(rt.outputTrimDB))
                requestSlot(target)
            }
            wantActive = true
            startRamp(to: 1)
        } else if wantActive || !isBypassed {
            // Disengage: keep the old processed state while fading to raw.
            wantActive = false
            startRamp(to: 0)
        } else {
            wantActive = false
        }
    }

    private static func linear(_ db: Float) -> Float {
        AudioMath.linearGain(fromDB: db)
    }

    private func startRamp(to target: Float) {
        guard target != wTarget || wRem > 0 else { return }
        wTarget = target
        let d = target - w
        if d == 0 {
            wRem = 0
            wStep = 0
        } else {
            wRem = max(1, Int((Double(abs(d)) * Double(engageFrames)).rounded()))
            wStep = d / Float(wRem)
        }
    }

    private func installActive(_ t: SlotTarget) {
        let bank = banks[active]
        if let cfg = t.config {
            bank.apply(cfg)
            bank.snapSpaceAmount(t.amount)
        }
        current = t
        desired = t
    }

    private func requestSlot(_ t: SlotTarget) {
        desired = t
        reconcile()
    }

    /// Applies `desired` to the slots: amount-only changes go to the active
    /// Bank's smoother, config changes start a crossfade (queued while one
    /// is running — only the latest request survives).
    private func reconcile() {
        if desired.config == current.config {
            if desired.amount != current.amount {
                current.amount = desired.amount
                if current.config != nil { banks[active].setSpaceAmount(desired.amount) }
            }
            return
        }
        guard xfRemaining == 0 else { return }  // queued: runs when the fade ends
        let old = active
        let new = 1 - active
        banks[new].clear()
        if let cfg = desired.config {
            banks[new].apply(cfg)
            banks[new].snapSpaceAmount(desired.amount)
        }
        outgoing = current.config != nil ? old : nil
        outgoingFed = true
        active = new
        current = desired
        xfKind = .equalPower
        xfTotal = crossfadeFrames
        xfRemaining = crossfadeFrames
    }

    private func clearBanks() {
        banks[0].clear()
        banks[1].clear()
        outgoing = nil
        xfRemaining = 0
        xfTotal = 0
    }

    /// Control side, before any render: completes a pending engage / disengage
    /// ramp at once (export and launch start in the final state).
    public func snapEngage() {
        w = wTarget
        wRem = 0
        wStep = 0
        if wTarget == 0 { finishDisengage() }
        crossfeed.snap(enabled: latest.headphoneCrossfeed && wTarget != 0)
        dry.snapTo(latest.dryGain)
        width.snapTo(latest.stereoWidth)
        trim.snapTo(Self.linear(latest.outputTrimDB))
    }

    // MARK: Hard boundary (Stop / Seek / commitSong / Type 2 / fade end)

    /// Drops every tail and filter memory so the old content cannot leak
    /// into the new one. `fadeOldTail` (command boundaries that arrive with a
    /// block-start mute window) fades the old wet over 5 ms while the new
    /// content runs in a cleared Bank; otherwise the cut is immediate. A
    /// boundary that arrives mid-fade clears everything at once.
    public func hardClear(fadeOldTail: Bool) {
        hardClears += 1
        if isBypassed {
            return  // banks / EQ already clean (disengage clears them)
        }
        let settled = wRem == 0 && w == 1 && wantActive
        if fadeOldTail, settled, xfRemaining == 0, current.config != nil {
            let old = active
            let new = 1 - active
            banks[new].clear()
            banks[new].apply(current.config!)
            banks[new].snapSpaceAmount(current.amount)
            outgoing = old
            outgoingFed = false
            active = new
            xfKind = .linearOut
            xfTotal = hardFadeFrames
            xfRemaining = hardFadeFrames
        } else {
            clearBanks()
            if let cfg = desired.config {
                banks[active].apply(cfg)
                banks[active].snapSpaceAmount(desired.amount)
            } else if let cfg = current.config {
                banks[active].apply(cfg)
                banks[active].snapSpaceAmount(current.amount)
            }
            if desired.config != current.config { current = desired }
            // Settle fades: engage completes, disengage ends in Identity.
            w = wTarget
            wRem = 0
            wStep = 0
            if wTarget == 0 { finishDisengage() }
        }
        eq.reset()
        crossfeed.snap(enabled: latest.headphoneCrossfeed && wTarget != 0)
        dry.snapTo(latest.dryGain)
        width.snapTo(latest.stereoWidth)
        trim.snapTo(Self.linear(latest.outputTrimDB))
    }

    private func finishDisengage() {
        clearBanks()
        eq.reset()
        crossfeed.snap(enabled: false)
        current = SlotTarget(config: nil, amount: 0)
        desired = current
        wantActive = false
        w = 0
        wTarget = 0
        wRem = 0
    }

    // MARK: Process (RT)

    /// In-place stereo processing. `tailElapsedFrames` is the frames already
    /// spent in the natural-end tail before this block (`-1` = not in a
    /// tail); the last 0.5 s before the 4 s cap fades the wet signal out.
    public func process(
        left: UnsafeMutablePointer<Float>, right: UnsafeMutablePointer<Float>, frames: Int,
        tailElapsedFrames: Int64 = -1
    ) {
        guard frames > 0, !isBypassed else { return }
        var done = 0
        while done < frames {
            var n = min(frames - done, maxBlockFrames)
            if xfRemaining > 0 { n = min(n, xfRemaining) }
            if wRem > 0 { n = min(n, wRem) }
            processChunk(
                left + done, right + done, n,
                tailStart: tailElapsedFrames >= 0 ? tailElapsedFrames + Int64(done) : -1)
            done += n
            if xfRemaining > 0 { xfRemaining -= n }
            // Transitions at exact frames.
            if xfRemaining == 0, xfTotal > 0 {
                if let o = outgoing { banks[o].clear() }
                outgoing = nil
                xfTotal = 0
                reconcile()
            }
            if wRem == 0, w != wTarget { w = wTarget }
            if wRem == 0, wTarget == 0, !wantActive, w == 0 {
                finishDisengage()
                return
            }
            if isBypassed { return }
        }
    }

    private func processChunk(
        _ l: UnsafeMutablePointer<Float>, _ r: UnsafeMutablePointer<Float>, _ n: Int,
        tailStart: Int64
    ) {
        processedBlocks += 1
        let mixing = w != 1 || wRem > 0
        if mixing {
            rawL.update(from: l, count: n)
            rawR.update(from: r, count: n)
        }
        eq.process(left: l, right: r, count: n)

        // Wet from running slots.
        let aOn = current.config != nil
        var haveWet = false
        if aOn {
            banks[active].process(
                inL: l, inR: r, outL: wetL + active * maxBlockFrames,
                outR: wetR + active * maxBlockFrames, frames: n)
            bankBlocks += 1
            haveWet = true
        }
        if let o = outgoing {
            let fed = outgoingFed
            banks[o].process(
                inL: fed ? UnsafePointer(l) : UnsafePointer(zero),
                inR: fed ? UnsafePointer(r) : UnsafePointer(zero),
                outL: wetL + o * maxBlockFrames, outR: wetR + o * maxBlockFrames, frames: n)
            bankBlocks += 1
            haveWet = true
        }

        let cap = Int64(Self.tailCapSeconds * sampleRate)
        let fadeLen = Int64(Self.tailFadeSeconds * sampleRate)
        let fadeBegin = cap - fadeLen
        let inTail = tailStart >= 0 && tailStart + Int64(n) > fadeBegin

        let aW = wetL + active * maxBlockFrames
        let aWR = wetR + active * maxBlockFrames
        let oIdx = outgoing ?? 0
        let oW = wetL + oIdx * maxBlockFrames
        let oWR = wetR + oIdx * maxBlockFrames
        let xfActive = xfRemaining > 0
        let hasOut = outgoing != nil
        let chunkStart = xfTotal - xfRemaining
        let halfPi = Float.pi / 2

        let widthMoving = !width.isSettled || width.current != 1
        for i in 0..<n {
            let dryG = dry.next()
            var x = l[i] * dryG
            var y = r[i] * dryG
            if haveWet {
                var gIn: Float = 1
                var gOut: Float = 0
                if xfActive {
                    let p = Float(chunkStart + i) / Float(xfTotal)
                    if xfKind == .equalPower {
                        gOut = cos(p * halfPi)
                        gIn = aOn ? sin(p * halfPi) : 0
                        if !aOn { gIn = 0 }
                    } else {
                        gOut = 1 - p
                        gIn = 1
                    }
                } else if !aOn {
                    gIn = 0
                }
                var wl: Float = aOn ? aW[i] * gIn : 0
                var wr: Float = aOn ? aWR[i] * gIn : 0
                if hasOut {
                    wl += oW[i] * gOut
                    wr += oWR[i] * gOut
                }
                if inTail {
                    let pos = tailStart + Int64(i)
                    let tg = pos <= fadeBegin ? 1 : Float(max(0, cap - pos)) / Float(fadeLen)
                    wl *= tg
                    wr *= tg
                }
                x += wl
                y += wr
            }
            l[i] = x
            r[i] = y
        }

        if widthMoving {
            for i in 0..<n {
                let wd = width.next()
                let m = (l[i] + r[i]) * 0.5
                let s = (l[i] - r[i]) * 0.5 * wd
                l[i] = m + s
                r[i] = m - s
            }
        }
        crossfeed.process(left: l, right: r, count: n)
        if !trim.isSettled || trim.current != 1 {
            for i in 0..<n {
                let g = trim.next()
                l[i] *= g
                r[i] *= g
            }
        }

        if mixing {
            if wRem > 0 {
                for i in 0..<n {
                    let wi = w + wStep * Float(i + 1)
                    l[i] = rawL[i] + (l[i] - rawL[i]) * wi
                    r[i] = rawR[i] + (r[i] - rawR[i]) * wi
                }
                wRem -= n
                w += wStep * Float(n)
                if wRem <= 0 {
                    wRem = 0
                    w = wTarget
                }
            } else {
                let wi = w
                for i in 0..<n {
                    l[i] = rawL[i] + (l[i] - rawL[i]) * wi
                    r[i] = rawR[i] + (r[i] - rawR[i]) * wi
                }
            }
        }
    }
}
