// SPDX-License-Identifier: GPL-3.0-or-later
// E02: parser defensive limits (ENGINE_SPEC §4.1 item 8). All injectable.
// Payload byte sizes are governed by `MemoryBudget`, not duplicated here.

/// Tunable parser ceilings.
public struct ParserLimits: Sendable, Equatable {
    /// Max MThd-declared tracks (beyond → `limitExceeded`).
    public var maxTrackCount: Int
    /// Max stored events per file (beyond → `limitExceeded`).
    public var maxTotalEvents: Int
    /// How far to scan for `MThd` (leading-noise allowance).
    public var maxHeaderSearchBytes: Int
    /// Consecutive unparseable bytes tolerated per track before giving up
    /// on the rest of the chunk (`.truncatedTrack`).
    public var maxConsecutiveSkippedBytes: Int

    public init(
        maxTrackCount: Int = 2048,
        maxTotalEvents: Int = 50_000_000,
        maxHeaderSearchBytes: Int = 4096,
        maxConsecutiveSkippedBytes: Int = 16
    ) {
        self.maxTrackCount = maxTrackCount
        self.maxTotalEvents = maxTotalEvents
        self.maxHeaderSearchBytes = maxHeaderSearchBytes
        self.maxConsecutiveSkippedBytes = maxConsecutiveSkippedBytes
    }
}
