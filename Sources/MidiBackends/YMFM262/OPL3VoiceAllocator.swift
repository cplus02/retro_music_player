// SPDX-License-Identifier: GPL-3.0-or-later
// Pure voice-allocation state machine for the YMF262 driver.
// No chip calls, no diagnostics: allocation results tell the driver
// which physical slots to program, which evicted slots to
// key off first, and whether a 4-operator request degraded.

struct OPL3VoiceAllocator {
    enum Kind: Equatable {
        case twoOperator
        // Pair allocation (slot + partner). The driver also uses
        // this occupancy for pseudo-4op voices, sounded as two
        // independent 2-op voices instead of a true 4-op pair.
        case fourOperator
        case rhythm(OPL3RhythmKind)
    }

    struct Slot: Equatable, Hashable {
        var chip: Int
        var channel: Int  // physical channel 0...17
    }

    /// Allocation outcome flags (combinable): an empty set is a fresh
    /// allocation into a free slot. `.stolen` is set only when an evicted
    /// slot was sounding; `.pairPartnerReleased` only when a single voice
    /// occupying one half of the chosen pair was released for it.
    struct Outcome: OptionSet, Equatable {
        let rawValue: Int
        static let retrigger = Outcome(rawValue: 1 << 0)
        static let stolen = Outcome(rawValue: 1 << 1)
        static let pairPartnerReleased = Outcome(rawValue: 1 << 2)
        static let degradedToTwoOperator = Outcome(rawValue: 1 << 3)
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
        /// Chip samples until this released voice may be reused
        /// (upstream koff_time_until_neglible_us, from the patch's
        /// delayOffMs). 0 = reusable now.
        var koffRemaining: Int = 0
        /// Patch identity for same-instrument reuse preference (-1 = unset).
        var instrumentKey: Int = -1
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

    mutating func noteOn(
        channel: UInt8, key: UInt8, kind: Kind, instrumentKey: Int = -1
    ) -> Allocation? {
        if case .rhythm(let rhythmKind) = kind, rhythmReserved {
            return noteOnRhythm(channel: channel, key: key, kind: rhythmKind)
        }
        let effectiveKind: Kind = kind
        switch effectiveKind {
        case .fourOperator:
            return noteOnFourOperator(
                channel: channel, key: key, instrumentKey: instrumentKey)
        case .twoOperator, .rhythm:
            return noteOnTwoOperator(
                channel: channel, key: key, kind: effectiveKind,
                instrumentKey: instrumentKey)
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
            return Allocation(slot: slot, partner: nil, outcome: [.retrigger], evicted: [])
        }
        var evicted: [Slot] = []
        var outcome: Outcome = []
        if let existing = rhythmVoices[kind] {
            evicted = [slot]
            if existing.phase == .sounding { outcome.insert(.stolen) }
        }
        rhythmVoices[kind] = VoiceState(
            midiChannel: channel, key: key, kind: .rhythm(kind), phase: .sounding,
            releaseFinished: false, order: stamp(), releaseOrder: 0, levelHint: 1,
            partner: nil)
        lastChipByChannel[channel] = 0
        return Allocation(slot: slot, partner: nil, outcome: outcome, evicted: evicted)
    }
    private mutating func noteOnTwoOperator(
        channel: UInt8, key: UInt8, kind: Kind, instrumentKey: Int = -1
    ) -> Allocation? {
        // 1. Same channel+key sounding (any slot, incl. 4-op master).
        for chip in chipOrder(affinityFor: channel) {
            for ch in 0..<18 where !isReserved(chip, ch) {
                guard var state = chips[chip][ch],
                    state.midiChannel == channel, state.key == key, state.phase == .sounding
                else { continue }
                if let partner = state.partner {
                    // 4-op pair: only the master half may retrigger, and it
                    // converts the pair to a single 2-op voice (partner
                    // released). The partner half alone cannot retrigger.
                    guard Self.fourOperatorPairs.contains(where: { $0.0 == ch }) else {
                        continue
                    }
                    chips[partner.chip][partner.channel] = nil
                    state.partner = nil
                    state.kind = .twoOperator
                    state.order = stamp()
                    chips[chip][ch] = state
                    lastChipByChannel[channel] = chip
                    return Allocation(
                        slot: Slot(chip: chip, channel: ch), partner: nil,
                        outcome: [.retrigger], evicted: [partner])
                }
                state.order = stamp()
                chips[chip][ch] = state
                lastChipByChannel[channel] = chip
                return Allocation(
                    slot: Slot(chip: chip, channel: ch), partner: nil,
                    outcome: [.retrigger], evicted: [])
            }
        }
        guard
            let pick = pickSingleSlot(
                channel: channel, allowPairHalves: false, instrumentKey: instrumentKey)
        else {
            return nil
        }
        return occupySingle(pick, channel: channel, key: key, kind: kind)
    }

