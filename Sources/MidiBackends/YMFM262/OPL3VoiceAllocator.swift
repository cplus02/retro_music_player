// SPDX-License-Identifier: GPL-3.0-or-later
// Pure voice-allocation state machine for the YMF262 driver.
// No chip calls, no diagnostics: allocation results tell the driver
// which physical slots to program, which evicted slots to
// key off first, and whether a 4-operator request degraded.

struct OPL3VoiceAllocator {
    enum Kind: Equatable {
        case twoOperator
        // Pair allocation (slot + partner) on one chip's hardware
        // 4-operator pair.
        case fourOperator
        // Pseudo-4op sounded as two independent 2-op voices on two
        // arbitrary slots (any chip combination), partner-linked
        // only for lifecycle (note-off / retrigger).
        case pseudoFourOperator
        case rhythm(OPL3RhythmKind)
    }

    struct Slot: Equatable, Hashable {
        var chip: Int
        var channel: Int  // physical channel 0...17
    }

    /// Fixed-capacity slot list with inline storage: no heap
    /// allocation on any event path. Capacity 16 covers every
    /// reachable per-allocation evicted / noteOff list (whole
    /// groups under the allocator invariant: at most ~8 slots);
    /// larger lists use `LargeSlotList`. Capacity is an invariant:
    /// appending past it traps (precondition), never drops.
    struct SlotList: RandomAccessCollection, ExpressibleByArrayLiteral, Equatable {
        private static let capacity = 16
        private var storage: InlineArray<16, UInt16> = InlineArray(repeating: 0)
        private(set) var count: Int = 0

        init() {}

        init(arrayLiteral elements: Slot...) {
            for element in elements { append(element) }
        }

        init(_ a: Slot) {
            append(a)
        }

        init(_ a: Slot, _ b: Slot) {
            append(a)
            append(b)
        }

        private func encode(_ slot: Slot) -> UInt16 {
            UInt16(slot.chip * 18 + slot.channel)
        }

        private func decode(_ value: UInt16) -> Slot {
            Slot(chip: Int(value) / 18, channel: Int(value) % 18)
        }

        mutating func append(_ slot: Slot) {
            precondition(count < Self.capacity, "SlotList capacity invariant violated")
            storage[count] = encode(slot)
            count += 1
        }

        mutating func append(contentsOf other: SlotList) {
            for slot in other { append(slot) }
        }

        mutating func insert(_ slot: Slot, at index: Int) {
            precondition(count < Self.capacity, "SlotList capacity invariant violated")
            var i = count
            while i > index {
                storage[i] = storage[i - 1]
                i -= 1
            }
            storage[index] = encode(slot)
            count += 1
        }

        mutating func removeAll(keepingCapacity: Bool = false) {
            count = 0
        }

        var isEmpty: Bool { count == 0 }

        static func == (lhs: SlotList, rhs: SlotList) -> Bool {
            lhs.count == rhs.count && zip(lhs, rhs).allSatisfy { $0 == $1 }
        }

        var startIndex: Int { 0 }
        var endIndex: Int { count }

        subscript(position: Int) -> Slot {
            decode(storage[position])
        }

        func index(after i: Int) -> Int { i + 1 }
        func index(before i: Int) -> Int { i - 1 }
        func index(_ i: Int, offsetBy distance: Int) -> Int { i + distance }
        func index(_ i: Int, offsetBy distance: Int, limitedBy limit: Int) -> Int? {
            let result = i + distance
            if distance >= 0 && result > limit { return nil }
            if distance < 0 && result < limit { return nil }
            return result
        }
        func distance(from start: Int, to end: Int) -> Int { end - start }
    }

    /// Large slot list for `allNotesOff` only: capacity 224 covers
    /// every reachable state (216 melodic slots + 5 rhythm
    /// voices). Kept separate so per-note lists stay small.
    /// Capacity is an invariant: appending past it traps.
    struct LargeSlotList: RandomAccessCollection, ExpressibleByArrayLiteral, Equatable {
        private static let capacity = 224
        private var storage: InlineArray<224, UInt16> = InlineArray(repeating: 0)
        private(set) var count: Int = 0

        init() {}

        init(arrayLiteral elements: Slot...) {
            for element in elements { append(element) }
        }

        init(_ a: Slot) {
            append(a)
        }

        init(_ a: Slot, _ b: Slot) {
            append(a)
            append(b)
        }

        private func encode(_ slot: Slot) -> UInt16 {
            UInt16(slot.chip * 18 + slot.channel)
        }

        private func decode(_ value: UInt16) -> Slot {
            Slot(chip: Int(value) / 18, channel: Int(value) % 18)
        }

        mutating func append(_ slot: Slot) {
            precondition(count < Self.capacity, "LargeSlotList capacity invariant violated")
            storage[count] = encode(slot)
            count += 1
        }

        var isEmpty: Bool { count == 0 }

        static func == (lhs: LargeSlotList, rhs: LargeSlotList) -> Bool {
            lhs.count == rhs.count && zip(lhs, rhs).allSatisfy { $0 == $1 }
        }

        var startIndex: Int { 0 }
        var endIndex: Int { count }

        subscript(position: Int) -> Slot {
            decode(storage[position])
        }

        func index(after i: Int) -> Int { i + 1 }
        func index(before i: Int) -> Int { i - 1 }
        func index(_ i: Int, offsetBy distance: Int) -> Int { i + distance }
        func index(_ i: Int, offsetBy distance: Int, limitedBy limit: Int) -> Int? {
            let result = i + distance
            if distance >= 0 && result > limit { return nil }
            if distance < 0 && result < limit { return nil }
            return result
        }
        func distance(from start: Int, to end: Int) -> Int { end - start }
    }

    /// Chip visit order (affinity chip first, then ascending),
    /// computed from two integers: no array on the event path.
    private struct ChipOrder: RandomAccessCollection {
        var count: Int
        var preferred: Int  // -1 when there is no affinity chip

        var startIndex: Int { 0 }
        var endIndex: Int { count }

        subscript(position: Int) -> Int {
            if preferred < 0 { return position }
            if position == 0 { return preferred }
            let rest = position - 1
            return rest < preferred ? rest : rest + 1
        }

        func index(after i: Int) -> Int { i + 1 }
        func index(before i: Int) -> Int { i - 1 }
        func index(_ i: Int, offsetBy distance: Int) -> Int { i + distance }
        func index(_ i: Int, offsetBy distance: Int, limitedBy limit: Int) -> Int? {
            let result = i + distance
            if distance >= 0 && result > limit { return nil }
            if distance < 0 && result < limit { return nil }
            return result
        }
        func distance(from start: Int, to end: Int) -> Int { end - start }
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
        /// Evicted group was proven silent by the EG mask (entire
        /// hardware group, generated state only).
        static let silentReclaimed = Outcome(rawValue: 1 << 4)
    }

    struct Allocation: Equatable {
        var slot: Slot
        var partner: Slot?
        var outcome: Outcome
        var evicted: SlotList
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
        /// Pseudo primary half (the first slot at allocation);
        /// retrigger returns this half as `slot`.
        var isPseudoPrimary: Bool = false
        /// Chip samples until this released voice may be reused
        /// (upstream koff_time_until_neglible_us, from the patch's
        /// delayOffMs). 0 = reusable now.
        var koffRemaining: Int = 0
        /// Patch identity for same-instrument reuse preference (-1 = unset).
        var instrumentKey: Int = -1
    }

    /// Rhythm voices by kind in a fixed 5-entry buffer (no
    /// dictionary on the event path).
    private struct RhythmVoices {
        var storage: [VoiceState?] = [nil, nil, nil, nil, nil]

