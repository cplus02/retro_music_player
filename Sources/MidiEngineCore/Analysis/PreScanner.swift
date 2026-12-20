// SPDX-License-Identifier: GPL-3.0-or-later
// pre-scan standard detection per (subsequence, port) (§5.1).
//
// Streaming single pass per segment (no event copying): per-port evidence
// accumulators plus a segment MT-32-name flag. Reset/note ordering replays
// the §6.2 merge exactly (shared `MergeOrder` head rule with PortRouting — never
// materialized, early-exiting once every reset and per-port first note has
// an emission rank), so verdicts describe the order actually played.
//
// Evidence semantics (see ticket + spec analysis):
// - Rule 1: last qualifying reset (pre-first-note by merge order; all
//   resets qualify when the port has no notes). True resets never score.
// - MT-32 DT1 is dual-channeled: Rule-1-routed when pre-note AND always
//   +100/scored (it is data shaped like a marker).
// - Rule 2: per-occurrence sysex (+100/+80), distinct XG banks (capped
//   +80), ≥3-channel nonzero CC0 (+30), GM2 CC0 (+50 once).
// - MT-32 heuristic (+10): port notes ⊆ Ch 2–10 (1-based) + segment/file
//   MT-32 name, only with zero other scores AND zero resets on the port.
// - Rule 3: ports with no resets and zero scores inherit the pooled
//   subsequence verdict when the pool has evidence, else own GM1 default.
// - Rule 3 (spec): post-note true resets are fully inert in prescan.

/// Pre-scan result: per-segment port verdicts plus inspect diagnostics.
public struct PreScanResult: Sendable, Equatable {
    public struct PortVerdict: Sendable, Equatable {
        public var standard: MIDIStandard
        /// All five scores, always complete (zeros included).
        public var scores: [MIDIStandard: Int]
        /// True when inherited from the subsequence verdict.
        public var inherited: Bool
        /// Last reset (merge order) before the SEGMENT's first velocity>0
        /// note-on on this port; nil when this port has no such reset.
        /// Segment-wide boundary: once any port sounds, playback has begun,
        /// so a still-silent port's later resets are not an opening.
        /// Opening evidence for the automatic XG route (policy B).
        public var lastPreNoteReset: MIDIStandard?
        /// Any non-XG reset on this port at/after the SEGMENT's first
        /// velocity>0 note-on (mid-song standard switch; blocks the
        /// automatic XG route even if a later XG reset switches back).
        public var hasPostNoteNonXGReset: Bool

        public init(
            standard: MIDIStandard, scores: [MIDIStandard: Int], inherited: Bool,
            lastPreNoteReset: MIDIStandard? = nil, hasPostNoteNonXGReset: Bool = false
        ) {
            self.standard = standard
            self.scores = scores
            self.inherited = inherited
            self.lastPreNoteReset = lastPreNoteReset
            self.hasPostNoteNonXGReset = hasPostNoteNonXGReset
        }
    }
    /// Segments (Type 2: one per track; else one): port → verdict.
    public var segments: [[UInt8: PortVerdict]]
    public var diagnostics: [Diagnostic]

    public init(
        segments: [[UInt8: PortVerdict]] = [], diagnostics: [Diagnostic] = []
    ) {
        self.segments = segments
        self.diagnostics = diagnostics
    }
}

public struct PreScanner: Sendable {
    public init() {}

    /// Merge-order position (tick, then track, then in-track sequence).
    typealias Position = (tick: UInt32, track: Int, seq: Int)

    /// Per-channel role statistics for the no-SysEx MT-32 fingerprint
    /// (§4.3 M5–M7) and the GM-drum veto.
    final class ChannelStats {
        var noteCount = 0
        var active = 0
        var maxPoly = 0
        /// 128-bin pitch histogram (median without storing every note).
        var pitches = [UInt16](repeating: 0, count: 128)
        var programs = Set<UInt8>()
        /// key → start tick for notes still held (per track scan).
        var starts: [UInt8: UInt32] = [:]
        var longNotes = 0
    }

