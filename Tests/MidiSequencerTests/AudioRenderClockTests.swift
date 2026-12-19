// SPDX-License-Identifier: GPL-3.0-or-later
// AudioRenderClock: lock-free windows stay continuous and non-overlapping.

import Foundation
import MidiSequencer
import Testing

@Test func renderClockWindowsAreContinuous() {
    let clock = AudioRenderClock(sampleRate: 48_000)
    #expect(clock.nextWindow(frameCount: 512) == 0..<512)
    #expect(clock.nextWindow(frameCount: 256) == 512..<768)
    #expect(clock.nextWindow(frameCount: 0) == 768..<768)
    #expect(clock.nextWindow(frameCount: 512) == 768..<1280)
}

@Test func renderClockLatencyRoundTrips() {
    let clock = AudioRenderClock(sampleRate: 48_000, outputLatencySeconds: 0.005)
    #expect(clock.outputLatencySeconds == 0.005)
    clock.setOutputLatency(seconds: 0.0125)
    #expect(clock.outputLatencySeconds == 0.0125)
    clock.setOutputLatency(seconds: 0)
    #expect(clock.outputLatencySeconds == 0)
}

@Test func renderClockConcurrentWindowsPartition() async {
    let clock = AudioRenderClock(sampleRate: 48_000)
    let threadCount = 8
    let callsPerThread = 500
    let frameCount = 64
    await withTaskGroup(of: [Range<Int64>].self) { group in
        for _ in 0..<threadCount {
            group.addTask {
                (0..<callsPerThread).map { _ in clock.nextWindow(frameCount: frameCount) }
            }
        }
        var starts: [Int64] = []
        for await windows in group {
            starts += windows.map(\.lowerBound)
        }
        let total = Int64(threadCount * callsPerThread * frameCount)
        #expect(Set(starts).count == threadCount * callsPerThread)
        #expect(starts.min() == 0)
        #expect((starts.max() ?? 0) + Int64(frameCount) == total)
    }
}
