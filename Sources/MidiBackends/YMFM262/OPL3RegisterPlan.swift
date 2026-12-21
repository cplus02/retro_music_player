// SPDX-License-Identifier: GPL-3.0-or-later
// Pure register-write planning for the YMF262 (OPL3). No chip calls here:
// every function returns a deterministic [(address, data)] list the WP2b
// driver feeds to cymf262_write in order.

import Foundation

enum OPL3RhythmKind: CaseIterable, Equatable {
    case bassDrum
    case snare
    case tomTom
    case cymbal
    case hiHat

    /// BD register key bit (bit 4...0, bass first).
    var bdBit: UInt8 {
        switch self {
        case .bassDrum: return 0x10
        case .snare: return 0x08
        case .tomTom: return 0x04
        case .cymbal: return 0x02
        case .hiHat: return 0x01
        }
    }

    init?(woplFlags: UInt8) {
        switch woplFlags & 0x38 {
        case 0x08: self = .bassDrum
        case 0x10: self = .snare
        case 0x18: self = .tomTom
        case 0x20: self = .cymbal
        case 0x28: self = .hiHat
        default: return nil
        }
    }
}

enum OPL3RegisterPlan {
    enum RegKind: Int {
        case character = 0x20
        case level = 0x40
        case attackDecay = 0x60
        case sustainRelease = 0x80
        case waveform = 0xE0
    }

    /// ymfm `(opnum % 18) + 2 * ((opnum % 18) / 6) + 0x100 * (opnum / 18)`.
    static func operatorOffset(_ opnum: Int) -> Int {
        precondition((0..<36).contains(opnum))
        return (opnum % 18) + 2 * ((opnum % 18) / 6) + 0x100 * (opnum / 18)
    }

    /// ymfm `(chnum % 9) + 0x100 * (chnum / 9)`.
    static func channelOffset(_ channel: Int) -> Int {
        precondition((0..<18).contains(channel))
        return (channel % 9) + 0x100 * (channel / 9)
    }

    /// ymfm operator_map opnums for a channel: 2-op `[mod, mod+3]`;
    /// 4-op chains the partner channel's pair as well.
    static func operatorOpnums(channel: Int, fourOperator: Bool) -> [Int] {
        precondition((0..<18).contains(channel))
        let bankBase = (channel / 9) * 18
        let within = channel % 9
        let modBase = bankBase + within + 3 * (within / 3)
        return fourOperator
            ? [modBase, modBase + 3, modBase + 6, modBase + 9]
            : [modBase, modBase + 3]
    }

    static func register(opnum: Int, kind: RegKind) -> Int {
        kind.rawValue + operatorOffset(opnum)
    }

    /// MIDI note (fractional allowed) -> hardware register values:
    /// block 0...7 (the B0 bit 2-4 field) and F-number 0...1023,
    /// normalized so the F-number lands in [512, 1023] whenever the
    /// block range allows (block 0 below that). Derivation: the YMF262
    /// sounds at `f = fnum * 2^block * clock / (288 * 2^20)`, so with
    /// `steps = freq * 288 * 2^20 / clock`, `block = clamp(floor(log2(steps)) - 9)`
    /// and `fnum = clamp(round(steps / 2^block))`. At the default clock:
    /// MIDI 0 -> (0, 172), 24 -> (0, 690), 60 -> (3, 690), 69 -> (4, 580),
    /// 108 -> (7, 690), and >= ~115 saturates at (7, 1023) (~6,208 Hz,
    /// the chip ceiling). Non-finite input maps to (0, 0); finite input
    /// is clamped to MIDI 0...127 first, so results are monotonic in the
    /// note value when read as `(block << 10) | fnum`.
    static func pitch(midiNote: Double, masterClock: Double = 14_318_180) -> (block: Int, fnum: Int)
    {
        guard midiNote.isFinite else { return (block: 0, fnum: 0) }
        let clamped = min(max(midiNote, 0), 127)
        let freq = 440.0 * pow(2.0, (clamped - 69) / 12)
        let steps = freq * 1_048_576.0 * 288.0 / masterClock
        let block = min(7, max(0, Int(floor(log2(max(steps, 1)))) - 9))
        let fnum = min(1023, max(0, Int((steps / Double(1 << block)).rounded())))
        return (block: block, fnum: fnum)
    }