    final class PortEvidence {
        var resets: [(position: Position, standard: MIDIStandard)] = []
        var mt32Count = 0
        var mt32Custom = false
        var xgCount = 0
        var gsCount = 0
        var gsDisplay = false
        var gsExit = false
        var xgBanks = Set<UInt8>()
        var cc0Channels = Set<UInt8>()
        var cc32Values = Set<UInt8>()
        var gm2Bank = false
        /// GS/XG drum-key NRPN (CC99 = 18/19/1A/1C) on the drum channel.
        var gsDrumNRPN = false
        var noteChannels = Set<UInt8>()
        var hasNotes = false
        var hasBankSelect = false
        var hasGMController = false
        var hasRPN = false
        var hasNRPN = false
        var hasCC10 = false
        var hasCC111 = false
        var channels: [UInt8: ChannelStats] = [:]
    }

    /// Merge-walk identity (global track + in-track sequence).
    struct TrackSeq: Hashable, Sendable {
        var track: Int
        var seq: Int
    }

    /// Scan every subsequence × used port. `fileName` feeds the MT-32
    /// heuristic (spec: track text or file name).
    public func scan(
        _ file: ParsedMIDIFile, fileName: String? = nil, budget: inout MemoryBudget
    ) throws -> PreScanResult {
        let segmentTracks: [[Int]] =
            file.format == .type2
            ? file.tracks.indices.map { [$0] }
            : [Array(file.tracks.indices)]
        var segments: [[UInt8: PreScanResult.PortVerdict]] = []
        var diagnostics: [Diagnostic] = []
        let beatTicks: UInt32
        switch file.timeDivision {
        case .ppq(let ppq):
            beatTicks = UInt32(max(1, ppq))
        case .smpte(_, let ticksPerFrame):
            beatTicks = UInt32(max(1, ticksPerFrame)) * 4
        }
        for (segmentIndex, indices) in segmentTracks.enumerated() {
            let tracks = indices.map { (global: $0, track: file.tracks[$0]) }
            let named = segmentHasMT32Name(
                tracks: tracks, arena: file.arena, fileName: fileName
            )
            let fmText = segmentHasFMText(tracks: tracks, arena: file.arena)
            let verdicts = try scanSegment(
                tracks: tracks, arena: file.arena, mt32Named: named, fmText: fmText,
                beatTicks: beatTicks,
                segmentIndex: segmentIndex, budget: &budget, diagnostics: &diagnostics
            )
            segments.append(verdicts)
        }
        return PreScanResult(segments: segments, diagnostics: diagnostics)
    }

    // MARK: - internals

    func segmentHasMT32Name(
        tracks: [(global: Int, track: ParsedMIDIFile.Track)],
        arena: PayloadArena, fileName: String?
    ) -> Bool {
        if let fileName, Self.hasMT32Mark(Array(fileName.utf8)) {
            return true
        }
        for (_, track) in tracks {
            for event in track.events {
                guard event.kind == .meta, Self.isTextMeta(event.data1),
                    let slice = event.payloadSlice
                else {
                    continue
                }
                if Self.hasMT32Mark(arena[slice]) {
                    return true
                }
            }
        }
        return false
    }

    /// §4.5 T6: text that says the file was voiced for OPL/AdLib FM. Those
    /// files can share the MT-32 channel layout; they are not MT-32.
    func segmentHasFMText(
        tracks: [(global: Int, track: ParsedMIDIFile.Track)],
        arena: PayloadArena
    ) -> Bool {
        for (_, track) in tracks {
            for event in track.events {
                guard event.kind == .meta, Self.isTextMeta(event.data1),
                    let slice = event.payloadSlice
                else {
                    continue
                }
                if Self.hasFMMark(arena[slice]) {
                    return true
                }
            }
        }
        return false
    }

    static func isTextMeta(_ type: UInt8) -> Bool {
        type == 0x01 || type == 0x02 || type == 0x03 || type == 0x04 || type == 0x06
    }