    private mutating func noteOnFourOperator(
        channel: UInt8, key: UInt8, instrumentKey: Int = -1
    ) -> Allocation? {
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
                    outcome: [.retrigger], evicted: [])
            }
        }
        // Same channel+key sounding single (2-op) prior: this noteOn
        // replaces it, so it must be recycled (reported in `evicted`
        // for a backend key-off) — never left sounding alongside the
        // new voice, and never counted as a steal. If the prior sits
        // on a pair master whose partner half is eligible, the pair
        // is formed in place; otherwise the prior is carried into
        // the pair search below (or degraded in place if no pair is
        // available) rather than stealing an unrelated voice.
        var priorSlot: Slot?
        priorSearch: for chip in chipOrder(affinityFor: channel) {
            for ch in 0..<18 where !isReserved(chip, ch) {
                guard let state = chips[chip][ch],
                    state.midiChannel == channel, state.key == key,
                    state.phase == .sounding, state.partner == nil
                else { continue }
                priorSlot = Slot(chip: chip, channel: ch)
                break priorSearch
            }
        }
        if let priorSlot,
            let pair = Self.fourOperatorPairs.first(where: { $0.0 == priorSlot.channel }),
            let partnerState = chips[priorSlot.chip][pair.1],
            partnerState.phase != .sounding, partnerState.koffRemaining == 0
        {
            var outcome: Outcome = [.retrigger]
            if partnerState.partner == nil { outcome.insert(.pairPartnerReleased) }
            return occupyPair(
                chip: priorSlot.chip, pair: pair, channel: channel, key: key,
                outcome: outcome,
                evicted: [priorSlot, Slot(chip: priorSlot.chip, channel: pair.1)])
        }
        if let priorSlot,
            let pair = Self.fourOperatorPairs.first(where: { $0.0 == priorSlot.channel }),
            chips[priorSlot.chip][pair.1] == nil
        {
            return occupyPair(
                chip: priorSlot.chip, pair: pair, channel: channel, key: key,
                outcome: [.retrigger], evicted: [priorSlot])
        }
        // Pair search by category: both free → releasing with koff
        // elapsed (oldest first) → finished halves → still-protected
        // tails (smallest remaining koff). A sounding half stays
        // ineligible (degrade / steal path below). koff is a preference,
        // not a hard lock: cutting a release tail keeps a pseudo-4op
        // note on two voices. Degrading to one voice drops that note
        // about 10 dB, which is the worse artifact. Mixed states (one
        // half finished, one still releasing) count as releasing.
        // Allocation-free classification: scalar rank/key only. The
        // evicted slot list is built once, for the winning pair, after
        // the search (this runs per candidate on the RT path).
        func pairClass(_ chip: Int, _ pair: (Int, Int)) -> (
            rank: Int, key: UInt64, occupiedCount: Int, solePartnerReleased: Bool
        )? {
            let a = chips[chip][pair.0]
            let b = chips[chip][pair.1]
            if a?.phase == .sounding || b?.phase == .sounding { return nil }
            var occupiedCount = 0
            var soleHasPartner = false
            var oldestRelease: UInt64?
            var koff = 0
            func consider(_ state: VoiceState?) {
                guard let state else { return }
                occupiedCount += 1
                soleHasPartner = state.partner != nil
                koff = max(koff, state.koffRemaining)
                if !state.releaseFinished {
                    oldestRelease = min(oldestRelease ?? state.releaseOrder, state.releaseOrder)
                }
            }
            consider(a)
            consider(b)
            if occupiedCount == 0 { return (0, 0, 0, false) }
            // Exactly one occupied half whose own partner is nil: the
            // pair is served by releasing that half alone.
            let solePartnerReleased = occupiedCount == 1 && !soleHasPartner
            if koff > 0 {
                return (3, UInt64(koff), occupiedCount, solePartnerReleased)
            }
            if let oldestRelease {
                return (1, oldestRelease, occupiedCount, solePartnerReleased)
            }
            return (2, 0, occupiedCount, solePartnerReleased)
        }
        var best:
            (
                rank: Int, key: UInt64, chip: Int, pair: (Int, Int),
                occupiedCount: Int, solePartnerReleased: Bool
            )?
        for chip in chipOrder(affinityFor: channel) {
            for pair in Self.fourOperatorPairs {
                guard let cls = pairClass(chip, pair) else { continue }
                if let current = best {
                    let better =
                        cls.rank < current.rank
                        || (cls.rank == current.rank && cls.key < current.key)
                    if !better { continue }
                }
                best = (
                    rank: cls.rank, key: cls.key, chip: chip, pair: pair,
                    occupiedCount: cls.occupiedCount,
                    solePartnerReleased: cls.solePartnerReleased
                )
            }
        }
        if let best {
            // Only now, for the selected pair, materialize evicted slots
            // (occupied halves in pair order).
            var evicted: [Slot] = []
            if chips[best.chip][best.pair.0] != nil {
                evicted.append(Slot(chip: best.chip, channel: best.pair.0))
            }
            if chips[best.chip][best.pair.1] != nil {
                evicted.append(Slot(chip: best.chip, channel: best.pair.1))
            }
            var outcome: Outcome = []
            if best.occupiedCount == 1 && best.solePartnerReleased {
                outcome.insert(.pairPartnerReleased)
            }
            if let priorSlot {
                // Recycle the replaced same-key voice (not a steal);
                // its pair cannot be `best` (a sounding half makes a
                // pair ineligible above), so no duplicate eviction.
                // The prior is not repurposed by `best`, so it must
                // leave `.sounding` here: move it to `.releasing`
                // exactly as `noteOff` would. That stops a later
                // `noteOff` for this key freeing it a second time,
                // and lets the driver's key-off arm its koff
                // countdown (`setKoff` only accepts releasing
                // slots), after which it becomes reusable through
                // the normal finished-release paths.
                if var priorState = chips[priorSlot.chip][priorSlot.channel],
                    priorState.phase == .sounding
                {
                    priorState.phase = .releasing
                    priorState.releaseOrder = stamp()
                    priorState.releaseFinished = false
                    priorState.koffRemaining = 0
                    chips[priorSlot.chip][priorSlot.channel] = priorState
                }
                evicted.insert(priorSlot, at: 0)
                outcome.insert(.retrigger)
            }
            return occupyPair(
                chip: best.chip, pair: best.pair, channel: channel, key: key,
                outcome: outcome, evicted: evicted)
        }
        // Degrade: serve as 2-op, allowing a pair half (occupySingle evicts
        // the picked slot and its partner). With a same-key prior, degrade
        // in place on its own slot instead of stealing an unrelated voice.
        if let priorSlot, var state = chips[priorSlot.chip][priorSlot.channel] {
            state.kind = .twoOperator
            state.partner = nil
            state.order = stamp()
            chips[priorSlot.chip][priorSlot.channel] = state
            lastChipByChannel[channel] = priorSlot.chip
            return Allocation(
                slot: priorSlot, partner: nil,
                outcome: [.retrigger, .degradedToTwoOperator], evicted: [priorSlot])
        }
        guard
            let pick = pickSingleSlot(
                channel: channel, allowPairHalves: true, instrumentKey: instrumentKey)
        else {
            return nil
        }
        var result = occupySingle(pick, channel: channel, key: key, kind: .twoOperator)
        result.outcome.insert(.degradedToTwoOperator)
        return result
    }

    private struct Pick {
        var chip: Int
        var channel: Int
    }

    /// Category order: free → releasing (oldest) → reusable → quietest → oldest.
    /// (Release-before-reusable mirrors the spec §3 order verbatim.)
    private func pickSingleSlot(
        channel: UInt8, allowPairHalves: Bool, instrumentKey: Int = -1
    ) -> Pick? {
        let order = chipOrder(affinityFor: channel)
        func usable(_ chip: Int, _ ch: Int) -> Bool {
            if isReserved(chip, ch) { return false }
            guard !allowPairHalves, let state = chips[chip][ch],
                let partner = state.partner
            else { return true }
            // A single may reuse one half of a 4-op pair only once the
            // whole pair is finished releasing (both halves released
            // with koff elapsed); a mixed pair stays reserved for pair
            // reallocation so pair recycling is not broken.
            guard state.phase == .releasing, state.releaseFinished,
                state.koffRemaining == 0,
                let partnerState = chips[partner.chip][partner.channel],
                partnerState.phase == .releasing, partnerState.releaseFinished,
                partnerState.koffRemaining == 0
            else { return false }
            return true
        }
        // Upstream OffDelay scoring order (calculateChipChannelGoodness):
        // free, finished (same instrument first), still-releasing
        // (same instrument by remaining koff, then any oldest), steal.
        // Free.
        for chip in order {
            for ch in 0..<18 where usable(chip, ch) && chips[chip][ch] == nil {
                return Pick(chip: chip, channel: ch)
            }
        }
        // Finished releases (koff elapsed): same instrument first.
        if instrumentKey >= 0 {
            for chip in order {
                for ch in 0..<18 where usable(chip, ch) {
                    if let s = chips[chip][ch], s.phase == .releasing,
                        s.releaseFinished, s.instrumentKey == instrumentKey
                    {
                        return Pick(chip: chip, channel: ch)
                    }
                }
            }
        }
        for chip in order {
            for ch in 0..<18 where usable(chip, ch) {
                if let s = chips[chip][ch], s.phase == .releasing, s.releaseFinished {
                    return Pick(chip: chip, channel: ch)
                }
            }
        }
        // Still releasing, same instrument first (smallest remaining koff).
        if instrumentKey >= 0 {
            var best: (koff: Int, order: UInt64, pick: Pick)?
            for chip in order {
                for ch in 0..<18 where usable(chip, ch) {
                    if let s = chips[chip][ch], s.phase == .releasing,
                        !s.releaseFinished, s.instrumentKey == instrumentKey
                    {
                        let cand: (koff: Int, order: UInt64, pick: Pick) =
                            (s.koffRemaining, s.releaseOrder, Pick(chip: chip, channel: ch))
                        if best == nil
                            || (cand.koff, cand.order) < (best!.koff, best!.order)
                        {
                            best = cand
                        }
                    }
                }
            }
            if let best { return best.pick }
        }
        // Still releasing, any instrument, oldest first.
        var releasing: [(order: UInt64, pick: Pick)] = []
        for chip in order {
            for ch in 0..<18 where usable(chip, ch) {
                if let s = chips[chip][ch], s.phase == .releasing, !s.releaseFinished {
                    releasing.append((s.releaseOrder, Pick(chip: chip, channel: ch)))
                }
            }
        }
        if let first = releasing.min(by: { $0.order < $1.order }) { return first.pick }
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
        var outcome: Outcome = []
        if let existing = chips[pick.chip][pick.channel] {
            evicted = [Slot(chip: pick.chip, channel: pick.channel)]
            var stolen = existing.phase == .sounding
            if let partner = existing.partner {
                if chips[partner.chip][partner.channel]?.phase == .sounding { stolen = true }
                chips[partner.chip][partner.channel] = nil
                evicted.append(partner)
            }
            if stolen { outcome.insert(.stolen) }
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
    /// Only a releasing voice can finish — a sounding voice (e.g. one that
    /// just reused a stolen slot) must never be marked finished.
    mutating func markReleaseFinished(slot: Slot) {
        if slot.chip == 0 {
            for (kind, var state) in rhythmVoices
            where Self.rhythmPhysicalChannel(kind) == slot.channel {
                guard state.phase == .releasing else { continue }
                state.releaseFinished = true
                rhythmVoices[kind] = state
            }
        }
        guard chips.indices.contains(slot.chip), (0..<18).contains(slot.channel),
            chips[slot.chip][slot.channel]?.phase == .releasing
        else { return }
        chips[slot.chip][slot.channel]?.releaseFinished = true
    }

    /// Arm the release-protection countdown for a just-released slot
    /// (upstream koff_time_until_negligible_us). Only releasing slots
    /// accept a countdown: after a steal-reuse the slot already holds
    /// the new sounding voice, and arming the evicted voice's countdown
    /// on it would later mark that sounding voice release-finished.
    mutating func setKoff(slot: Slot, samples: Int) {
        guard chips.indices.contains(slot.chip), (0..<18).contains(slot.channel),
            chips[slot.chip][slot.channel]?.phase == .releasing
        else { return }
        chips[slot.chip][slot.channel]?.koffRemaining = max(0, samples)
        if samples <= 0 {
            chips[slot.chip][slot.channel]?.releaseFinished = true
        }
    }

    /// Record which patch a slot is sounding (same-instrument reuse).
    mutating func setInstrumentKey(slot: Slot, _ key: Int) {
        guard chips.indices.contains(slot.chip), (0..<18).contains(slot.channel)
        else { return }
        chips[slot.chip][slot.channel]?.instrumentKey = key
    }

    /// Advance release-protection countdowns by chip samples; slots
    /// reaching zero become reusable (releaseFinished).
    mutating func advance(byNativeSamples samples: Int) {
        guard samples > 0 else { return }
        for chip in chips.indices {
            for ch in 0..<18 {
                guard var state = chips[chip][ch], state.phase == .releasing,
                    state.koffRemaining > 0
                else { continue }
                state.koffRemaining = max(0, state.koffRemaining - samples)
                if state.koffRemaining == 0 { state.releaseFinished = true }
                chips[chip][ch] = state
            }
        }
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
