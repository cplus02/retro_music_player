// SPDX-License-Identifier: GPL-3.0-or-later
// E13: offline export clock (zero latency, same window contract).

import MidiCompat
import Synchronization

/// Monotonic output-frame counter for offline export. Identical mechanics to
/// `AudioRenderClock` with zero latency; export determinism comes from the
/// caller driving fixed windows, not from the clock itself.
public final class OfflineClock: PlaybackClock, Sendable {
    public let sampleRate: Double
    private let cursor: Mutex<Int64>

    public init(sampleRate: Double) {
        self.sampleRate = sampleRate
        self.cursor = Mutex(0)
    }

    public var outputLatencySeconds: Double { 0 }

    public func nextWindow(frameCount: Int) -> Range<Int64> {
        precondition(frameCount >= 0, "frameCount must be non-negative")
        return cursor.withLock {
            let start = $0
            $0 += Int64(frameCount)
            return start..<(start + Int64(frameCount))
        }
    }
}