    /// Physical operator multipliers by `avekf` low-nibble code.
    /// ymfm `ymfm_opl.cpp:307-312`: the multiple is stored x.1
    /// ("0 means 0.5") with the low bit replaced via `0xc2aa`,
    /// giving x.1 values 0,1,...,10,10,12,12,15,15 (then `*2`, with
    /// 0 mapped to 1). Divided back by 2, the physical table is
    /// 0.5,1,...,10,10,12,12,15,15 -- NOT linear: codes 11 and 13
    /// duplicate 10x and 12x, and codes 14/15 are both 15x.
    /// Duplicate values resolve to their first (lowest) code when
    /// `foldedAvekf` picks a nearest code.
    private static let physicalMultipliers: [Double] = [
        0.5, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 10, 12, 12, 15, 15,
    ]

    /// Physical operator multiplier for an `avekf` low-nibble code
    /// (see `physicalMultipliers`). Masked to codes 0...15.
    static func operatorMultiplier(code: UInt8) -> Double {
        physicalMultipliers[Int(code & 0x0F)]
    }

    /// High-pitch octave fold: like `pitch(midiNote:)` but, instead of
    /// saturating at block 7 / fnum 1023 (~6,208 Hz, MIDI ~114.8), folds
    /// the base pitch down by whole octaves until block/fnum are
    /// representable. `octaveFold` is the fold count the caller must
    /// also apply to every operator multiplier (see
    /// `foldedAvekf(_:octaveFold:)`). That preserves an operator's
    /// sounding pitch only where the doubled multiplier is exactly
    /// representable; where it saturates at 15x the operator partial
    /// is mistuned (see `foldedAvekf`) -- saturation does NOT keep
    /// correct pitch.
    ///
    /// Contract (for the backend that consumes this):
    /// - Pure and stateless: recompute from the *original* note on every
    ///   pitch change (note-on, bend, portamento). Never fold an
    ///   already-folded result.
    /// - In the directly representable range (fold == 0, roughly
    ///   MIDI <= 114.8 at the default clock) block/fnum are identical
    ///   to `pitch(midiNote:)` and multipliers stay untouched.
    /// - `octaveFold` is one value per voice: apply the same fold to
    ///   the shared A0/B0 pitch and to *every* operator of the voice.
    /// - The folded block/fnum base frequency tracks the target at
    ///   MIDI 0...127 (within fnum rounding); folded block/fnum never
    ///   saturate. Per-operator pitch additionally depends on the
    ///   folded multiplier and is exact only when representable.
    ///   Unlike `pitch(midiNote:)`, finite input above 127 is folded
    ///   from its true value, not clamped to 127 first, so
    ///   bend/offset overshoot keeps its intended pitch class.
    /// - Non-finite input maps to (0, 0, fold 0) like `pitch`;
    ///   notes below 0 clamp to MIDI 0 with fold 0 (no low fold).
    /// - A huge positive note (e.g. a WOPL `Int16` offset applied to
    ///   MIDI 127) is reduced by whole octaves *before* the
    ///   frequency/power calculation, via a remainder that keeps
    ///   its pitch class, so `pow`/`log2` only ever see a note in
    ///   MIDI 115...127 and cannot overflow to infinity (whose
    ///   `Int(...)` conversion would trap). The returned fold is
    ///   the true octave count while it fits in `Int` and saturates
    ///   at `Int.max` beyond that; `foldedAvekf` saturates for any
    ///   fold >= 5, so the capped fold is acoustically identical.
    ///   Block/fnum are derived from the single `steps` value
    ///   below, with the same rounding as `pitch`, never by
    ///   re-entering `pitch` (which would recompute pow/log2).
    static func foldedPitch(
        midiNote: Double, masterClock: Double = 14_318_180
    ) -> (block: Int, fnum: Int, octaveFold: Int) {
        guard midiNote.isFinite else { return (block: 0, fnum: 0, octaveFold: 0) }
        let clampedLow = max(midiNote, 0)
        // Octave-reduce above MIDI 127 into [115, 127) by remainder
        // (pitch class preserved) before any pow/log2. Notes at or
        // below 127 keep the exact path below; the block-derived
        // fold then handles the ~114.8 ceiling as before.
        var preFold = 0
        var reduced = clampedLow
        if reduced > 127 {
            let octaves = floor((reduced - 115) / 12)
            preFold = octaves >= Double(Int.max) ? Int.max : Int(octaves)
            reduced = 115 + (reduced - 115).truncatingRemainder(dividingBy: 12)
        }
        let freq = 440.0 * pow(2.0, (reduced - 69) / 12)
        let steps = freq * 1_048_576.0 * 288.0 / masterClock
        // Unclamped block: > 7 exactly when the frequency exceeds the
        // block-7/fnum-1023 ceiling, i.e. when `pitch` would saturate.
        // `reduced <= 127` keeps `steps` finite for any sane clock,
        // so this conversion cannot trap on the note value.
        let unclampedBlock = Int(floor(log2(max(steps, 1)))) - 9
        let fold = max(0, unclampedBlock - 7)
        let block = min(7, max(0, unclampedBlock))
        // Same rounding as `pitch`, applied once to the folded
        // steps: dividing by 2^fold is the octave fold itself.
        let foldedSteps = scalbn(steps, -fold)
        let fnum = min(1023, max(0, Int((foldedSteps / Double(1 << block)).rounded())))
        let totalFold = preFold > Int.max - fold ? Int.max : preFold + fold
        return (block: block, fnum: fnum, octaveFold: totalFold)
    }