        private func index(of kind: OPL3RhythmKind) -> Int {
            switch kind {
            case .bassDrum: return 0
            case .snare: return 1
            case .hiHat: return 2
            case .tomTom: return 3
            case .cymbal: return 4
            }
        }

        subscript(kind: OPL3RhythmKind) -> VoiceState? {
            get { storage[index(of: kind)] }
            set { storage[index(of: kind)] = newValue }
        }

        mutating func removeAll() {
            for i in storage.indices { storage[i] = nil }
        }
    }

    /// Last-chip affinity per MIDI channel in a fixed 256-entry
    /// buffer (-1 = none), replacing a dictionary lookup.
    private struct AffinityMap {
        var storage: [Int] = [Int](repeating: -1, count: 256)

        subscript(channel: UInt8) -> Int {
            get { storage[Int(channel)] }
            set { storage[Int(channel)] = newValue }
        }

        mutating func removeAll() {
            for i in storage.indices { storage[i] = -1 }
        }
    }

    private(set) var chipCount: Int
    let rhythmReserved: Bool
    private var chips: [[VoiceState?]]
    private var rhythmVoices = RhythmVoices()
    private var counter: UInt64 = 0
    private var lastChipByChannel = AffinityMap()
    // Per-noteOn silent-mask cache: preallocated for the chip cap,
    // keyed by a generation counter bumped at each melodic noteOn,
    // so the provider is queried at most once per chip per noteOn
    // and nothing allocates or escapes.
    private var silentMaskValues = [UInt32](repeating: 0, count: 12)
    private var silentMaskGenerations = [UInt32](repeating: 0, count: 12)
    private var silentMaskGeneration: UInt32 = 0

    private mutating func querySilentMask(chip: Int, provider: (Int) -> UInt32) -> UInt32 {
        guard chip >= 0, chip < 12 else { return 0 }
        if silentMaskGenerations[chip] == silentMaskGeneration {
            return silentMaskValues[chip]
        }
        let mask = provider(chip)
        silentMaskValues[chip] = mask
        silentMaskGenerations[chip] = silentMaskGeneration
        return mask
    }

    private mutating func silentBit(
        chip: Int, channel: Int, provider: (Int) -> UInt32
    ) -> Bool {
        querySilentMask(chip: chip, provider: provider) & (UInt32(1) << UInt32(channel)) != 0
    }

    static let fourOperatorPairs: [(Int, Int)] = [
        (0, 3), (1, 4), (2, 5), (9, 12), (10, 13), (11, 14),
    ]

    init(chipCount: Int, rhythmReserved: Bool = false) {
        self.chipCount = min(12, max(1, chipCount))
        self.rhythmReserved = rhythmReserved
        // Each row is its own buffer (standard COW write-through;
        // rows are never shared, so event-path writes do not copy).
        self.chips = (0..<Self.clampedChipCount(chipCount)).map {
            _ in [VoiceState?](repeating: nil, count: 18)
        }
        self.rhythmVoices = RhythmVoices()
    }

    private static func clampedChipCount(_ n: Int) -> Int { min(12, max(1, n)) }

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

    static let rhythmKinds: [OPL3RhythmKind] = [.bassDrum, .snare, .hiHat, .tomTom, .cymbal]

    private func isReserved(_ chip: Int, _ channel: Int) -> Bool {
        rhythmReserved && chip == 0 && (6...8).contains(channel)
    }

    private func chipOrder(affinityFor channel: UInt8) -> ChipOrder {
        let preferred = lastChipByChannel[channel]
        return ChipOrder(
            count: chipCount,
            preferred: (preferred >= 0 && preferred < chipCount) ? preferred : -1)
    }

    private mutating func stamp() -> UInt64 {
        counter &+= 1
        return counter
    }

    // MARK: - noteOn

