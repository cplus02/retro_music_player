// SPDX-License-Identifier: GPL-3.0-or-later
// Pure voice-allocation state machine for the YMF262 driver (WP2a).
// No chip calls, no diagnostics: allocation results tell the driver
// (WP2b) which physical slots to program, which evicted slots to
// key off first, and whether a 4-operator request degraded.

struct OPL3VoiceAllocator {
    enum Kind: Equatable {
        case twoOperator
        case fourOperator
        case rhythm(OPL3RhythmKind)
    }

    struct Slot: Equatable, Hashable {
        var chip: Int
        var channel: Int  // physical channel 0...17
    }

    enum Outcome: Equatable {
        case fresh
        case retrigger
        case stolen
        case degradedToTwoOperator
        case pairPartnerReleased
    }

    struct Allocation: Equatable {
        var slot: Slot
        var partner: Slot?
        var outcome: Outcome
        var evicted: [Slot]
    }

    private enum Phase: Equatable {
        case sounding
        case releasing
    }

    private struct VoiceState {
        var midiChannel: UInt8
        var key: UInt8
        var kind: Kind
        var phase: Phase
        var releaseFinished: Bool
        var order: UInt64
        var releaseOrder: UInt64
        var levelHint: Double
        var partner: Slot?
    }

    private(set) var chipCount: Int
    let rhythmReserved: Bool
    private var chips: [[VoiceState?]]
    private var rhythmVoices: [OPL3RhythmKind: VoiceState]
    private var counter: UInt64 = 0
    private var lastChipByChannel: [UInt8: Int] = [:]

    static let fourOperatorPairs: [(Int, Int)] = [
        (0, 3), (1, 4), (2, 5), (9, 12), (10, 13), (11, 14),
    ]

    init(chipCount: Int, rhythmReserved: Bool = false) {
        self.chipCount = min(6, max(1, chipCount))
        self.rhythmReserved = rhythmReserved
        self.chips = Array(
            repeating: [VoiceState?](repeating: nil, count: 18), count: min(6, max(1, chipCount)))
        self.rhythmVoices = [:]
    }

    var melodicSlotCount: Int {
        chipCount * 18 - (rhythmReserved ? 3 : 0)
    }

    /// Physical rhythm channel for a kind on chip 0 (BD 6, SD/HH 7, TOM/TOP 8).
    static func rhythmPhysicalChannel(_ kind: OPL3RhythmKind) -> Int {
        switch kind {
        case .bassDrum: return 6
        case .snare, .hiHat: return 7
        case .tomTom, .cymbal: return 8
        }
    }

    private func isReserved(_ chip: Int, _ channel: Int) -> Bool {
        rhythmReserved && chip == 0 && (6...8).contains(channel)
    }

    private func chipOrder(affinityFor channel: UInt8) -> [Int] {
        var order = Array(0..<chipCount)
        if let preferred = lastChipByChannel[channel], order.contains(preferred) {
            order.removeAll { $0 == preferred }
            order.insert(preferred, at: 0)
        }
        return order
    }

    private mutating func stamp() -> UInt64 {
        counter &+= 1
        return counter
    }

    // MARK: - noteOn

    mutating func noteOn(channel: UInt8, key: UInt8, kind: Kind) -> Allocation? {
        if case .rhythm(let rhythmKind) = kind, rhythmReserved {
            return noteOnRhythm(channel: channel, key: key, kind: rhythmKind)
        }
        let effectiveKind: Kind = kind
        switch effectiveKind {
        case .fourOperator:
            return noteOnFourOperator(channel: channel, key: key)
        case .twoOperator, .rhythm:
            return noteOnTwoOperator(channel: channel, key: key, kind: effectiveKind)
        }
    }