    /// Case-insensitive "mt-32" or "mt32" (underscores/dashes both appear in
    /// the wild; digits make false positives negligible). §4.5 T1 also names
    /// LAPC, CM-32L, CM32L, CM-64 and "Roland LA".
    static func hasMT32Mark<S: Sequence>(_ bytes: S) -> Bool where S.Element == UInt8 {
        let lowered = lowercased(bytes)
        if lowered.count < 4 {
            return false
        }
        for i in 0...(lowered.count - 4) {
            if lowered[i] == 0x6D, lowered[i + 1] == 0x74 {
                if lowered[i + 2] == 0x2D, i + 4 < lowered.count,
                    lowered[i + 3] == 0x33, lowered[i + 4] == 0x32
                {
                    return true
                }
                if lowered[i + 2] == 0x33, lowered[i + 3] == 0x32 {
                    return true
                }
            }
        }
        for word in ["lapc", "cm-32l", "cm32l", "cm-64", "cm64", "roland la"] {
            if containsWord(lowered, Array(word.utf8)) {
                return true
            }
        }
        return false
    }

    /// Case-insensitive OPL/AdLib/FM wording (word-bounded, so "SONGS" is
    /// untouched). Any hit vetoes the MT-32 fingerprint for that segment.
    static func hasFMMark<S: Sequence>(_ bytes: S) -> Bool where S.Element == UInt8 {
        let lowered = lowercased(bytes)
        for word in ["opl", "opl2", "opl3", "adlib", "ad lib", "sound blaster", "sb16", "fm"] {
            if containsWord(lowered, Array(word.utf8)) {
                return true
            }
        }
        return false
    }

    static func lowercased<S: Sequence>(_ bytes: S) -> [UInt8] where S.Element == UInt8 {
        bytes.map { b in (b >= 0x41 && b <= 0x5A) ? b + 0x20 : b }
    }

    /// ASCII word-boundary match: the byte before/after must not be a letter
    /// or digit, so "GS" never matches inside "SONGS".
    static func containsWord(_ haystack: [UInt8], _ needle: [UInt8]) -> Bool {
        guard !needle.isEmpty, haystack.count >= needle.count else { return false }
        var i = 0
        while i <= haystack.count - needle.count {
            if haystack[i] == needle[0] {
                var match = true
                for j in 1..<needle.count where haystack[i + j] != needle[j] {
                    match = false
                    break
                }
                if match {
                    let before = i == 0 ? 0x20 : haystack[i - 1]
                    let afterIndex = i + needle.count
                    let after = afterIndex >= haystack.count ? 0x20 : haystack[afterIndex]
                    if !isWordByte(before), !isWordByte(after) {
                        return true
                    }
                }
            }
            i += 1
        }
        return false
    }

    static func isWordByte(_ b: UInt8) -> Bool {
        (b >= 0x30 && b <= 0x39) || (b >= 0x61 && b <= 0x7A)
    }

