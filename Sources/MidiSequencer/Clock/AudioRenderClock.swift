// SPDX-License-Identifier: GPL-3.0-or-later
// real-time render clock (§7.2 item 4 clock contract).

import MidiCompat
import Synchronization

/// Monotonic output-frame counter for live rendering. Single driver; a mutex
/// guards the counter (uncontended, once per block — same pattern as KaraokeLyricExtractor).
public final class AudioRenderClock: PlaybackClock, Sendable {
    public let sampleRate: Double
    private let state: Mutex<(latencyMicros: Int64, cursor: Int64)>

    public init(sampleRate: Double, outputLatencySeconds: Double = 0) {
        self.sampleRate = sampleRate
        self.state = Mutex((Int64(outputLatencySeconds * 1_000_000), 0))
    }

    public var outputLatencySeconds: Double {
        Double(state.withLock { $0.latencyMicros }) / 1_000_000
    }

    public func setOutputLatency(seconds: Double) {
        state.withLock { $0.latencyMicros = Int64(seconds * 1_000_000) }
    }

    public func nextWindow(frameCount: Int) -> Range<Int64> {
        precondition(frameCount >= 0, "frameCount must be non-negative")
        return state.withLock {
            let start = $0.cursor
            $0.cursor += Int64(frameCount)
            return start..<(start + Int64(frameCount))
        }
    }
}