    private mutating func noteOnRhythm(
        channel: UInt8, key: UInt8, kind: OPL3RhythmKind
    ) -> Allocation {
        let slot = Slot(chip: 0, channel: Self.rhythmPhysicalChannel(kind))
        if var state = rhythmVoices[kind], state.midiChannel == channel, state.key == key,
            state.phase == .sounding
        {
            state.order = stamp()
            rhythmVoices[kind] = state
            lastChipByChannel[channel] = 0
            return Allocation(slot: slot, partner: nil, outcome: .retrigger, evicted: [])
        }
        var evicted: [Slot] = []
        var outcome: Outcome = .fresh
        if let existing = rhythmVoices[kind] {
            evicted = [slot]
            outcome = existing.phase == .sounding ? .stolen : .fresh
            if existing.phase == .releasing { outcome = .fresh }
        }
        rhythmVoices[kind] = VoiceState(
            midiChannel: channel, key: key, kind: .rhythm(kind), phase: .sounding,
            releaseFinished: false, order: stamp(), releaseOrder: 0, levelHint: 1,
            partner: nil)
        lastChipByChannel[channel] = 0
        return Allocation(slot: slot, partner: nil, outcome: outcome, evicted: evicted)
    }

    private mutating func noteOnTwoOperator(
        channel: UInt8, key: UInt8, kind: Kind
    ) -> Allocation? {
        // 1. Same channel+key sounding (any slot, incl. 4-op master).
        for chip in chipOrder(affinityFor: channel) {
            for ch in 0..<18 where !isReserved(chip, ch) {
                guard var state = chips[chip][ch],
                    state.midiChannel == channel, state.key == key, state.phase == .sounding
                else { continue }
                if state.partner == nil || ch == state.partner?.channel ?? -1 {
                    // retrigger master/single slots only (not the partner half)
                }
                if state.partner != nil, let p = state.partner, p.channel == ch {
                    // found the master (partner pointer is stored both ways;
                    // the master is the lower channel of the pair)
                    let isMaster = Self.fourOperatorPairs.contains { $0.0 == ch }
                    if !isMaster { continue }
                }
                state.order = stamp()
                chips[chip][ch] = state
                lastChipByChannel[channel] = chip
                return Allocation(
                    slot: Slot(chip: chip, channel: ch), partner: state.partner,
                    outcome: .retrigger, evicted: [])
            }
        }
        guard let pick = pickSingleSlot(channel: channel, allowPairHalves: false) else {
            return nil
        }
        return occupySingle(pick, channel: channel, key: key, kind: kind)
    }

    private mutating func noteOnFourOperator(channel: UInt8, key: UInt8) -> Allocation? {
        // Retrigger of a sounding 4-op master with same channel+key.
        for chip in chipOrder(affinityFor: channel) {
            for pair in Self.fourOperatorPairs {
                guard let master = chips[chip][pair.0],
                    master.midiChannel == channel, master.key == key,
                    master.phase == .sounding, master.partner != nil
                else { continue }
                let retriggerOrder = stamp()
                chips[chip][pair.0]?.order = retriggerOrder
                lastChipByChannel[channel] = chip
                return Allocation(
                    slot: Slot(chip: chip, channel: pair.0),
                    partner: Slot(chip: chip, channel: pair.1),
                    outcome: .retrigger, evicted: [])
            }
        }
        // Free / reusable / releasing pairs in chip-affinity order.
        for chip in chipOrder(affinityFor: channel) {
            for pair in Self.fourOperatorPairs {
                let a = chips[chip][pair.0]
                let b = chips[chip][pair.1]
                let aFree = a == nil
                let bFree = b == nil
                let aReusable = a?.releaseFinished == true
                let bReusable = b?.releaseFinished == true
                let aReleasing = a?.phase == .releasing && a?.releaseFinished == false
                let bReleasing = b?.phase == .releasing && b?.releaseFinished == false
                if (aFree || aReusable || aReleasing == true)
                    && (bFree || bReusable || bReleasing == true)
                {
                    var evicted: [Slot] = []
                    if a != nil { evicted.append(Slot(chip: chip, channel: pair.0)) }
                    if b != nil { evicted.append(Slot(chip: chip, channel: pair.1)) }
                    let outcome: Outcome =
                        evicted.count == 1
                        ? .pairPartnerReleased
                        : (evicted.isEmpty ? .fresh : .stolen)
                    return occupyPair(
                        chip: chip, pair: pair, channel: channel, key: key,
                        outcome: outcome, evicted: evicted)
                }
            }
        }
        // Degrade: serve as 2-op, allowing a pair half (occupySingle evicts
        // the picked slot and its partner).
        guard let pick = pickSingleSlot(channel: channel, allowPairHalves: true) else {
            return nil
        }
        var result = occupySingle(pick, channel: channel, key: key, kind: .twoOperator)
        result.outcome = .degradedToTwoOperator
        return result
    }