    func scanSegment(
        tracks: [(global: Int, track: ParsedMIDIFile.Track)],
        arena: PayloadArena, mt32Named: Bool, fmText: Bool, beatTicks: UInt32,
        segmentIndex: Int,
        budget: inout MemoryBudget, diagnostics: inout [Diagnostic]
    ) throws -> [UInt8: PreScanResult.PortVerdict] {
        var ports: [UInt8: PortEvidence] = [:]
        for (globalIndex, track) in tracks {
            for evidence in ports.values {
                for stats in evidence.channels.values {
                    stats.active = 0
                    stats.starts.removeAll(keepingCapacity: true)
                }
            }
            for (seq, event) in track.events.enumerated() {
                if ports[event.port] == nil {
                    try budget.reserve(256, context: "prescan port state")
                    ports[event.port] = PortEvidence()
                }
                guard let evidence = ports[event.port] else { continue }
                try accumulate(
                    event, tick: event.tick, track: globalIndex, seq: seq,
                    arena: arena, beatTicks: beatTicks, evidence: evidence,
                    budget: &budget
                )
            }
        }
        // Merge-order ranks (shared head rule with PortRouting): every reset and
        // per-port first note gets the emission rank it would play under.
        let ranks = try mergeRanks(tracks: tracks, ports: ports, arena: arena, budget: &budget)
        func rankOf(_ reset: (position: Position, standard: MIDIStandard)) -> Int {
            ranks.reset[TrackSeq(track: reset.position.track, seq: reset.position.seq)]
                ?? Int.max
        }
        // Subsequence pool (resets + summed scores + earliest note rank).
        var poolResets: [(position: Position, standard: MIDIStandard)] = []
        var poolScores = emptyScores()
        var portScores: [UInt8: [MIDIStandard: Int]] = [:]
        for port in ports.keys.sorted() {
            guard let evidence = ports[port] else { continue }
            poolResets += evidence.resets
            let scores = score(evidence, mt32Named: mt32Named, fmText: fmText)
            portScores[port] = scores
            for (standard, points) in scores {
                poolScores[standard, default: 0] += points
            }
        }
        let poolFirstRank = ranks.note.values.min()
        let subQualifying = poolResets.filter { reset in
            poolFirstRank.map { rankOf(reset) < $0 } ?? true
        }
        let subHasEvidence =
            !subQualifying.isEmpty || poolScores.values.contains(where: { $0 > 0 })
        let subStandard: MIDIStandard
        let poolB2 = ports.values.contains { !$0.cc32Values.isDisjoint(with: 1...4) }
        let poolMT32Custom = ports.values.contains(where: \.mt32Custom)
        let poolCh1Notes = ports.values.contains { $0.noteChannels.contains(0) }
        if let resolved = resolvedReset(
            subQualifying, hasB2: poolB2, hasMT32Custom: poolMT32Custom,
            hasCh1Notes: poolCh1Notes, rankOf: rankOf
        ) {
            subStandard = resolved
        } else {
            subStandard = rule2Winner(poolScores)
        }
        var subConflicts: [String] = []
        let subResetStandards = Set(subQualifying.map(\.standard))
        if subResetStandards.count > 1 {
            subConflicts.append(
                "conflicting resets (\(subResetStandards.sorted(by: { "\($0)" < "\($1)" }).map { "\($0)" }.joined(separator: ","))); using \(subStandard) (last)"
            )
        }
        if subQualifying.isEmpty {
            let top = poolScores.values.max() ?? 0
            if top > 0, poolScores.filter({ $0.value == top }).count > 1 {
                subConflicts.append(
                    "score tie at \(top); priority \(subStandard)"
                )
            }
        }
        // Per-port verdicts.
        var verdicts: [UInt8: PreScanResult.PortVerdict] = [:]
        var anyInherited = false
        for port in ports.keys.sorted() {
            guard let evidence = ports[port],
                let scores = portScores[port]
            else {
                continue
            }
            let firstRank = ranks.note[port]
            // Opening evidence recorded in the same filter pass (one rank
            // lookup per reset): the last reset before the SEGMENT's first
            // note (poolFirstRank — playback has begun once any port
            // sounds, so a silent port's later resets are not an opening),
            // plus any non-XG reset at/after that first note.
            var lastPreNoteReset: MIDIStandard? = nil
            var lastPreRank = -1
            var hasPostNoteNonXGReset = false
            let qualifying = evidence.resets.filter { reset in
                let rank = rankOf(reset)
                if let poolFirstRank {
                    if rank < poolFirstRank {
                        if rank > lastPreRank {
                            lastPreRank = rank
                            lastPreNoteReset = reset.standard
                        }
                    } else if reset.standard != .xg {
                        hasPostNoteNonXGReset = true
                    }
                } else if rank > lastPreRank {
                    lastPreRank = rank
                    lastPreNoteReset = reset.standard
                }
                return firstRank.map { rank < $0 } ?? true
            }
            let standard: MIDIStandard
            let source: String
            let inherited: Bool
            if let last = qualifying.max(by: { rankOf($0) < rankOf($1) }) {
                standard =
                    resolvedReset(
                        qualifying, hasB2: !evidence.cc32Values.isDisjoint(with: 1...4),
                        hasMT32Custom: evidence.mt32Custom,
                        hasCh1Notes: evidence.noteChannels.contains(0),
                        rankOf: rankOf
                    ) ?? last.standard
                source = "reset \(last.standard)"
                inherited = false
                let distinct = Set(qualifying.map(\.standard))
                if distinct.count > 1 {
                    try note(
                        .standardConflict, segmentIndex, port,
                        "conflicting resets (\(distinct.map { "\($0)" }.sorted().joined(separator: ","))); using \(standard) (last)",
                        diagnostics: &diagnostics, budget: &budget
                    )
                }
            } else if scores.values.contains(where: { $0 > 0 }) {
                standard = rule2Winner(scores)
                source = "rule2"
                inherited = false
                let top = scores.values.max() ?? 0
                if scores.filter({ $0.value == top }).count > 1 {
                    try note(
                        .standardConflict, segmentIndex, port,
                        "score tie at \(top); priority \(standard)",
                        diagnostics: &diagnostics, budget: &budget
                    )
                }
            } else if subHasEvidence {
                standard = subStandard
                source = "inherited \(subStandard)"
                inherited = true
                anyInherited = true
            } else {
                standard = .gm1
                source = "default"
                inherited = false
            }
            try budget.reserve(128, context: "prescan verdict")
            verdicts[port] = PreScanResult.PortVerdict(
                standard: standard, scores: scores, inherited: inherited,
                lastPreNoteReset: lastPreNoteReset,
                hasPostNoteNonXGReset: hasPostNoteNonXGReset)
            try info(
                segmentIndex, port, standard, scores, source,
                diagnostics: &diagnostics, budget: &budget
            )
        }
        if anyInherited {
            for conflict in subConflicts {
                try note(
                    .standardConflict, segmentIndex, nil,
                    "subsequence \(conflict)",
                    diagnostics: &diagnostics, budget: &budget
                )
            }
        }
        return verdicts
    }