    /// `avekf` byte (0x20 character register) for an operator whose
    /// voice pitch was folded down `octaveFold` octaves by
    /// `foldedPitch`: picks the code whose *physical* multiplier
    /// (see `operatorMultiplier(code:)`) is nearest (in cents) to
    /// the original multiplier times 2^octaveFold. The high nibble
    /// (detune bits) is preserved.
    ///
    /// This must be applied to the instrument's *original* `avekf`
    /// on every pitch change, never to a previously folded byte:
    /// when a bend returns into the unfolded range the fold is 0
    /// and the original byte comes back exactly, restoring timbre.
    ///
    /// Exact doubling, by fold (physical, not encoding arithmetic;
    /// e.g. code 2 (2x) -> code 4 (4x) at fold 1, code 3 (3x) ->
    /// code 6 (6x)): fold 1 codes 0...6 (0.5x->1x ... 6x->12x),
    /// fold 2 codes 0...3, fold 3 codes 0...1, fold 4 code 0.
    /// Every other target has no exact code and is clamped to the
    /// nearest representable multiplier (code 14, the first 15x
    /// code -- codes 14/15 are both 15x, likewise 10/11 and 12/13):
    /// fold 1 code 7 (7x->14x target) lands on 15x, ~+119 cents
    /// sharp; targets above 15x sound flat (code 8 / fold 1:
    /// 15/16 of target, ~-112 cents; code 15 / fold 1: a full
    /// octave flat). A saturated operator does NOT sound at the
    /// correct pitch -- only its base block/fnum (and exactly
    /// doubled operators) stay in tune. Fold <= 0 returns `avekf`
    /// unchanged.
    static func foldedAvekf(_ avekf: UInt8, octaveFold: Int) -> UInt8 {
        guard octaveFold > 0 else { return avekf }
        let highNibble = avekf & 0xF0
        // Any fold >= 5 puts even the smallest multiplier (0.5x) at
        // >= 16x > 15x, so code 14 (first 15x code) is nearest for
        // every operator. Short-circuit before any shift/pow or
        // search, so arbitrarily large folds cannot overflow.
        guard octaveFold < 5 else { return highNibble | 0x0E }
        let target = operatorMultiplier(code: avekf) * Double(1 << octaveFold)
        var bestCode: UInt8 = 0x0E
        var bestError = Double.infinity
        for code in 0...15 {
            let multiplier = physicalMultipliers[code]
            // Ratio >= 1, monotonic in cents; avoids log per code.
            // Strict `<` keeps the first code for duplicate
            // physical values (10 before 11, 12 before 13, 14 before 15).
            let error = multiplier >= target ? multiplier / target : target / multiplier
            if error < bestError {
                bestError = error
                bestCode = UInt8(code)
                if error == 1 { break }
            }
        }
        return highNibble | bestCode
    }