    private struct Pick {
        var chip: Int
        var channel: Int
    }

    /// Category order: free → releasing (oldest) → reusable → quietest → oldest.
    /// (Release-before-reusable mirrors the spec §3 order verbatim.)
    private func pickSingleSlot(channel: UInt8, allowPairHalves: Bool) -> Pick? {
        let order = chipOrder(affinityFor: channel)
        func usable(_ chip: Int, _ ch: Int) -> Bool {
            if isReserved(chip, ch) { return false }
            if !allowPairHalves, let state = chips[chip][ch], state.partner != nil {
                return false
            }
            return true
        }
        // Free.
        for chip in order {
            for ch in 0..<18 where usable(chip, ch) && chips[chip][ch] == nil {
                return Pick(chip: chip, channel: ch)
            }
        }
        // Releasing, oldest first.
        var releasing: [(order: UInt64, pick: Pick)] = []
        for chip in order {
            for ch in 0..<18 where usable(chip, ch) {
                if let s = chips[chip][ch], s.phase == .releasing, !s.releaseFinished {
                    releasing.append((s.releaseOrder, Pick(chip: chip, channel: ch)))
                }
            }
        }
        if let first = releasing.min(by: { $0.order < $1.order }) { return first.pick }
        // Reusable (release finished).
        for chip in order {
            for ch in 0..<18 where usable(chip, ch) {
                if let s = chips[chip][ch], s.releaseFinished {
                    return Pick(chip: chip, channel: ch)
                }
            }
        }
        // Quietest sounding, then oldest sounding.
        var sounding: [(level: Double, order: UInt64, pick: Pick)] = []
        for chip in order {
            for ch in 0..<18 where usable(chip, ch) {
                if let s = chips[chip][ch], s.phase == .sounding {
                    sounding.append((s.levelHint, s.order, Pick(chip: chip, channel: ch)))
                }
            }
        }
        if let quietest = sounding.min(by: { ($0.level, $0.order) < ($1.level, $1.order) }) {
            return quietest.pick
        }
        return nil
    }

    private mutating func occupySingle(
        _ pick: Pick, channel: UInt8, key: UInt8, kind: Kind
    ) -> Allocation {
        var evicted: [Slot] = []
        var outcome: Outcome = .fresh
        if let existing = chips[pick.chip][pick.channel] {
            evicted = [Slot(chip: pick.chip, channel: pick.channel)]
            outcome = existing.phase == .sounding ? .stolen : .fresh
            if let partner = existing.partner {
                chips[partner.chip][partner.channel] = nil
                evicted.append(partner)
            }
        }
        chips[pick.chip][pick.channel] = VoiceState(
            midiChannel: channel, key: key, kind: kind, phase: .sounding,
            releaseFinished: false, order: stamp(), releaseOrder: 0, levelHint: 1,
            partner: nil)
        lastChipByChannel[channel] = pick.chip
        return Allocation(
            slot: Slot(chip: pick.chip, channel: pick.channel), partner: nil,
            outcome: outcome, evicted: evicted)
    }

    private mutating func occupyPair(
        chip: Int, pair: (Int, Int), channel: UInt8, key: UInt8,
        outcome: Outcome, evicted: [Slot]
    ) -> Allocation {
        let master = Slot(chip: chip, channel: pair.0)
        let partner = Slot(chip: chip, channel: pair.1)
        let order = stamp()
        chips[chip][pair.0] = VoiceState(
            midiChannel: channel, key: key, kind: .fourOperator, phase: .sounding,
            releaseFinished: false, order: order, releaseOrder: 0, levelHint: 1,
            partner: partner)
        chips[chip][pair.1] = VoiceState(
            midiChannel: channel, key: key, kind: .fourOperator, phase: .sounding,
            releaseFinished: false, order: order, releaseOrder: 0, levelHint: 1,
            partner: master)
        lastChipByChannel[channel] = chip
        return Allocation(slot: master, partner: partner, outcome: outcome, evicted: evicted)
    }