    func emptyScores() -> [MIDIStandard: Int] {
        [.mt32: 0, .xg: 0, .gs: 0, .gm2: 0, .gm1: 0]
    }

    func score(
        _ evidence: PortEvidence, mt32Named: Bool, fmText: Bool
    ) -> [MIDIStandard: Int] {
        var scores = emptyScores()
        scores[.mt32] = evidence.mt32Count * 100
        scores[.xg] = evidence.xgCount * 80 + min(evidence.xgBanks.count, 2) * 40
        scores[.gs] =
            evidence.gsCount * 80 + (evidence.cc0Channels.count >= 3 ? 30 : 0)
            + (evidence.gsDrumNRPN ? 30 : 0) + (evidence.gsDisplay ? 60 : 0)
            - (evidence.gsExit ? 30 : 0)
        scores[.gm2] = evidence.gm2Bank ? 50 : 0
        let hasOther = scores.values.contains(where: { $0 > 0 }) || !evidence.resets.isEmpty
        if !hasOther, evidence.hasNotes {
            let simpleLayout = evidence.noteChannels.allSatisfy({ $0 >= 1 && $0 <= 9 })
            if mt32Named, simpleLayout {
                // Existing named-file heuristic, kept at its original weight.
                scores[.mt32] = 10
            } else if mt32Fingerprint(evidence, fmText: fmText) {
                // §7.1: M1+M2 with a role or high-bank program hit. The
                // thresholds below are tuned on the collection so GM files
                // with an MT-32-derived channel layout stay under 0.5%.
                scores[.mt32] = 40
            }
        }
        return scores
    }