    /// The `0x104` four-operator enable bit for a pair master channel
    /// (pairs 0+3, 1+4, 2+5 → bits 0-2; 9+12, 10+13, 11+14 → bits 3-5).
    static func fourOperatorBit(masterChannel: Int) -> Int {
        precondition([0, 1, 2, 9, 10, 11].contains(masterChannel))
        return masterChannel < 9 ? masterChannel : masterChannel - 6
    }

    /// Computes the next `0x104` four-operator byte: preserves every
    /// other pair's bit, sets/clears only this master's bit. The driver
    /// owns each chip's current byte and writes it (before the operator
    /// registers) whenever a 4-op allocation changes.
    static func fourOperatorByte(current: UInt8, masterChannel: Int, enabled: Bool) -> UInt8 {
        let bit = UInt8(1 << fourOperatorBit(masterChannel: masterChannel))
        return enabled ? current | bit : current & ~bit
    }

    /// Full register write sequence to program an instrument on a slot.
    /// `tlOffsets` is indexed by WOPL operator index (0 = carrier of the
    /// first pair, 1 = its modulator, 2/3 = second pair in 4-op mode);
    /// missing entries count as 0. The `0x104` fourop byte is NOT part of
    /// this plan (it is chip-global state the driver maintains via
    /// `fourOperatorByte(current:masterChannel:enabled:)`).
    ///
    /// `secondVoice` optionally programs a pseudo-4op second voice
    /// (WOPL ops 2/3) as an independent 2-op voice on another channel:
    /// `modulator`/`carrier` are its WOPL ops[3]/ops[2], `fbConn` its
    /// low-nibble fbConn2 bits, and the TL offsets its tlOffsets[3]/[2].
    private static func appendOperatorWrites(
        _ writes: inout [(Int, UInt8)], op: WOPLOpRegs, tlOffset: Int, ymfmOp: Int
    ) {
        let tl = min(63, max(0, Int(op.kslTl & 0x3F) + tlOffset))
        writes.append((register(opnum: ymfmOp, kind: .character), op.avekf))
        writes.append(
            (register(opnum: ymfmOp, kind: .level), (op.kslTl & 0xC0) | UInt8(tl)))
        writes.append((register(opnum: ymfmOp, kind: .attackDecay), op.atdec))
        writes.append((register(opnum: ymfmOp, kind: .sustainRelease), op.susrel))
        writes.append((register(opnum: ymfmOp, kind: .waveform), op.wave))
    }

