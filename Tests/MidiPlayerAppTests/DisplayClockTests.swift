// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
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

    /// Test double that controls visibility and occlusion without ordering a
    /// real window on screen (works identically on desktop and headless CI).
    private final class StubWindow: NSWindow {
        var stubVisible = false
        var stubOccluded = false

        init() {
            super.init(
                contentRect: NSRect(x: 0, y: 0, width: 200, height: 100),
                styleMask: [.titled], backing: .buffered, defer: false)
        }

        override var isVisible: Bool { stubVisible }
        override var occlusionState: NSWindow.OcclusionState {
            (stubVisible && !stubOccluded) ? [.visible] : []
        }
    }

    @Test func refreshDriverSourceMigratesBetweenMainAndMiniWindows() {
        let clock = DisplayClock()
        let main = StubWindow()
        let mini = StubWindow()
        main.stubVisible = true
        mini.stubVisible = false
        clock.windowEligibility = { $0.isVisible && $0.occlusionState.contains(.visible) }

        clock.attach(window: main)
        clock.attach(window: mini)
        let token = clock.start {}
        defer { clock.stop(observer: token) }

        #expect(clock.currentSourceWindow === main)
        #expect(clock.driverStartCount == 1)

        // Both visible briefly during Full -> Mini transition: keep current source without restart.
        mini.stubVisible = true
        clock.refreshDriverSource()
        #expect(clock.currentSourceWindow === main)
        #expect(clock.driverStartCount == 1)

        // Main window ordered out: must migrate immediately to Mini Player.
        main.stubVisible = false
        clock.refreshDriverSource()
        #expect(clock.currentSourceWindow === mini)
        #expect(clock.driverStartCount == 2)

        // Both visible briefly during Mini -> Full transition: keep current source without restart.
        main.stubVisible = true
        clock.refreshDriverSource()
        #expect(clock.currentSourceWindow === mini)
        #expect(clock.driverStartCount == 2)

        // Mini Player ordered out: must migrate back to Main window.
        mini.stubVisible = false
        clock.refreshDriverSource()
        #expect(clock.currentSourceWindow === main)
        #expect(clock.driverStartCount == 3)
    }

    @Test func hiddenOrOccludedWindowNeverPinsDriverSource() {
        let clock = DisplayClock()
        let main = StubWindow()
        main.stubVisible = false
        clock.windowEligibility = { $0.isVisible && $0.occlusionState.contains(.visible) }

        clock.attach(window: main)
        let token = clock.start {}
        defer { clock.stop(observer: token) }

        // Hidden window must not be chosen as source.
        #expect(clock.currentSourceWindow == nil)

        // Becoming visible and unoccluded upgrades to window source.
        main.stubVisible = true
        main.stubOccluded = false
        clock.refreshDriverSource()
        #expect(clock.currentSourceWindow === main)

        // Becoming occluded drops window source instead of pinning to an occluded window.
        main.stubOccluded = true
        clock.refreshDriverSource()
        #expect(clock.currentSourceWindow == nil)
    }

    @Test func windowVisibilityReporterMigratesClockAndReattachesAfterClose() {
        let clock = DisplayClock()
        clock.windowEligibility = { $0.isVisible && $0.occlusionState.contains(.visible) }

        let main = StubWindow()
        let mini = StubWindow()
        main.stubVisible = true
        mini.stubVisible = false

        var mainReports: [Bool] = []
        var miniReports: [Bool] = []

        let mainReporter = WindowVisibilityReporter.ReporterView()
        mainReporter.clock = clock
        mainReporter.onChange = { mainReports.append($0) }
        main.contentView?.addSubview(mainReporter)

        let miniReporter = WindowVisibilityReporter.ReporterView()
        miniReporter.clock = clock
        miniReporter.onChange = { miniReports.append($0) }
        mini.contentView?.addSubview(miniReporter)

        let token = clock.start {}
        defer {
            clock.stop(observer: token)
            mainReporter.removeFromSuperview()
            miniReporter.removeFromSuperview()
        }

        #expect(clock.currentSourceWindow === main)
        #expect(mainReports.last == true)
        #expect(miniReports.last == false)

        // Enter Mini Player: mini becomes visible, main orders out (occlusion notification).
        let center = NotificationCenter.default
        mini.stubVisible = true
        center.post(name: NSWindow.didChangeOcclusionStateNotification, object: mini)
        main.stubVisible = false
        center.post(name: NSWindow.didChangeOcclusionStateNotification, object: main)

        #expect(miniReports.last == true)
        #expect(mainReports.last == false)
        #expect(clock.currentSourceWindow === mini)

        // Close Mini Player (SwiftUI Window scene posts willClose and reuses the same NSWindow).
        mini.stubVisible = false
        center.post(name: NSWindow.willCloseNotification, object: mini)
        #expect(miniReports.last == false)
        #expect(clock.currentSourceWindow == nil)

        // Reopen reused Mini Player window without viewDidMoveToWindow(): must re-attach.
        mini.stubVisible = true
        center.post(name: NSWindow.didChangeOcclusionStateNotification, object: mini)
        #expect(miniReports.last == true)
        #expect(clock.currentSourceWindow === mini)
    }
}