    mutating func noteOn(
        channel: UInt8, key: UInt8, kind: Kind, instrumentKey: Int = -1,
        incomingLevel: Double = 1, silentMask: (Int) -> UInt32 = { _ in 0 }
    ) -> Allocation? {
        if case .rhythm(let rhythmKind) = kind, rhythmReserved {
            return noteOnRhythm(channel: channel, key: key, kind: rhythmKind)
        }
        silentMaskGeneration &+= 1
        let result: Allocation?
        switch kind {
        case .fourOperator:
            result = noteOnFourOperator(
                channel: channel, key: key, instrumentKey: instrumentKey,
                incomingLevel: incomingLevel, silentMask: silentMask)
        case .pseudoFourOperator:
            result = noteOnPseudo(
                channel: channel, key: key, instrumentKey: instrumentKey,
                incomingLevel: incomingLevel, silentMask: silentMask)
        case .twoOperator, .rhythm:
            result = noteOnTwoOperator(
                channel: channel, key: key, kind: kind,
                instrumentKey: instrumentKey, incomingLevel: incomingLevel,
                silentMask: silentMask)
        }
        if let result {
            // Record the incoming hint on the new/retriggered
            // voice(s); a later setLevelHint still overrides.
            chips[result.slot.chip][result.slot.channel]?.levelHint = incomingLevel
            if let partner = result.partner {
                chips[partner.chip][partner.channel]?.levelHint = incomingLevel
            }
        }
        return result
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
            return Allocation(slot: slot, partner: nil, outcome: .retrigger, evicted: SlotList())
        }
        var evicted = SlotList()
        var outcome = Outcome()
        if let existing = rhythmVoices[kind] {
            evicted = SlotList(slot)
            if existing.phase == .sounding { outcome.insert(.stolen) }
        }
        rhythmVoices[kind] = VoiceState(
            midiChannel: channel, key: key, kind: .rhythm(kind), phase: .sounding,
            releaseFinished: false, order: stamp(), releaseOrder: 0, levelHint: 1,
            partner: nil)
        lastChipByChannel[channel] = 0
        return Allocation(slot: slot, partner: nil, outcome: outcome, evicted: evicted)
    }

    // MARK: - Strategy-C victim scan (whole groups, allocation-free)

    private struct Victim {
        var slot: Slot
        var partner: Slot?
        var isPseudo: Bool
        var level: Double
        var order: UInt64
    }

    /// Quietest replaceable sounding whole voice: a single, or a
    /// consistent pseudo pair (group level = max of halves, group
    /// order = oldest half). Sounding true-4op pairs are never
    /// victims, and an inconsistent half is never split. Scalar
    /// best-only scan: level ascending, then oldest.
    private func bestVictim(
        channel: UInt8, pseudoOnly: Bool, excluding: Slot? = nil
    ) -> Victim? {
        var best: Victim?
        for chip in chipOrder(affinityFor: channel) {
            for ch in 0..<18 where !isReserved(chip, ch) {
                guard let state = chips[chip][ch], state.phase == .sounding else { continue }
                let slot = Slot(chip: chip, channel: ch)
                if slot == excluding { continue }
                guard let partner = state.partner else {
                    if !pseudoOnly {
                        let candidate = Victim(
                            slot: slot, partner: nil, isPseudo: false,
                            level: state.levelHint, order: state.order)
                        if best == nil
                            || (candidate.level, candidate.order) < (best!.level, best!.order)
                        {
                            best = candidate
                        }
                    }
                    continue
                }
                let anchored =
                    slot.chip < partner.chip
                    || (slot.chip == partner.chip && slot.channel < partner.channel)
                guard anchored, state.kind == .pseudoFourOperator,
                    let partnerState = chips[partner.chip][partner.channel],
                    partnerState.partner == slot, partnerState.phase == .sounding,
                    partnerState.kind == .pseudoFourOperator, partner != excluding
                else { continue }
                let candidate = Victim(
                    slot: slot, partner: partner, isPseudo: true,
                    level: max(state.levelHint, partnerState.levelHint),
                    order: min(state.order, partnerState.order))
                if best == nil
                    || (candidate.level, candidate.order) < (best!.level, best!.order)
                {
                    best = candidate
                }
            }
        }
        return best
    }
    private mutating func noteOnTwoOperator(
        channel: UInt8, key: UInt8, kind: Kind, instrumentKey: Int = -1,
        incomingLevel: Double = 1, silentMask: (Int) -> UInt32 = { _ in 0 }
    ) -> Allocation? {
        // 1. Same channel+key sounding (any slot, incl. 4-op master).
        for chip in chipOrder(affinityFor: channel) {
            for ch in 0..<18 where !isReserved(chip, ch) {
                guard var state = chips[chip][ch],
                    state.midiChannel == channel, state.key == key, state.phase == .sounding
                else { continue }
                if let partner = state.partner {
                    if state.kind == .pseudoFourOperator {
                        // Same-key replacement retires the whole old
                        // pseudo voice: the other half is evicted and
                        // cleared, never left sounding beside the new
                        // single (a replacement, not a steal). Keep
                        // the original primary half as the surviving
                        // slot even when the scan hits the secondary
                        // half first.
                        let current = Slot(chip: chip, channel: ch)
                        if !state.isPseudoPrimary,
                            var primaryState = chips[partner.chip][partner.channel],
                            primaryState.kind == .pseudoFourOperator,
                            primaryState.isPseudoPrimary,
                            primaryState.partner == current,
                            primaryState.midiChannel == channel,
                            primaryState.key == key, primaryState.phase == .sounding
                        {
                            chips[chip][ch] = nil
                            primaryState.partner = nil
                            primaryState.kind = .twoOperator
                            primaryState.isPseudoPrimary = false
                            primaryState.order = stamp()
                            chips[partner.chip][partner.channel] = primaryState
                            lastChipByChannel[channel] = partner.chip
                            return Allocation(
                                slot: partner, partner: nil,
                                outcome: .retrigger, evicted: SlotList(current))
                        }
                        chips[partner.chip][partner.channel] = nil
                        state.partner = nil
                        state.kind = .twoOperator
                        state.isPseudoPrimary = false
                        state.order = stamp()
                        chips[chip][ch] = state
                        lastChipByChannel[channel] = chip
                        return Allocation(
                            slot: current, partner: nil,
                            outcome: .retrigger, evicted: SlotList(partner))
                    }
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
                        outcome: .retrigger, evicted: SlotList(partner))
                }
                state.order = stamp()
                chips[chip][ch] = state
                lastChipByChannel[channel] = chip
                return Allocation(
                    slot: Slot(chip: chip, channel: ch), partner: nil,
                    outcome: .retrigger, evicted: SlotList())
            }
        }
        if let pick = pickSingleSlot(
            channel: channel, allowPairHalves: false, instrumentKey: instrumentKey,
            silentMask: silentMask)
        {
            // Strategy C: a sounding single picked only by stealing
            // yields to a quieter (then older) whole pseudo group.
            if kind == .twoOperator, pick.silentSlots == 0,
                let picked = chips[pick.chip][pick.channel],
                picked.phase == .sounding, picked.partner == nil,
                let pseudo = bestVictim(channel: channel, pseudoOnly: true),
                (pseudo.level, pseudo.order) < (picked.levelHint, picked.order)
            {
                return occupySingle(
                    Pick(chip: pseudo.slot.chip, channel: pseudo.slot.channel),
                    channel: channel, key: key, kind: kind)
            }
            return occupySingle(pick, channel: channel, key: key, kind: kind)
        }
        // No slot a single may take: take a whole pseudo group
        // (quietest, then oldest) — never a sounding true pair,
        // never a split half.
        if kind == .twoOperator,
            let victim = bestVictim(channel: channel, pseudoOnly: true)
        {
            return occupySingle(
                Pick(chip: victim.slot.chip, channel: victim.slot.channel),
                channel: channel, key: key, kind: kind)
        }
        return nil
    }

    private mutating func noteOnFourOperator(
        channel: UInt8, key: UInt8, instrumentKey: Int = -1,
        incomingLevel: Double = 1, silentMask: (Int) -> UInt32 = { _ in 0 }
    ) -> Allocation? {
        // Retrigger of a sounding 4-op master with same channel+key.
        for chip in chipOrder(affinityFor: channel) {
            for pair in Self.fourOperatorPairs {
                guard let master = chips[chip][pair.0],
                    master.midiChannel == channel, master.key == key,
                    master.phase == .sounding, master.kind == .fourOperator,
                    master.partner == Slot(chip: chip, channel: pair.1)
                else { continue }
                let retriggerOrder = stamp()
                chips[chip][pair.0]?.order = retriggerOrder
                lastChipByChannel[channel] = chip
                return Allocation(
                    slot: Slot(chip: chip, channel: pair.0),
                    partner: Slot(chip: chip, channel: pair.1),
                    outcome: .retrigger, evicted: SlotList())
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
            var outcome: Outcome = .retrigger
            if partnerState.partner == nil { outcome.insert(.pairPartnerReleased) }
            return occupyPair(
                chip: priorSlot.chip, pair: pair, channel: channel, key: key,
                outcome: outcome,
                evicted: SlotList(priorSlot, Slot(chip: priorSlot.chip, channel: pair.1)))
        }
        if let priorSlot,
            let pair = Self.fourOperatorPairs.first(where: { $0.0 == priorSlot.channel }),
            chips[priorSlot.chip][pair.1] == nil
        {
            return occupyPair(
                chip: priorSlot.chip, pair: pair, channel: channel, key: key,
                outcome: .retrigger, evicted: SlotList(priorSlot))
        }
        // Same channel+key sounding pseudo group: retire the whole
        // group to releasing before the pair search (like a prior
        // single), so the new true voice replaces it — never leaves
        // both sounding, never mistakes arbitrary halves for a pair.
        // Its slots may be repurposed by the search below.
        var pseudoPrior = SlotList()
        pseudoSearch: for chip in chipOrder(affinityFor: channel) {
            for ch in 0..<18 where !isReserved(chip, ch) {
                guard let state = chips[chip][ch],
                    state.kind == .pseudoFourOperator, state.partner != nil,
                    state.midiChannel == channel, state.key == key,
                    state.phase == .sounding
                else { continue }
                let first = Slot(chip: chip, channel: ch)
                if pseudoPrior.contains(first) { continue }
                let groupSecond = state.partner!
                for pass in 0..<2 {
                    let groupSlot = pass == 0 ? first : groupSecond
                    if var groupState = chips[groupSlot.chip][groupSlot.channel],
                        groupState.phase == .sounding
                    {
                        groupState.phase = .releasing
                        groupState.releaseOrder = stamp()
                        groupState.releaseFinished = false
                        groupState.koffRemaining = 0
                        chips[groupSlot.chip][groupSlot.channel] = groupState
                    }
                    if chips[groupSlot.chip][groupSlot.channel] != nil,
                        !pseudoPrior.contains(groupSlot)
                    {
                        pseudoPrior.append(groupSlot)
                    }
                }
                break pseudoSearch
            }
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
        var best:
            (
                rank: Int, key: UInt64, chip: Int, pair: (Int, Int),
                occupiedCount: Int, solePartnerReleased: Bool
            )?
        for chip in chipOrder(affinityFor: channel) {
            for pair in Self.fourOperatorPairs {
                guard let cls = pairClassOf(chip: chip, pair: pair) else { continue }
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
            var evicted = SlotList()
            if chips[best.chip][best.pair.0] != nil {
                evicted.append(Slot(chip: best.chip, channel: best.pair.0))
            }
            if chips[best.chip][best.pair.1] != nil {
                evicted.append(Slot(chip: best.chip, channel: best.pair.1))
            }
            var outcome = Outcome()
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
            if !pseudoPrior.isEmpty {
                for slot in pseudoPrior.reversed() where !evicted.contains(slot) {
                    evicted.insert(slot, at: 0)
                }
                outcome.insert(.retrigger)
            }
            return occupyPair(
                chip: best.chip, pair: best.pair, channel: channel, key: key,
                outcome: outcome, evicted: evicted)
        }
        // Silent-pair reclaim before degrade/steal. Reached only
        // when no legal non-sounding pair exists (best == nil).
        // Entire group must qualify: every occupied half sounding,
        // partner-consistent within the pair, EG bit set. Mixed
        // phase/mask pairs and pairs containing the same-key prior
        // are excluded (the prior degrades in place below).
        var silentFound: (chip: Int, pair: (Int, Int), occA: Bool, occB: Bool)?
        silentLoop: for chip in chipOrder(affinityFor: channel) {
            let mask = querySilentMask(chip: chip, provider: silentMask)
            for pair in Self.fourOperatorPairs {
                let slotA = Slot(chip: chip, channel: pair.0)
                let slotB = Slot(chip: chip, channel: pair.1)
                if let priorSlot, priorSlot == slotA || priorSlot == slotB { continue }
                var occA = false
                var occB = false
                var allSilent = true
                var qualifies = true
                for pass in 0..<2 {
                    let ch = pass == 0 ? pair.0 : pair.1
                    let otherCh = pass == 0 ? pair.1 : pair.0
                    guard let state = chips[chip][ch] else { continue }
                    if pass == 0 { occA = true } else { occB = true }
                    if state.phase != .sounding {
                        qualifies = false
                        break
                    }
                    if let p = state.partner, p != Slot(chip: chip, channel: otherCh) {
                        qualifies = false
                        break
                    }
                    if state.kind == .pseudoFourOperator, state.partner != nil {
                        qualifies = false
                        break
                    }
                    if mask & (UInt32(1) << UInt32(ch)) == 0 { allSilent = false }
                }
                if qualifies && (occA || occB) && allSilent {
                    silentFound = (chip, pair, occA, occB)
                    break silentLoop
                }
            }
        }
        if let found = silentFound {
            var evicted = SlotList()
            if found.occA { evicted.append(Slot(chip: found.chip, channel: found.pair.0)) }
            if found.occB { evicted.append(Slot(chip: found.chip, channel: found.pair.1)) }
            var outcome: Outcome = .silentReclaimed
            if let priorSlot {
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
            if !pseudoPrior.isEmpty {
                for slot in pseudoPrior.reversed() where !evicted.contains(slot) {
                    evicted.insert(slot, at: 0)
                }
                outcome.insert(.retrigger)
            }
            return occupyPair(
                chip: found.chip, pair: found.pair, channel: channel, key: key,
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
            var degradedEvicted = pseudoPrior
            degradedEvicted.append(priorSlot)
            return Allocation(
                slot: priorSlot, partner: nil,
                outcome: .retrigger.union(.degradedToTwoOperator),
                evicted: degradedEvicted)
        }
        // Strategy C: a degraded true-4op still protects sounding
        // true pairs. Non-stealing picks (free/tail/silent) keep the
        // old path; a sounding pick is replaced by the quietest legal
        // whole victim (single/pseudo, level then oldest). No legal
        // victim: drop the note, never a true pair.
        var effectivePick = pickSingleSlot(
            channel: channel, allowPairHalves: true, instrumentKey: instrumentKey,
            silentMask: silentMask)
        if let pickNow = effectivePick, pickNow.silentSlots == 0,
            chips[pickNow.chip][pickNow.channel]?.phase == .sounding
        {
            guard let victim = bestVictim(channel: channel, pseudoOnly: false) else {
                return nil
            }
            effectivePick = Pick(chip: victim.slot.chip, channel: victim.slot.channel)
        }
        guard let pick = effectivePick else { return nil }
        var result = occupySingle(pick, channel: channel, key: key, kind: .twoOperator)
        result.outcome.insert(.degradedToTwoOperator)
        if !pseudoPrior.isEmpty {
            result.outcome.insert(.retrigger)
            for slot in pseudoPrior.reversed() where !result.evicted.contains(slot) {
                result.evicted.insert(slot, at: 0)
            }
        }
        return result
    }

    /// Independent pseudo-4op: two arbitrary available 2-op slots
    /// (any chip combination). Preference: free slots, then tails
    /// (finished first, then smallest remaining koff, then
    /// oldest), same-chip pair before cross-chip at each stage;
    /// then whole EG-silent groups (fewest victims first); then
    /// Strategy C for the last missing slots. All candidate
    /// searches are scalar best-only scans (no candidate arrays).
    private mutating func noteOnPseudo(
        channel: UInt8, key: UInt8, instrumentKey: Int = -1,
        incomingLevel: Double = 1, silentMask: (Int) -> UInt32 = { _ in 0 }
    ) -> Allocation? {
        let order = chipOrder(affinityFor: channel)
        // 1. Consistent pseudo group, same key: retrigger in place,
        // preserving the initial primary/secondary roles.
        for chip in order {
            for ch in 0..<18 where !isReserved(chip, ch) {
                guard let state = chips[chip][ch], state.kind == .pseudoFourOperator,
                    let partner = state.partner,
                    state.midiChannel == channel, state.key == key,
                    state.phase == .sounding,
                    let partnerState = chips[partner.chip][partner.channel],
                    partnerState.kind == .pseudoFourOperator,
                    partnerState.partner == Slot(chip: chip, channel: ch),
                    partnerState.phase == .sounding
                else { continue }
                let found = Slot(chip: chip, channel: ch)
                let primary = state.isPseudoPrimary ? found : partner
                let secondary = primary == found ? partner : found
                let retriggerOrder = stamp()
                chips[chip][ch]?.order = retriggerOrder
                chips[partner.chip][partner.channel]?.order = retriggerOrder
                lastChipByChannel[channel] = primary.chip
                return Allocation(
                    slot: primary, partner: secondary,
                    outcome: .retrigger, evicted: SlotList())
            }
        }
        // 2. Retire any other same-key sounding voice/group whole
        // (single, true pair, or inconsistent pseudo half) so it is
        // replaced, never left sounding alongside the new voice.
        var retired = SlotList()
        for chip in order {
            for ch in 0..<18 where !isReserved(chip, ch) {
                guard let state = chips[chip][ch],
                    state.midiChannel == channel, state.key == key,
                    state.phase == .sounding
                else { continue }
                let slot = Slot(chip: chip, channel: ch)
                if retired.contains(slot) { continue }
                var group = SlotList()
                group.append(slot)
                if let partner = state.partner,
                    chips[partner.chip][partner.channel] != nil
                {
                    group.append(partner)
                }
                for groupSlot in group where !retired.contains(groupSlot) {
                    if var groupState = chips[groupSlot.chip][groupSlot.channel],
                        groupState.phase == .sounding
                    {
                        groupState.phase = .releasing
                        groupState.releaseOrder = stamp()
                        groupState.releaseFinished = false
                        groupState.koffRemaining = 0
                        chips[groupSlot.chip][groupSlot.channel] = groupState
                    }
                    retired.append(groupSlot)
                }
            }
        }
        // 3. Free / tail pair search (scalar summaries only).
        var freeCount = 0
        var freeFirst: Slot?
        var freeSecond: Slot?
        var tailCount = 0
        var bestTail: TailCand?
        var secondTail: TailCand?
        var scanPos = 0
        for chip in order {
            for ch in 0..<18 where !isReserved(chip, ch) {
                scanPos += 1
                if chips[chip][ch] == nil {
                    freeCount += 1
                    let slot = Slot(chip: chip, channel: ch)
                    if freeFirst == nil {
                        freeFirst = slot
                    } else if freeSecond == nil {
                        freeSecond = slot
                    }
                } else if let s = chips[chip][ch], s.phase == .releasing {
                    tailCount += 1
                    let cand = TailCand(
                        slot: Slot(chip: chip, channel: ch), finished: s.releaseFinished,
                        koff: s.releaseFinished ? 0 : s.koffRemaining,
                        release: s.releaseOrder, scan: scanPos)
                    if bestTail == nil || Self.tailLess(cand, bestTail!) {
                        secondTail = bestTail
                        bestTail = cand
                    } else if secondTail == nil || Self.tailLess(cand, secondTail!) {
                        secondTail = cand
                    }
                }
            }
        }
        // Pair preference: same-chip free, cross free, forced
        // sole-free + best tail, same-chip mixed, cross mixed,
        // same-chip tails, cross tails.
        var foundPair: (Slot, Slot)?
        if foundPair == nil {
            for chip in order {
                let f = pseudoFreeOnChip(chip)
                if let a = f.first, let b = f.second {
                    foundPair = (a, b)
                    break
                }
            }
        }
        if foundPair == nil, let a = freeFirst, let b = freeSecond {
            foundPair = (a, b)
        }
        if foundPair == nil, freeCount == 1, let free = freeFirst,
            let forcedTail = pseudoForcedTail(free: free, order: order)
        {
            foundPair = (free, forcedTail.slot)
        }
        if foundPair == nil {
            for chip in order {
                let f = pseudoFreeOnChip(chip)
                let t = pseudoTailsOnChip(chip)
                var pickA: Slot?
                var pickB: Slot?
                if pickA == nil { pickA = f.first }
                if pickA == nil { pickA = f.second } else if pickB == nil { pickB = f.second }
                if let tailSlot = t.first?.slot {
                    if pickA == nil { pickA = tailSlot } else if pickB == nil { pickB = tailSlot }
                }
                if let tailSlot = t.second?.slot {
                    if pickA == nil { pickA = tailSlot } else if pickB == nil { pickB = tailSlot }
                }
                if let a = pickA, let b = pickB {
                    foundPair = (a, b)
                    break
                }
            }
        }
        if foundPair == nil {
            if let a = freeFirst, let b = freeSecond {
                foundPair = (a, b)
            } else if let a = freeFirst, let t = bestTail {
                foundPair = (a, t.slot)
            } else if freeCount == 0, let a = bestTail, let b = secondTail {
                foundPair = (a.slot, b.slot)
            }
        }
        if foundPair == nil {
            for chip in order {
                let t = pseudoTailsOnChip(chip)
                if let a = t.first, let b = t.second {
                    foundPair = (a.slot, b.slot)
                    break
                }
            }
        }
        if foundPair == nil, let a = bestTail, let b = secondTail {
            foundPair = (a.slot, b.slot)
        }
        if let foundPair {
            var evicted = retired
            var occupiedCount = 0
            var soleSingle = false
            for pass in 0..<2 {
                let slot = pass == 0 ? foundPair.0 : foundPair.1
                if let state = chips[slot.chip][slot.channel] {
                    occupiedCount += 1
                    soleSingle = state.partner == nil
                    evicted.append(slot)
                }
            }
            var outcome = Outcome()
            if occupiedCount == 1 && soleSingle { outcome.insert(.pairPartnerReleased) }
            if !retired.isEmpty { outcome.insert(.retrigger) }
            return occupyPseudoPair(
                foundPair.0, foundPair.1, channel: channel, key: key,
                outcome: outcome, evicted: evicted)
        }
        // Below this point at most one slot is reusable: a second
        // free/tail slot would have formed a pair above.
        let reusable: Slot? = freeCount >= 1 ? freeFirst : bestTail?.slot
        let reusableCount = freeCount + tailCount
        // 4. Silent whole-group reclaim. A qualifying group is a
        // consistent pseudo pair (any chips) or a hardware true pair,
        // both halves sounding with both EG bits set; a silent
        // single qualifies alone. Fewest victims first: one silent
        // single beside the reusable slot costs 1; a whole group
        // costs 2 and beats taking halves of two groups.
        if reusableCount == 1, let reusableSlot = reusable {
            // 4a. One silent single beside the reusable slot (1 victim).
            var bestSingle: Slot?
            var bestSingleSameChip = false
            for chip in order {
                for ch in 0..<18 where !isReserved(chip, ch) {
                    guard let s = chips[chip][ch], s.phase == .sounding, s.partner == nil,
                        silentBit(chip: chip, channel: ch, provider: silentMask)
                    else { continue }
                    let sameChip = chip == reusableSlot.chip
                    if bestSingle == nil || (sameChip && !bestSingleSameChip) {
                        bestSingle = Slot(chip: chip, channel: ch)
                        bestSingleSameChip = sameChip
                    }
                }
            }
            if let single = bestSingle {
                var evicted = retired
                if chips[reusableSlot.chip][reusableSlot.channel] != nil {
                    evicted.append(reusableSlot)
                }
                evicted.append(single)
                var outcome: Outcome = .silentReclaimed
                if !retired.isEmpty { outcome.insert(.retrigger) }
                return occupyPseudoPair(
                    reusableSlot, single, channel: channel, key: key,
                    outcome: outcome, evicted: evicted)
            }
            // 4b. One half of a silent group (2 victims incl. the
            // unselected partner, cleared by occupyPseudoPair's
            // unlink scan). Same-chip half first, then scan order.
            var bestEntry: (slot: Slot, groupA: Slot, groupB: Slot)?
            var bestEntrySameChip = false
            for chip in order {
                for ch in 0..<18 where !isReserved(chip, ch) {
                    guard let s = chips[chip][ch], s.phase == .sounding,
                        let partner = s.partner,
                        let groupPartner = silentGroupPartner(
                            Slot(chip: chip, channel: ch), s, provider: silentMask),
                        Self.isAnchored(Slot(chip: chip, channel: ch), partner)
                    else { continue }
                    let anchor = Slot(chip: chip, channel: ch)
                    for pass in 0..<2 {
                        let entrySlot = pass == 0 ? anchor : groupPartner
                        let sameChip = entrySlot.chip == reusableSlot.chip
                        if bestEntry == nil || (sameChip && !bestEntrySameChip) {
                            bestEntry = (entrySlot, anchor, groupPartner)
                            bestEntrySameChip = sameChip
                        }
                    }
                }
            }
            if let entry = bestEntry {
                var evicted = retired
                if chips[reusableSlot.chip][reusableSlot.channel] != nil {
                    evicted.append(reusableSlot)
                }
                if !evicted.contains(entry.groupA) { evicted.append(entry.groupA) }
                if !evicted.contains(entry.groupB) { evicted.append(entry.groupB) }
                var outcome: Outcome = .silentReclaimed
                if !retired.isEmpty { outcome.insert(.retrigger) }
                return occupyPseudoPair(
                    reusableSlot, entry.slot, channel: channel, key: key,
                    outcome: outcome, evicted: evicted)
            }
        } else if reusableCount == 0 {
            // 4c. A whole silent group (same-chip first, then scan).
            var bestGroup: (Slot, Slot)?
            var bestGroupSameChip = false
            for chip in order {
                for ch in 0..<18 where !isReserved(chip, ch) {
                    guard let s = chips[chip][ch], s.phase == .sounding,
                        let partner = s.partner,
                        let groupPartner = silentGroupPartner(
                            Slot(chip: chip, channel: ch), s, provider: silentMask),
                        Self.isAnchored(Slot(chip: chip, channel: ch), partner)
                    else { continue }
                    let anchor = Slot(chip: chip, channel: ch)
                    let sameChip = anchor.chip == groupPartner.chip
                    if bestGroup == nil || (sameChip && !bestGroupSameChip) {
                        bestGroup = (anchor, groupPartner)
                        bestGroupSameChip = sameChip
                    }
                }
            }
            if let group = bestGroup {
                var outcome: Outcome = .silentReclaimed
                if !retired.isEmpty { outcome.insert(.retrigger) }
                var evicted = retired
                evicted.append(group.0)
                evicted.append(group.1)
                return occupyPseudoPair(
                    group.0, group.1, channel: channel, key: key,
                    outcome: outcome, evicted: evicted)
            }
            // 4d. Two silent singles: same-chip pair first (earliest
            // chip in scan order), else the first two singles.
            var singlePair: (Slot, Slot)?
            var firstSingle: Slot?
            var secondSingle: Slot?
            for chip in order where singlePair == nil {
                var onChipA: Slot?
                var onChipB: Slot?
                for ch in 0..<18 where !isReserved(chip, ch) {
                    guard let s = chips[chip][ch], s.phase == .sounding, s.partner == nil,
                        silentBit(chip: chip, channel: ch, provider: silentMask)
                    else { continue }
                    let slot = Slot(chip: chip, channel: ch)
                    if firstSingle == nil {
                        firstSingle = slot
                    } else if secondSingle == nil {
                        secondSingle = slot
                    }
                    if onChipA == nil {
                        onChipA = slot
                    } else if onChipB == nil {
                        onChipB = slot
                        break
                    }
                }
                if let a = onChipA, let b = onChipB { singlePair = (a, b) }
            }
            if singlePair == nil, let a = firstSingle, let b = secondSingle {
                singlePair = (a, b)
            }
            if let pair = singlePair {
                var outcome: Outcome = .silentReclaimed
                if !retired.isEmpty { outcome.insert(.retrigger) }
                var evicted = retired
                evicted.append(pair.0)
                evicted.append(pair.1)
                return occupyPseudoPair(
                    pair.0, pair.1, channel: channel, key: key,
                    outcome: outcome, evicted: evicted)
            }
        }
        // 5. Strategy C for the missing slots.
        var firstReusable = reusableCount >= 1 ? reusable : nil
        var silentFirst: Slot?
        if firstReusable == nil {
            // Exactly one EG-silent single and no reusable slot: use
            // it as the first slot and follow the missing-1 rule
            // rather than stealing an audible voice for one voice.
            var silentCount = 0
            var found: Slot?
            for chip in 0..<chipCount {
                for ch in 0..<18 where !isReserved(chip, ch) {
                    guard let s = chips[chip][ch], s.phase == .sounding, s.partner == nil,
                        silentBit(chip: chip, channel: ch, provider: silentMask)
                    else { continue }
                    silentCount += 1
                    found = Slot(chip: chip, channel: ch)
                }
            }
            if silentCount == 1 {
                silentFirst = found
                firstReusable = found
            }
        }
        if let first = firstReusable {
            // Missing 1: complete only by sacrificing a
            // quieter-or-equal whole single/pseudo victim; a louder
            // old voice is kept and the new note degrades onto the
            // reusable slot.
            if let victim = bestVictim(
                channel: channel, pseudoOnly: false, excluding: silentFirst),
                victim.level <= incomingLevel
            {
                var evicted = retired
                if chips[first.chip][first.channel] != nil { evicted.append(first) }
                if !evicted.contains(victim.slot) { evicted.append(victim.slot) }
                if let victimPartner = victim.partner, !evicted.contains(victimPartner) {
                    evicted.append(victimPartner)
                }
                var outcome: Outcome = .stolen
                if !retired.isEmpty { outcome.insert(.retrigger) }
                if silentFirst != nil { outcome.insert(.silentReclaimed) }
                return occupyPseudoPair(
                    first, victim.slot, channel: channel, key: key,
                    outcome: outcome, evicted: evicted)
            }
            var result = occupySingle(
                Pick(
                    chip: first.chip, channel: first.channel,
                    silentSlots: silentFirst == nil ? 0 : 1),
                channel: channel, key: key, kind: .twoOperator)
            result.outcome.insert(.degradedToTwoOperator)
            if !retired.isEmpty {
                result.outcome.insert(.retrigger)
                for slot in retired.reversed() where !result.evicted.contains(slot) {
                    result.evicted.insert(slot, at: 0)
                }
            }
            return result
        }
        // Missing 2: quietest replaceable whole note (single or
        // pseudo, level then oldest); never a sounding true-4op.
        // A pseudo victim is taken on both slots as a complete
        // pair; a single victim degrades the new note to one
        // voice. No legal victim: drop.
        guard let victim = bestVictim(channel: channel, pseudoOnly: false) else {
            return nil
        }
        if victim.isPseudo, let partner = victim.partner {
            var outcome: Outcome = .stolen
            if !retired.isEmpty { outcome.insert(.retrigger) }
            var evicted = retired
            evicted.append(victim.slot)
            evicted.append(partner)
            return occupyPseudoPair(
                victim.slot, partner, channel: channel, key: key,
                outcome: outcome, evicted: evicted)
        }
        var result = occupySingle(
            Pick(chip: victim.slot.chip, channel: victim.slot.channel),
            channel: channel, key: key, kind: .twoOperator)
        result.outcome.insert(.degradedToTwoOperator)
        if !retired.isEmpty {
            result.outcome.insert(.retrigger)
            for slot in retired.reversed() where !result.evicted.contains(slot) {
                result.evicted.insert(slot, at: 0)
            }
        }
        return result
    }
    private struct TailCand {
        var slot: Slot
        var finished: Bool
        var koff: Int
        var release: UInt64
        var scan: Int
    }

    private static func tailLess(_ a: TailCand, _ b: TailCand) -> Bool {
        if a.finished != b.finished { return a.finished }
        if a.koff != b.koff { return a.koff < b.koff }
        if a.release != b.release { return a.release < b.release }
        return a.scan < b.scan
    }

    private func pseudoTailsOnChip(_ chipIndex: Int) -> (first: TailCand?, second: TailCand?) {
        var first: TailCand?
        var second: TailCand?
        for ch in 0..<18 where !isReserved(chipIndex, ch) {
            guard let s = chips[chipIndex][ch], s.phase == .releasing else { continue }
            let cand = TailCand(
                slot: Slot(chip: chipIndex, channel: ch), finished: s.releaseFinished,
                koff: s.releaseFinished ? 0 : s.koffRemaining,
                release: s.releaseOrder, scan: ch)
            if first == nil || Self.tailLess(cand, first!) {
                second = first
                first = cand
            } else if second == nil || Self.tailLess(cand, second!) {
                second = cand
            }
        }
        return (first, second)
    }

    private func pseudoFreeOnChip(_ chipIndex: Int) -> (first: Slot?, second: Slot?) {
        var first: Slot?
        var second: Slot?
        for ch in 0..<18 where !isReserved(chipIndex, ch) && chips[chipIndex][ch] == nil {
            if first == nil {
                first = Slot(chip: chipIndex, channel: ch)
            } else if second == nil {
                second = Slot(chip: chipIndex, channel: ch)
                break
            }
        }
        return (first, second)
    }

    /// Best tail to pair with the sole free slot: finished first,
    /// then smallest koff; same-chip as the free slot only breaks
    /// ties, then oldest.
    private func pseudoForcedTail(free: Slot, order: ChipOrder) -> TailCand? {
        var best: TailCand?
        var pos = 0
        for chip in order {
            for ch in 0..<18 where !isReserved(chip, ch) {
                pos += 1
                guard let s = chips[chip][ch], s.phase == .releasing else { continue }
                let cand = TailCand(
                    slot: Slot(chip: chip, channel: ch), finished: s.releaseFinished,
                    koff: s.releaseFinished ? 0 : s.koffRemaining,
                    release: s.releaseOrder, scan: pos)
                guard let current = best else {
                    best = cand
                    continue
                }
                let candWins: Bool
                if cand.finished != current.finished {
                    candWins = cand.finished
                } else if cand.koff != current.koff {
                    candWins = cand.koff < current.koff
                } else if (cand.slot.chip == free.chip) != (current.slot.chip == free.chip) {
                    candWins = cand.slot.chip == free.chip
                } else if cand.release != current.release {
                    candWins = cand.release < current.release
                } else {
                    candWins = cand.scan < current.scan
                }
                if candWins { best = cand }
            }
        }
        return best
    }

    private func pairClassOf(chip: Int, pair: (Int, Int)) -> (
        rank: Int, key: UInt64, occupiedCount: Int, solePartnerReleased: Bool
    )? {
        let a = chips[chip][pair.0]
        let b = chips[chip][pair.1]
        if a?.phase == .sounding || b?.phase == .sounding { return nil }
        var occupiedCount = 0
        var soleHasPartner = false
        var oldestRelease: UInt64?
        var koff = 0
        for pass in 0..<2 {
            guard let state = pass == 0 ? a : b else { continue }
            occupiedCount += 1
            soleHasPartner = state.partner != nil
            koff = max(koff, state.koffRemaining)
            if !state.releaseFinished {
                oldestRelease = min(oldestRelease ?? state.releaseOrder, state.releaseOrder)
            }
        }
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

    private mutating func silentGroupPartner(
        _ slot: Slot, _ state: VoiceState, provider: (Int) -> UInt32
    ) -> Slot? {
        guard let partner = state.partner,
            let partnerState = chips[partner.chip][partner.channel],
            partnerState.partner == slot, partnerState.phase == .sounding,
            silentBit(chip: slot.chip, channel: slot.channel, provider: provider),
            silentBit(chip: partner.chip, channel: partner.channel, provider: provider)
        else { return nil }
        let hardwarePair =
            slot.chip == partner.chip
            && Self.fourOperatorPairs.contains {
                ($0.0 == slot.channel && $0.1 == partner.channel)
                    || ($0.0 == partner.channel && $0.1 == slot.channel)
            }
        let kindsOK =
            (state.kind == .pseudoFourOperator && partnerState.kind == .pseudoFourOperator)
            || (state.kind == .fourOperator && partnerState.kind == .fourOperator
                && hardwarePair)
        return kindsOK ? partner : nil
    }

    private static func isAnchored(_ slot: Slot, _ partner: Slot) -> Bool {
        slot.chip < partner.chip
            || (slot.chip == partner.chip && slot.channel < partner.channel)
    }

    private struct Pick {
        var chip: Int
        var channel: Int
        var silentSlots: Int = 0
    }

    private func usableSlot(_ chip: Int, _ ch: Int, allowPairHalves: Bool) -> Bool {
        if isReserved(chip, ch) { return false }
        guard !allowPairHalves, let state = chips[chip][ch],
            let partner = state.partner
        else { return true }
        // Pseudo halves are independent 2-op voices: a single
        // may reuse one releasing pseudo tail on its own (the
        // other half keeps its tail via unlinkPartner), without
        // waiting for the whole group to finish. Sounding
        // pseudo halves stay gated (Strategy-C victim path).
        if state.kind == .pseudoFourOperator, state.phase == .releasing {
            return true
        }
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

    /// Category order: free → releasing (oldest) → reusable → quietest → oldest.
    /// (Release-before-reusable mirrors the spec §3 order verbatim.)
    private mutating func pickSingleSlot(
        channel: UInt8, allowPairHalves: Bool, instrumentKey: Int = -1,
        silentMask: (Int) -> UInt32 = { _ in 0 }
    ) -> Pick? {
        let order = chipOrder(affinityFor: channel)
        // Upstream OffDelay scoring order (calculateChipChannelGoodness):
        // free, finished (same instrument first), still-releasing
        // (same instrument by remaining koff, then any oldest), steal.
        // Free.
        for chip in order {
            for ch in 0..<18
            where usableSlot(chip, ch, allowPairHalves: allowPairHalves) && chips[chip][ch] == nil {
                return Pick(chip: chip, channel: ch)
            }
        }
        // Finished releases (koff elapsed): same instrument first.
        if instrumentKey >= 0 {
            for chip in order {
                for ch in 0..<18 where usableSlot(chip, ch, allowPairHalves: allowPairHalves) {
                    if let s = chips[chip][ch], s.phase == .releasing,
                        s.releaseFinished, s.instrumentKey == instrumentKey
                    {
                        return Pick(chip: chip, channel: ch)
                    }
                }
            }
        }
        for chip in order {
            for ch in 0..<18 where usableSlot(chip, ch, allowPairHalves: allowPairHalves) {
                if let s = chips[chip][ch], s.phase == .releasing, s.releaseFinished {
                    return Pick(chip: chip, channel: ch)
                }
            }
        }
        // Still releasing, same instrument first (smallest remaining koff).
        if instrumentKey >= 0 {
            var best: (koff: Int, order: UInt64, pick: Pick)?
            for chip in order {
                for ch in 0..<18 where usableSlot(chip, ch, allowPairHalves: allowPairHalves) {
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
        var oldestReleasing: (order: UInt64, pick: Pick)?
        for chip in order {
            for ch in 0..<18 where usableSlot(chip, ch, allowPairHalves: allowPairHalves) {
                if let s = chips[chip][ch], s.phase == .releasing, !s.releaseFinished,
                    oldestReleasing == nil || s.releaseOrder < oldestReleasing!.order
                {
                    oldestReleasing = (s.releaseOrder, Pick(chip: chip, channel: ch))
                }
            }
        }
        if let oldestReleasing { return oldestReleasing.pick }
        // Silent sounding reclaim before stealing. Entire group
        // must qualify: a single with its bit set, or a complete
        // pair with both halves sounding and both bits set
        // (occupySingle evicts both). Mixed groups are excluded.
        // Pseudo groups may be reclaimed even when allowPairHalves
        // is false (their halves are independent 2-op voices);
        // true pairs require usable() as before.
        for chip in order {
            let mask = querySilentMask(chip: chip, provider: silentMask)
            for ch in 0..<18 where !isReserved(chip, ch) {
                guard let s = chips[chip][ch], s.phase == .sounding else { continue }
                let ownSilent = mask & (UInt32(1) << UInt32(ch)) != 0
                if let partner = s.partner {
                    guard let ps = chips[partner.chip][partner.channel],
                        ps.partner == Slot(chip: chip, channel: ch), ps.phase == .sounding
                    else { continue }
                    let partnerSilent =
                        querySilentMask(chip: partner.chip, provider: silentMask)
                        & (UInt32(1) << UInt32(partner.channel)) != 0
                    let anchored: Bool
                    let kindsOK: Bool
                    if s.kind == .fourOperator {
                        anchored = Self.fourOperatorPairs.contains(where: { $0.0 == ch })
                        kindsOK = ps.kind == .fourOperator
                    } else if s.kind == .pseudoFourOperator {
                        anchored =
                            chip < partner.chip || (chip == partner.chip && ch < partner.channel)
                        kindsOK = ps.kind == .pseudoFourOperator
                    } else {
                        continue
                    }
                    if s.kind != .pseudoFourOperator,
                        !usableSlot(chip, ch, allowPairHalves: allowPairHalves)
                    {
                        continue
                    }
                    if anchored && kindsOK && ownSilent && partnerSilent {
                        return Pick(chip: chip, channel: ch, silentSlots: 2)
                    }
                } else if ownSilent && usableSlot(chip, ch, allowPairHalves: allowPairHalves) {
                    return Pick(chip: chip, channel: ch, silentSlots: 1)
                }
            }
        }
        // Quietest sounding, then oldest sounding.
        var quietest: (level: Double, order: UInt64, pick: Pick)?
        for chip in order {
            for ch in 0..<18 where usableSlot(chip, ch, allowPairHalves: allowPairHalves) {
                if let s = chips[chip][ch], s.phase == .sounding,
                    quietest == nil || (s.levelHint, s.order) < (quietest!.level, quietest!.order)
                {
                    quietest = (s.levelHint, s.order, Pick(chip: chip, channel: ch))
                }
            }
        }
        return quietest?.pick
    }

    /// Sever `slot`'s link to its partner when `slot` is about to
    /// be overwritten. Sounding partner: the whole pair voice is
    /// taken — partner cleared and returned for eviction, never
    /// split. Releasing pseudo partner (the picked slot is a reused
    /// tail): preserve that slot's release state and koff countdown,
    /// sever only the link, and do not evict it — pseudo halves are
    /// independent 2-op voices. A releasing true-4op partner is NOT
    /// preserved: it clears as before, so pair recycling is not
    /// broken. Partners being overwritten themselves are excluded.
    private mutating func unlinkPartner(of slot: Slot, excluding: SlotList) -> SlotList {
        guard let state = chips[slot.chip][slot.channel], let partner = state.partner,
            !excluding.contains(partner),
            var partnerState = chips[partner.chip][partner.channel]
        else { return SlotList() }
        if partnerState.phase == .releasing, partnerState.kind == .pseudoFourOperator {
            partnerState.partner = nil
            partnerState.isPseudoPrimary = false
            partnerState.kind = .twoOperator
            chips[partner.chip][partner.channel] = partnerState
            return SlotList()
        }
        chips[partner.chip][partner.channel] = nil
        return SlotList(partner)
    }

    private mutating func occupySingle(
        _ pick: Pick, channel: UInt8, key: UInt8, kind: Kind
    ) -> Allocation {
        var evicted = SlotList()
        var outcome = Outcome()
        if let existing = chips[pick.chip][pick.channel] {
            evicted = SlotList(Slot(chip: pick.chip, channel: pick.channel))
            var stolen = existing.phase == .sounding
            if let partner = existing.partner {
                if chips[partner.chip][partner.channel]?.phase == .sounding { stolen = true }
                evicted.append(
                    contentsOf: unlinkPartner(
                        of: Slot(chip: pick.chip, channel: pick.channel),
                        excluding: SlotList(Slot(chip: pick.chip, channel: pick.channel))))
            }
            if stolen && pick.silentSlots == 0 { outcome.insert(.stolen) }
            if pick.silentSlots > 0 { outcome.insert(.silentReclaimed) }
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
        outcome: Outcome, evicted: SlotList
    ) -> Allocation {
        let master = Slot(chip: chip, channel: pair.0)
        let partner = Slot(chip: chip, channel: pair.1)
        var allEvicted = evicted
        for pass in 0..<2 {
            let overwritten = pass == 0 ? master : partner
            for extra in unlinkPartner(of: overwritten, excluding: SlotList(master, partner))
            where !allEvicted.contains(extra) {
                allEvicted.append(extra)
            }
        }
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
        return Allocation(
            slot: master, partner: partner, outcome: outcome, evicted: allEvicted)
    }

    private mutating func occupyPseudoPair(
        _ first: Slot, _ second: Slot, channel: UInt8, key: UInt8,
        outcome: Outcome, evicted: SlotList
    ) -> Allocation {
        var allEvicted = evicted
        for pass in 0..<2 {
            let overwritten = pass == 0 ? first : second
            for extra in unlinkPartner(of: overwritten, excluding: SlotList(first, second))
            where !allEvicted.contains(extra) {
                allEvicted.append(extra)
            }
        }
        let order = stamp()
        chips[first.chip][first.channel] = VoiceState(
            midiChannel: channel, key: key, kind: .pseudoFourOperator, phase: .sounding,
            releaseFinished: false, order: order, releaseOrder: 0, levelHint: 1,
            partner: second, isPseudoPrimary: true)
        chips[second.chip][second.channel] = VoiceState(
            midiChannel: channel, key: key, kind: .pseudoFourOperator, phase: .sounding,
            releaseFinished: false, order: order, releaseOrder: 0, levelHint: 1,
            partner: first, isPseudoPrimary: false)
        lastChipByChannel[channel] = first.chip
        return Allocation(
            slot: first, partner: second, outcome: outcome, evicted: allEvicted)
    }

    // MARK: - noteOff / lifecycle

    mutating func noteOff(channel: UInt8, key: UInt8) -> SlotList {
        var freed = SlotList()
        // Rhythm voices first (dedicated slots keyed by kind).
        for kind in Self.rhythmKinds {
            guard var state = rhythmVoices[kind], state.midiChannel == channel,
                state.key == key
            else { continue }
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

    mutating func allNotesOff(channel: UInt8?) -> LargeSlotList {
        var freed = LargeSlotList()
        for kind in Self.rhythmKinds {
            guard var state = rhythmVoices[kind] else { continue }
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
            for kind in Self.rhythmKinds
            where Self.rhythmPhysicalChannel(kind) == slot.channel {
                guard var state = rhythmVoices[kind], state.phase == .releasing else { continue }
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
        let clamped = Self.clampedChipCount(n)
        if clamped < chipCount {
            // Sever retained halves whose partner sits on a dropped
            // chip: they become independent singles (a dropped true
            // or pseudo partner can no longer be indexed).
            for chip in 0..<clamped {
                for ch in 0..<18 {
                    if var state = chips[chip][ch], let partner = state.partner,
                        partner.chip >= clamped
                    {
                        state.partner = nil
                        state.isPseudoPrimary = false
                        if state.kind == .pseudoFourOperator || state.kind == .fourOperator {
                            state.kind = .twoOperator
                        }
                        chips[chip][ch] = state
                    }
                }
            }
            chips.removeSubrange(clamped..<chipCount)
        } else if clamped > chipCount {
            for _ in chipCount..<clamped {
                chips.append([VoiceState?](repeating: nil, count: 18))
            }
        }
        chipCount = clamped
    }
}