    /// No-SysEx MT-32 fingerprint (§4.3 + §7.1), tuned against the library:
    /// M1 channel layout, M2 controller cleanliness, plus either
    ///   (a) CC111 files: any MT-32 high-bank program (112–127), M5 bass or
    ///       M7 pad role, with no GM drum-kit program and no GM drum map; or
    ///   (b) CC10-only files: at least 200 notes on high-bank programs.
    /// Five melodic channels are required because 2–4 channel fragments are
    /// indistinguishable from GM conversions (§7.5).
    func mt32Fingerprint(_ evidence: PortEvidence, fmText: Bool) -> Bool {
        guard !fmText, !evidence.hasBankSelect, !evidence.hasGMController,
            !evidence.hasRPN, !evidence.hasNRPN
        else { return false }
        let melodic = evidence.noteChannels.filter { (1...8).contains($0) }
        guard melodic.count >= 5,
            evidence.noteChannels.allSatisfy({ (1...9).contains($0) })
        else { return false }
        if evidence.channels[9]?.programs.isEmpty == false {
            // A program change on the rhythm channel is a GM drum-kit habit.
            return false
        }
        let highBankNotes = highBankNoteCount(evidence)
        if evidence.hasCC111, !drumLooksGMEvidence(evidence),
            highBankNotes > 0 || hasBassRole(evidence) || hasPadRole(evidence)
        {
            return true
        }
        if evidence.hasCC10, !evidence.hasCC111, highBankNotes >= 200 {
            return true
        }
        return false
    }

    func highBankNoteCount(_ evidence: PortEvidence) -> Int {
        var best = 0
        for (channel, stats) in evidence.channels where (1...8).contains(channel) {
            guard !stats.programs.isDisjoint(with: 112...127) else { continue }
            best = max(best, stats.noteCount)
        }
        return best
    }

    func drumLooksGMEvidence(_ evidence: PortEvidence) -> Bool {
        guard let stats = evidence.channels[9] else { return false }
        return drumLooksGM(stats)
    }

    func drumLooksGM(_ stats: ChannelStats) -> Bool {
        guard stats.noteCount >= 8 else { return false }
        let inMap = (35...81).reduce(0) { $0 + Int(stats.pitches[$1]) }
        return inMap * 10 >= stats.noteCount * 8
    }

    func hasBassRole(_ evidence: PortEvidence) -> Bool {
        for (channel, stats) in evidence.channels where (1...8).contains(channel) {
            guard stats.maxPoly <= 2,
                !stats.programs.isDisjoint(with: 64...71),
                medianPitch(stats) < 48
            else { continue }
            return true
        }
        return false
    }

    func hasPadRole(_ evidence: PortEvidence) -> Bool {
        for (channel, stats) in evidence.channels where (1...8).contains(channel) {
            guard stats.noteCount >= 4,
                !stats.programs.isDisjoint(with: 48...58),
                stats.longNotes * 2 >= stats.noteCount
            else { continue }
            return true
        }
        return false
    }

    func medianPitch(_ stats: ChannelStats) -> Int {
        var total = 0
        for count in stats.pitches { total += Int(count) }
        guard total > 0 else { return 0 }
        let target = (total + 1) / 2
        var seen = 0
        for (pitch, count) in stats.pitches.enumerated() {
            seen += Int(count)
            if seen >= target { return pitch }
        }
        return 127
    }

    func rule2Winner(_ scores: [MIDIStandard: Int]) -> MIDIStandard {
        let ranked: [MIDIStandard] = [.mt32, .xg, .gs, .gm2]
        if let best = ranked.max(by: { scores[$0, default: 0] < scores[$1, default: 0] }),
            (scores[best] ?? 0) > 0
        {
            return best
        }
        return .gm1
    }

