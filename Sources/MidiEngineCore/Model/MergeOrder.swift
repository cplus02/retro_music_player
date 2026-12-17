// SPDX-License-Identifier: GPL-3.0-or-later
// §6.2 head-selection, single source for PortRouting merge + SMFParser prescan order.
//
// TrackMerger (MidiSequencer) and PreScanner (this module) must agree on
// cross-track event order, or prescan verdicts describe a song the player
// never plays (same-tick NoteOn/blocked-Reset misjudged XG). Both call
// into this helper, so the rule cannot drift: min tick, then priority,
// then smallest track — comparing head events only.

/// K-way merge head rule (ENGINE_SPEC §6.2).
public enum MergeOrder: Sendable {
    /// §6.2 priorities 0-5. SysEx resets/mode switches (shared
    /// `ResetMarker`, MT-32 positional markers excluded) outrank everything
    /// with meta events.
    public static func priority(_ event: RawMIDIEvent, arena: PayloadArena) -> UInt8 {
        switch event.kind {
        case .meta:
            return 0
        case .sysEx:
            if let slice = event.payloadSlice,
                let marker = ResetMarker.classify(arena[slice]), marker != .mt32
            {
                return 0
            }
            return 3
        case .controlChange:
            return event.data1 == 0 || event.data1 == 32 ? 1 : 3
        case .programChange:
            return 2
        case .pitchBend, .channelPressure, .polyPressure, .escape:
            return 3
        case .noteOff:
            return 4
        case .noteOn:
            return event.data2 == 0 ? 4 : 5
        }
    }

    /// Next head to emit: min tick, then min priority, then smallest track.
    /// `cursors[i]` is the next unemitted index of `tracks[i]`. Returns the
    /// winning track plus its head priority, or nil when all are exhausted.
    public static func nextHead(
        tracks: [ParsedMIDIFile.Track], cursors: [Int], arena: PayloadArena
    ) -> (track: Int, priority: UInt8)? {
        var bestTrack: Int? = nil
        var bestTick = UInt32.max
        var bestPriority: UInt8 = .max
        for (index, track) in tracks.enumerated() {
            let cursor = cursors[index]
            guard cursor < track.events.count else { continue }
            let event = track.events[cursor]
            if event.tick < bestTick {
                bestTick = event.tick
                bestTrack = index
                bestPriority = priority(event, arena: arena)
            } else if event.tick == bestTick {
                let candidate = priority(event, arena: arena)
                // Strict less-than: ties keep the smaller track number.
                if candidate < bestPriority {
                    bestPriority = candidate
                    bestTrack = index
                }
            }
        }
        guard let track = bestTrack else { return nil }
        return (track, bestPriority)
    }
}
