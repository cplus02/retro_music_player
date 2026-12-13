// SPDX-License-Identifier: GPL-3.0-or-later
// E05: pre-scan standard detection per (subsequence, port) (§5.1).
//
// Streaming single pass per segment (no event copying): per-port evidence
// accumulators plus a segment MT-32-name flag. Reset/note ordering replays
// the §6.2 merge exactly (shared `MergeOrder` head rule with E10 — never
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

        public init(standard: MIDIStandard, scores: [MIDIStandard: Int], inherited: Bool) {
            self.standard = standard
            self.scores = scores
            self.inherited = inherited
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

    struct PortEvidence {
        var resets: [(position: Position, standard: MIDIStandard)] = []
        var mt32Count = 0
        var xgCount = 0
        var gsCount = 0
        var xgBanks = Set<UInt8>()
        var cc0Channels = Set<UInt8>()
        var gm2Bank = false
        /// GS/XG drum-key NRPN (CC99 = 18/19/1A/1C) on the drum channel.
        var gsDrumNRPN = false
        var noteChannels = Set<UInt8>()
        var hasNotes = false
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
        for (segmentIndex, indices) in segmentTracks.enumerated() {
            let tracks = indices.map { (global: $0, track: file.tracks[$0]) }
            let named = segmentHasMT32Name(
                tracks: tracks, arena: file.arena, fileName: fileName
            )
            let verdicts = try scanSegment(
                tracks: tracks, arena: file.arena, mt32Named: named,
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
                guard event.kind == .meta, event.data1 == 0x03,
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

    /// Case-insensitive "mt-32" or "mt32" (underscores/dashes both appear in
    /// the wild; digits make false positives negligible).
    static func hasMT32Mark<S: Sequence>(_ bytes: S) -> Bool where S.Element == UInt8 {
        let lowered = bytes.map { b in (b >= 0x41 && b <= 0x5A) ? b + 0x20 : b }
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
        return false
    }

    func scanSegment(
        tracks: [(global: Int, track: ParsedMIDIFile.Track)],
        arena: PayloadArena, mt32Named: Bool, segmentIndex: Int,
        budget: inout MemoryBudget, diagnostics: inout [Diagnostic]
    ) throws -> [UInt8: PreScanResult.PortVerdict] {
        var ports: [UInt8: PortEvidence] = [:]
        for (globalIndex, track) in tracks {
            for (seq, event) in track.events.enumerated() {
                if ports[event.port] == nil {
                    try budget.reserve(256, context: "prescan port state")
                    ports[event.port] = PortEvidence()
                }
                guard var evidence = ports[event.port] else { continue }
                accumulate(
                    event, tick: event.tick, track: globalIndex, seq: seq,
                    arena: arena, evidence: &evidence
                )
                ports[event.port] = evidence
            }
        }
        // Merge-order ranks (shared head rule with E10): every reset and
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
            let scores = score(evidence, mt32Named: mt32Named)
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
        if let last = subQualifying.max(by: { rankOf($0) < rankOf($1) }) {
            subStandard = last.standard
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
            let qualifying = evidence.resets.filter { reset in
                firstRank.map { rankOf(reset) < $0 } ?? true
            }
            let standard: MIDIStandard
            let source: String
            let inherited: Bool
            if let last = qualifying.max(by: { rankOf($0) < rankOf($1) }) {
                standard = last.standard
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
                standard: standard, scores: scores, inherited: inherited
            )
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

    func score(_ evidence: PortEvidence, mt32Named: Bool) -> [MIDIStandard: Int] {
        var scores = emptyScores()
        scores[.mt32] = evidence.mt32Count * 100
        scores[.xg] = evidence.xgCount * 80 + min(evidence.xgBanks.count, 2) * 40
        scores[.gs] =
            evidence.gsCount * 80 + (evidence.cc0Channels.count >= 3 ? 30 : 0)
            + (evidence.gsDrumNRPN ? 30 : 0)
        scores[.gm2] = evidence.gm2Bank ? 50 : 0
        let hasOther = scores.values.contains(where: { $0 > 0 }) || !evidence.resets.isEmpty
        if !hasOther, evidence.hasNotes, mt32Named,
            evidence.noteChannels.allSatisfy({ $0 >= 1 && $0 <= 9 })
        {
            scores[.mt32] = 10
        }
        return scores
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

    /// Merge-order ranks for one segment: replays the §6.2 head walk (shared
    /// `MergeOrder` rule with E10) recording each reset's emission rank and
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
        arena: PayloadArena, evidence: inout PortEvidence
    ) {
        let position: Position = (tick, track, seq)
        switch event.kind {
        case .noteOn where event.data2 > 0:
            evidence.hasNotes = true
            evidence.noteChannels.insert(event.channel)
        case .controlChange where event.data1 == 99 && event.channel == 9:
            // Drum-key tweaks (pitch coarse/fine, level, pan): a GS feature
            // (XG reuses it, but real XG files carry stronger XG evidence).
            if [0x18, 0x19, 0x1A, 0x1C].contains(event.data2) {
                evidence.gsDrumNRPN = true
            }
        case .controlChange where event.data1 == 0:
            if event.data2 != 0 {
                evidence.cc0Channels.insert(event.channel)
            }
            if event.data2 == 64 || event.data2 == 126 || event.data2 == 127 {
                evidence.xgBanks.insert(event.data2)
            }
            if event.data2 == 120 || event.data2 == 121 {
                evidence.gm2Bank = true
            }
        case .sysEx:
            guard let slice = event.payloadSlice else { return }
            let bytes = arena[slice]
            if let marker = ResetMarker.classify(bytes) {
                evidence.resets.append((position, marker.standard))
                if marker == .mt32 {
                    evidence.mt32Count += 1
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
        let order: [MIDIStandard] = [.mt32, .xg, .gs, .gm2, .gm1]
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