    /// §5.4 conflicts on top of "last reset wins":
    /// - GS + XG with CC32 1–4 (B2) → GS.
    /// - MT-32 system/display write only + GS reset + ch1 melody → GS
    ///   (MT32_INIT_ONLY); custom timbre / patch uploads keep MT-32.
    func resolvedReset(
        _ qualifying: [(position: Position, standard: MIDIStandard)],
        hasB2: Bool, hasMT32Custom: Bool, hasCh1Notes: Bool,
        rankOf: ((position: Position, standard: MIDIStandard)) -> Int
    ) -> MIDIStandard? {
        guard let last = qualifying.max(by: { rankOf($0) < rankOf($1) }) else {
            return nil
        }
        let standards = Set(qualifying.map(\.standard))
        if last.standard == .mt32, standards.contains(.gs), !hasMT32Custom,
            hasCh1Notes
        {
            if let gs = qualifying.filter({ $0.standard == .gs })
                .max(by: { rankOf($0) < rankOf($1) })
            {
                return gs.standard
            }
        }
        if last.standard == .xg, standards.contains(.gs), hasB2 {
            if let gs = qualifying.filter({ $0.standard == .gs })
                .max(by: { rankOf($0) < rankOf($1) })
            {
                return gs.standard
            }
        }
        return last.standard
    }

    /// Merge-order ranks for one segment: replays the §6.2 head walk (shared
    /// `MergeOrder` rule with PortRouting) recording each reset's emission rank and
    /// each port's first velocity>0 note rank. Early-exits once all are
    /// known (no output array is ever materialized).
    func mergeRanks(
        tracks: [(global: Int, track: ParsedMIDIFile.Track)],
        ports: [UInt8: PortEvidence],
        arena: PayloadArena,
        budget: inout MemoryBudget
    ) throws -> (reset: [TrackSeq: Int], note: [UInt8: Int]) {
        var resetKeys = Set<TrackSeq>()
        for evidence in ports.values {
            for reset in evidence.resets {
                resetKeys.insert(TrackSeq(track: reset.position.track, seq: reset.position.seq))
            }
        }
        try budget.reserve(
            tracks.count * 8 + (resetKeys.count + ports.count) * 32,
            context: "prescan merge walk"
        )
        let raws = tracks.map(\.track)
        var cursors = [Int](repeating: 0, count: tracks.count)
        var resetRank: [TrackSeq: Int] = [:]
        var noteRank: [UInt8: Int] = [:]
        var pendingNotes = Set(ports.compactMap { $0.value.hasNotes ? $0.key : nil })
        var pending = resetKeys.count + pendingNotes.count
        var rank = 0
        while pending > 0,
            let head = MergeOrder.nextHead(tracks: raws, cursors: cursors, arena: arena)
        {
            let event = raws[head.track].events[cursors[head.track]]
            let key = TrackSeq(track: tracks[head.track].global, seq: cursors[head.track])
            if resetKeys.contains(key), resetRank[key] == nil {
                resetRank[key] = rank
                pending -= 1
            }
            if event.kind == .noteOn, event.data2 > 0, noteRank[event.port] == nil {
                noteRank[event.port] = rank
                if pendingNotes.remove(event.port) != nil {
                    pending -= 1
                }
            }
            cursors[head.track] += 1
            rank += 1
        }
        return (resetRank, noteRank)
    }