    // MARK: - noteOff / lifecycle

    mutating func noteOff(channel: UInt8, key: UInt8) -> [Slot] {
        var freed: [Slot] = []
        // Rhythm voices first (dedicated slots keyed by kind).
        for (kind, var state) in rhythmVoices where state.midiChannel == channel && state.key == key
        {
            if state.phase == .sounding {
                state.phase = .releasing
                state.releaseOrder = stamp()
                rhythmVoices[kind] = state
                freed.append(Slot(chip: 0, channel: Self.rhythmPhysicalChannel(kind)))
            }
        }
        for chip in 0..<chipCount {
            for ch in 0..<18 {
                guard var state = chips[chip][ch], state.midiChannel == channel,
                    state.key == key, state.phase == .sounding
                else { continue }
                state.phase = .releasing
                state.releaseOrder = stamp()
                chips[chip][ch] = state
                freed.append(Slot(chip: chip, channel: ch))
                if let partner = state.partner,
                    var partnerState = chips[partner.chip][partner.channel],
                    partnerState.phase == .sounding
                {
                    partnerState.phase = .releasing
                    partnerState.releaseOrder = stamp()
                    chips[partner.chip][partner.channel] = partnerState
                    freed.append(partner)
                }
            }
        }
        return freed
    }

    mutating func allNotesOff(channel: UInt8?) -> [Slot] {
        var freed: [Slot] = []
        for (kind, var state) in rhythmVoices {
            if channel == nil || state.midiChannel == channel {
                if state.phase == .sounding {
                    state.phase = .releasing
                    state.releaseOrder = stamp()
                    rhythmVoices[kind] = state
                    freed.append(Slot(chip: 0, channel: Self.rhythmPhysicalChannel(kind)))
                }
            }
        }
        for chip in 0..<chipCount {
            for ch in 0..<18 {
                guard var state = chips[chip][ch], state.phase == .sounding else { continue }
                if let channel, state.midiChannel != channel { continue }
                state.phase = .releasing
                state.releaseOrder = stamp()
                chips[chip][ch] = state
                freed.append(Slot(chip: chip, channel: ch))
            }
        }
        return freed
    }

    mutating func allSoundOff() {
        for chip in 0..<chipCount {
            for ch in 0..<18 { chips[chip][ch] = nil }
        }
        rhythmVoices.removeAll()
        lastChipByChannel.removeAll()
    }

    /// Driver reports the envelope reached silence; the slot becomes reusable.
    mutating func markReleaseFinished(slot: Slot) {
        if slot.chip == 0, rhythmReserved || true {
            for (kind, var state) in rhythmVoices
            where Self.rhythmPhysicalChannel(kind) == slot.channel {
                state.releaseFinished = true
                rhythmVoices[kind] = state
            }
        }
        guard chips.indices.contains(slot.chip), (0..<18).contains(slot.channel) else { return }
        chips[slot.chip][slot.channel]?.releaseFinished = true
    }

    mutating func setLevelHint(slot: Slot, _ level: Double) {
        guard chips.indices.contains(slot.chip), (0..<18).contains(slot.channel) else { return }
        chips[slot.chip][slot.channel]?.levelHint = level
    }

    func isOccupied(_ slot: Slot) -> Bool {
        guard chips.indices.contains(slot.chip), (0..<18).contains(slot.channel) else {
            return false
        }
        return chips[slot.chip][slot.channel] != nil
    }

    /// Grow with free chips, shrink by dropping chips (caller must
    /// allSoundOff first if the dropped chips still sound — documented
    /// contract, mirroring setNumChips in existing backends).
    mutating func setChipCount(_ n: Int) {
        let clamped = min(6, max(1, n))
        if clamped < chipCount {
            chips.removeSubrange(clamped..<chipCount)
        } else if clamped > chipCount {
            for _ in chipCount..<clamped {
                chips.append([VoiceState?](repeating: nil, count: 18))
            }
        }
        chipCount = clamped
    }
}