    static func instrumentWrites(
        instrument: WOPLInstrument,
        channel: Int,
        fourOperator: Bool,
        outputLeft: Bool,
        outputRight: Bool,
        tlOffsets: [Int] = [],
        secondVoice: (
            channel: Int, modulator: WOPLOpRegs, carrier: WOPLOpRegs, fbConn: UInt8,
            modulatorTlOffset: Int, carrierTlOffset: Int
        )? = nil
    ) -> [(address: Int, data: UInt8)] {
        precondition((0..<18).contains(channel))
        // WOPL ops[] order is carrier-first per pair (bank.rs); ymfm
        // operator indices for a channel are [modulator, carrier] pairs:
        let ymfmOps = operatorOpnums(channel: channel, fourOperator: fourOperator)
        let woplOps: [Int] = fourOperator ? [1, 0, 3, 2] : [1, 0]
        var writes: [(Int, UInt8)] = []
        for (slot, ymfmOp) in ymfmOps.enumerated() {
            let woplIndex = woplOps[slot]
            let tlOffset = woplIndex < tlOffsets.count ? tlOffsets[woplIndex] : 0
            appendOperatorWrites(
                &writes, op: instrument.ops[woplIndex], tlOffset: tlOffset, ymfmOp: ymfmOp)
        }
        let outputBits: UInt8 = (outputLeft ? 0x10 : 0) | (outputRight ? 0x20 : 0)
        writes.append(
            (0xC0 + channelOffset(channel), (instrument.fbConn1 & 0x0F) | outputBits))
        if fourOperator {
            let partner = channel + 3
            writes.append(
                (0xC0 + channelOffset(partner), (instrument.fbConn2 & 0x0F) | outputBits))
        }
        if let secondVoice {
            let opnums = operatorOpnums(channel: secondVoice.channel, fourOperator: false)
            for slot in 0..<2 {
                let isModulator = slot == 0
                appendOperatorWrites(
                    &writes,
                    op: isModulator ? secondVoice.modulator : secondVoice.carrier,
                    tlOffset: isModulator
                        ? secondVoice.modulatorTlOffset : secondVoice.carrierTlOffset,
                    ymfmOp: opnums[slot])
            }
            writes.append(
                (
                    0xC0 + channelOffset(secondVoice.channel),
                    (secondVoice.fbConn & 0x0F) | outputBits
                ))
        }
        return writes
    }

    /// A0/B0 key-on: bit5 key-on, bits 4-2 block, bits 1-0 F-number high.
    static func keyOnWrites(
        channel: Int, block: Int, fnum: Int
    ) -> [(address: Int, data: UInt8)] {
        let base = channelOffset(channel)
        return [
            (0xA0 + base, UInt8(fnum & 0xFF)),
            (0xB0 + base, UInt8(0x20 | ((block & 7) << 2) | ((fnum >> 8) & 0x03))),
        ]
    }

    static func keyOffWrites(
        channel: Int, block: Int, fnum: Int
    ) -> [(address: Int, data: UInt8)] {
        let base = channelOffset(channel)
        return [
            (0xA0 + base, UInt8(fnum & 0xFF)),
            (0xB0 + base, UInt8(((block & 7) << 2) | ((fnum >> 8) & 0x03))),
        ]
    }

    /// Rhythm-mode operator assignment (libADLMIDI g_operatorsMap):
    /// each drum uses only its own operator(s); the other operator(s) of
    /// the shared physical channel must not be touched. `woplIndex` is
    /// the WOPL ops[] index feeding that operator (carrier-first pairs).
    static func rhythmOperatorSpecs(
        _ kind: OPL3RhythmKind
    ) -> [(opnum: Int, woplIndex: Int, isCarrier: Bool)] {
        switch kind {
        case .bassDrum: return [(12, 1, false), (15, 0, true)]
        case .snare: return [(16, 0, true)]
        case .tomTom: return [(14, 1, false)]
        case .cymbal: return [(17, 0, true)]
        case .hiHat: return [(13, 1, false)]
        }
    }

    /// BD (0xBD): bit7 deep tremolo, bit6 deep vibrato, bit5 rhythm mode,
    /// bits 4-0 per-kind key bits.
    static func rhythmWrites(
        rhythmEnabled: Bool, deepTremolo: Bool, deepVibrato: Bool,
        triggers: Set<OPL3RhythmKind>
    ) -> [(address: Int, data: UInt8)] {
        var value: UInt8 = 0
        if deepTremolo { value |= 0x80 }
        if deepVibrato { value |= 0x40 }
        if rhythmEnabled {
            value |= 0x20
            for kind in triggers { value |= kind.bdBit }
        }
        return [(0xBD, value)]
    }
}
