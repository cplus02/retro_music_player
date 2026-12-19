// SPDX-License-Identifier: GPL-3.0-or-later
// real-time render clock (§7.2 item 4 clock contract).

import MidiCompat
import Synchronization

/// Monotonic output-frame counter for live rendering. Lock-free atomics:
/// the cursor fetch-add runs on the RT thread once per block (no mutex),
/// latency is written rarely from control side.
public final class AudioRenderClock: PlaybackClock, Sendable {
    public let sampleRate: Double
    private let latencyMicros = Atomic<Int64>(0)
    private let cursor = Atomic<Int64>(0)

    public init(sampleRate: Double, outputLatencySeconds: Double = 0) {
        self.sampleRate = sampleRate
        self.latencyMicros.store(
            Int64(outputLatencySeconds * 1_000_000), ordering: .relaxed)
    }

    public var outputLatencySeconds: Double {
        Double(latencyMicros.load(ordering: .relaxed)) / 1_000_000
    }

    public func setOutputLatency(seconds: Double) {
        latencyMicros.store(Int64(seconds * 1_000_000), ordering: .relaxed)
    }

    public func nextWindow(frameCount: Int) -> Range<Int64> {
        precondition(frameCount >= 0, "frameCount must be non-negative")
        let start = cursor.wrappingAdd(Int64(frameCount), ordering: .relaxed).oldValue
        return start..<(start + Int64(frameCount))
    }
}