    func accumulate(
        _ event: RawMIDIEvent, tick: UInt32, track: Int, seq: Int,
        arena: PayloadArena, beatTicks: UInt32, evidence: PortEvidence,
        budget: inout MemoryBudget
    ) throws {
        let position: Position = (tick, track, seq)
        switch event.kind {
        case .noteOn where event.data2 > 0:
            evidence.hasNotes = true
            evidence.noteChannels.insert(event.channel)
            let stats = try channelStats(event.channel, evidence, budget: &budget)
            stats.noteCount += 1
            stats.pitches[Int(event.data1)] += 1
            stats.active += 1
            stats.maxPoly = max(stats.maxPoly, stats.active)
            if stats.starts[event.data1] == nil {
                stats.starts[event.data1] = tick
            }
        case .noteOff:
            guard let stats = evidence.channels[event.channel] else { break }
            stats.active = max(0, stats.active - 1)
            if let start = stats.starts.removeValue(forKey: event.data1),
                tick >= start, tick - start >= beatTicks / 2
            {
                stats.longNotes += 1
            }
        case .programChange:
            let stats = try channelStats(event.channel, evidence, budget: &budget)
            stats.programs.insert(event.data1)
        case .controlChange:
            switch event.data1 {
            case 0:
                evidence.hasBankSelect = true
                if event.data2 != 0 {
                    evidence.cc0Channels.insert(event.channel)
                }
                if event.data2 == 64 || event.data2 == 126 || event.data2 == 127 {
                    evidence.xgBanks.insert(event.data2)
                }
                if event.data2 == 120 || event.data2 == 121 {
                    evidence.gm2Bank = true
                }
            case 32:
                evidence.hasBankSelect = true
                evidence.cc32Values.insert(event.data2)
            case 10:
                evidence.hasCC10 = true
            case 111:
                evidence.hasCC111 = true
            case 91, 93, 94:
                evidence.hasGMController = true
            case 100, 101:
                evidence.hasRPN = true
            case 98, 99:
                evidence.hasNRPN = true
                // Drum-key tweaks (pitch coarse/fine, level, pan): a GS
                // feature (XG reuses it; real XG files carry stronger proof).
                if event.data1 == 99, event.channel == 9,
                    [0x18, 0x19, 0x1A, 0x1C].contains(event.data2)
                {
                    evidence.gsDrumNRPN = true
                }
            default:
                break
            }
        case .sysEx:
            guard let slice = event.payloadSlice else { return }
            let bytes = arena[slice]
            if Self.isSC55Display(bytes) {
                evidence.gsDisplay = true
            } else if let marker = ResetMarker.classify(bytes) {
                evidence.resets.append((position, marker.standard))
                if marker == .gsExit { evidence.gsExit = true }  // §3.3: GS score −30.
                if marker == .mt32 {
                    evidence.mt32Count += 1
                    if bytes.count > 5,
                        [0x04, 0x05, 0x08].contains(bytes[bytes.startIndex + 5])
                    {
                        evidence.mt32Custom = true
                    }
                }
            } else if ResetMarker.isGSSysEx(bytes) {
                evidence.gsCount += 1
            } else if ResetMarker.isXGSysEx(bytes) {
                evidence.xgCount += 1
            }
        default:
            break
        }
    }

    func channelStats(
        _ channel: UInt8, _ evidence: PortEvidence, budget: inout MemoryBudget
    ) throws -> ChannelStats {
        if let stats = evidence.channels[channel] { return stats }
        try budget.reserve(512, context: "prescan channel stats")
        let stats = ChannelStats()
        evidence.channels[channel] = stats
        return stats
    }

    /// §3.3 SC-55 display: F0 41 dev 45 12 10 00/01 …
    static func isSC55Display(_ message: ArraySlice<UInt8>) -> Bool {
        message.count >= 8 && message[message.startIndex] == 0xF0
            && message[message.startIndex + 1] == 0x41
            && message[message.startIndex + 3] == 0x45
            && message[message.startIndex + 4] == 0x12
            && message[message.startIndex + 5] == 0x10
            && (message[message.startIndex + 6] == 0x00
                || message[message.startIndex + 6] == 0x01)
    }

    func note(
        _ code: DiagnosticCode, _ segment: Int, _ port: UInt8?,
        _ message: String, diagnostics: inout [Diagnostic], budget: inout MemoryBudget
    ) throws {
        try budget.reserve(128, context: "diagnostic")
        let whereText = port.map { "seg \(segment) port \($0)" } ?? "seg \(segment)"
        diagnostics.append(
            Diagnostic(
                severity: code == .standardConflict ? .warning : .info, code: code,
                location: nil, message: "\(whereText): \(message)"
            )
        )
    }

    func info(
        _ segment: Int, _ port: UInt8, _ standard: MIDIStandard,
        _ scores: [MIDIStandard: Int], _ source: String,
        diagnostics: inout [Diagnostic], budget: inout MemoryBudget
    ) throws {
        let order = MIDIStandard.priorityOrder
        let scoreText =
            order.map { "\($0.rawValue)=\(scores[$0, default: 0])" }
            .joined(separator: " ")
        try note(
            .prescanVerdict, segment, port,
            "\(standard) (\(source); \(scoreText))",
            diagnostics: &diagnostics, budget: &budget
        )
    }
}
