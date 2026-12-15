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
}
