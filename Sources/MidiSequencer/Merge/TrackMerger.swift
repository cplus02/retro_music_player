// SPDX-License-Identifier: GPL-3.0-or-later
// deterministic cross-track merge (ENGINE_SPEC §6.2).

import MidiEngineCore

/// One merged event: the event, its position in the merged track list, and
/// the §6.2 priority it merged under (the scan reuses it, no reclassification).
public struct MergedEvent: Sendable, Equatable {
    public var event: RawMIDIEvent
    public var track: Int
    public var priority: UInt8

    public init(event: RawMIDIEvent, track: Int, priority: UInt8) {
        self.event = event
        self.track = track
        self.priority = priority
    }
}

/// K-way merge comparing head events only (in-track order is never disturbed).
/// Zero-velocity Note Ons are normalized to Note Off kind on output.
public struct TrackMerger: Sendable {
    public init() {}

    /// Merges track event lists into one tick-ordered stream. `track` in the
    /// output is the position in `tracks` (file track for whole-file merges;
    /// ActiveNoteTracker maps segment-relative positions back for Type 2 diagnostics).
    /// Reserves the merged array up front (output count == input count, so
    /// the bound is exact); over-budget inputs throw before merging.
    public func merge(
        tracks: [ParsedMIDIFile.Track], arena: PayloadArena, budget: inout MemoryBudget
    ) throws -> [MergedEvent] {
        let total = tracks.reduce(0) { $0 + $1.events.count }
        let (need, overflow) = total.multipliedReportingOverflow(
            by: MemoryLayout<MergedEvent>.stride
        )
        guard !overflow else {
            throw EngineError.limitExceeded("merged events: count overflows")
        }
        try budget.reserve(need, context: "merged events")
        var cursors = [Int](repeating: 0, count: tracks.count)
        var out: [MergedEvent] = []
        out.reserveCapacity(total)
        while let head = MergeOrder.nextHead(tracks: tracks, cursors: cursors, arena: arena) {
            let event = tracks[head.track].events[cursors[head.track]]
            out.append(
                MergedEvent(
                    event: Self.normalized(event), track: head.track, priority: head.priority))
            cursors[head.track] += 1
        }
        return out
    }

    /// §6.2 priorities 0-5 (single source: `MergeOrder.priority` — SMFParser
    /// prescan shares it, so verdicts describe the order played here).
    public static func priority(_ event: RawMIDIEvent, arena: PayloadArena) -> UInt8 {
        MergeOrder.priority(event, arena: arena)
    }

    private static func normalized(_ event: RawMIDIEvent) -> RawMIDIEvent {
        guard event.kind == .noteOn, event.data2 == 0 else { return event }
        return RawMIDIEvent(
            tick: event.tick, kind: .noteOff, channel: event.channel, port: event.port,
            data1: event.data1, data2: event.data2, payload: event.payload
        )
    }
}
