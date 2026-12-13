// SPDX-License-Identifier: GPL-3.0-or-later
// S04: public playback position (ENGINE_SPEC §2.3: 1.0x original-rate time).

/// Playback position. `songSeconds` is always full-song 1.0x original-rate
/// time; `tempoScale` and lead-trim never change it.
public struct SongPosition: Sendable, Equatable {
    public var segment: Int
    public var tick: Int64
    public var songSeconds: Double

    public init(segment: Int, tick: Int64, songSeconds: Double) {
        self.segment = segment
        self.tick = tick
        self.songSeconds = songSeconds
    }
}
