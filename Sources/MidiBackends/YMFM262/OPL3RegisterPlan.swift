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
    static func instrumentWrites(
        instrument: WOPLInstrument,
        channel: Int,
        fourOperator: Bool,
        outputLeft: Bool,
        outputRight: Bool,
        tlOffsets: [Int] = []
    ) -> [(address: Int, data: UInt8)] {
        precondition((0..<18).contains(channel))
        // WOPL ops[] order is carrier-first per pair (bank.rs); ymfm
        // operator indices for a channel are [modulator, carrier] pairs:
        let ymfmOps = operatorOpnums(channel: channel, fourOperator: fourOperator)
        let woplOps: [Int] = fourOperator ? [1, 0, 3, 2] : [1, 0]
        var writes: [(Int, UInt8)] = []
        for (slot, ymfmOp) in ymfmOps.enumerated() {
            let woplIndex = woplOps[slot]
            let op = instrument.ops[woplIndex]
            let tlOffset = woplIndex < tlOffsets.count ? tlOffsets[woplIndex] : 0
            let tl = min(63, max(0, Int(op.kslTl & 0x3F) + tlOffset))
            writes.append((register(opnum: ymfmOp, kind: .character), op.avekf))
            writes.append((register(opnum: ymfmOp, kind: .level), (op.kslTl & 0xC0) | UInt8(tl)))
            writes.append((register(opnum: ymfmOp, kind: .attackDecay), op.atdec))
            writes.append((register(opnum: ymfmOp, kind: .sustainRelease), op.susrel))
            writes.append((register(opnum: ymfmOp, kind: .waveform), op.wave))
        }
        let outputBits: UInt8 = (outputLeft ? 0x10 : 0) | (outputRight ? 0x20 : 0)
        writes.append(
            (0xC0 + channelOffset(channel), (instrument.fbConn1 & 0x0F) | outputBits))
        if fourOperator {
            let partner = channel + 3
            writes.append(
                (0xC0 + channelOffset(partner), (instrument.fbConn2 & 0x0F) | outputBits))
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
