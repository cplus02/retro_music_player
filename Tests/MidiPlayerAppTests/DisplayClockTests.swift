// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import Testing

@testable import MidiPlayerAppKit

@Suite @MainActor struct DisplayClockTests {
    /// Every registered observer ticks; removing one leaves the others
    /// running, and the timer stops when the last one leaves.
    @Test func multipleObserversTickIndependently() {
        let clock = DisplayClock()
        final class Box { var ticks = 0 }
        let a = Box()
        let b = Box()
        let tokenA = clock.start { a.ticks += 1 }
        let tokenB = clock.start { b.ticks += 1 }
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.15))
        #expect(a.ticks >= 2)
        #expect(b.ticks >= 2)
        clock.stop(observer: tokenA)
        let aFrozen = a.ticks
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.15))
        #expect(a.ticks == aFrozen)
        #expect(clock.isRunning)
        clock.stop(observer: tokenB)
        #expect(!clock.isRunning)
    }

    /// Feeds synthetic vsync timestamps at `rate` Hz and returns the indices
    /// of the callbacks the divider turned into 30 fps frames.
    private func firedIndices(rate: Double, count: Int) -> [Int] {
        var divider = DisplayFrameDivider()
        var fired: [Int] = []
        for i in 0..<count {
            if divider.shouldFire(targetTimestamp: Double(i) / rate) {
                fired.append(i)
            }
        }
        return fired
    }

    @Test func dividerFiresEverySecondRefreshAt60Hz() {
        #expect(firedIndices(rate: 60, count: 120) == stride(from: 0, to: 120, by: 2).map { $0 })
    }

    @Test func dividerFiresEveryFourthRefreshAt120Hz() {
        #expect(firedIndices(rate: 120, count: 240) == stride(from: 0, to: 240, by: 4).map { $0 })
    }

    @Test func dividerFiresEveryRefreshAt30Hz() {
        #expect(firedIndices(rate: 30, count: 30) == Array(0..<30))
    }

    @Test func dividerAverages30FpsAt50Hz() {
        // 50 Hz does not divide 30 evenly: holds alternate between 1 and 2
        // refreshes, averaging the 1/30 interval without drifting.
        let fired = firedIndices(rate: 50, count: 150)  // 3 s → ~90 frames
        #expect(fired.count == 90 || fired.count == 91)
        for (a, b) in zip(fired, fired.dropFirst()) {
            #expect(b - a == 1 || b - a == 2)
        }
    }

    @Test func dividerHoldsFourOrFiveRefreshesAt144Hz() {
        let fired = firedIndices(rate: 144, count: 432)  // 3 s → ~90 frames
        #expect(fired.count == 90 || fired.count == 91)
        for (a, b) in zip(fired, fired.dropFirst()) {
            #expect(b - a == 4 || b - a == 5)
        }
    }

    @Test func dividerRebasesAfterSleepGapWithoutBursting() {
        var divider = DisplayFrameDivider()
        var fired: [Int] = []
        // 1 s at 60 Hz, then a 5 s sleep, then 1 s more.
        for i in 0..<60 {
            if divider.shouldFire(targetTimestamp: Double(i) / 60) {
                fired.append(i)
            }
        }
        let base = 5.0 + 1.0
        for i in 0..<60 {
            if divider.shouldFire(targetTimestamp: base + Double(i) / 60) {
                fired.append(60 + i)
            }
        }
        // Exactly one fire at the gap, then every second refresh as usual:
        // no catch-up burst right after wake.
        #expect(fired.contains(60))
        #expect(!fired.contains(61))
        #expect(fired.contains(62))
    }

    @Test func dividerRebasesWhenTimeJumpsBackwards() {
        var divider = DisplayFrameDivider()
        for i in 0..<10 { _ = divider.shouldFire(targetTimestamp: Double(i) / 60) }
        // Screen switch discontinuity: the next callback fires at once and
        // the every-second-refresh rhythm resumes from there.
        let jump = divider.shouldFire(targetTimestamp: 0.05)
        let between = divider.shouldFire(targetTimestamp: 0.05 + 1.0 / 60)
        let next = divider.shouldFire(targetTimestamp: 0.05 + 2.0 / 60)
        #expect(jump && !between && next)
    }

    @Test func dividerResetFiresImmediately() {
        var divider = DisplayFrameDivider()
        _ = divider.shouldFire(targetTimestamp: 0)
        let held = divider.shouldFire(targetTimestamp: 1.0 / 60)
        #expect(!held)
        divider.reset()
        let afterReset = divider.shouldFire(targetTimestamp: 2.0 / 60)
        #expect(afterReset)
    }
}
