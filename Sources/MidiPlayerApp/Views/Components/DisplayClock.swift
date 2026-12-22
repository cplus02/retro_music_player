// SPDX-License-Identifier: GPL-3.0-or-later
// Shared 30 Hz display clock, aligned to the screen's own refresh cadence
// via CADisplayLink (macOS 14+; the package targets macOS 27). Any running
// TimelineView makes AppKit lay out the whole window at display refresh
// rate (about 200 passes/s on a 100 Hz panel) whatever its minimumInterval,
// so per-frame views use DisplayTimeline instead — driven from here at a
// fixed 30 fps: the divider below fires roughly every other vsync on a
// 60 Hz panel (accumulated-time rule on other rates), and each frame is
// timestamped with the link's targetTimestamp, the moment the frame lands
// on screen. The PlayerViewModel's tick runs first and applies the
// coalesced engine streams (position, telemetry, spectrum frame); `now`
// advances after it, so every change of one frame lands in a single layout
// pass. Windows attach themselves (WindowVisibilityReporter) so the link
// follows the window across screens; with none attached the main screen's
// link drives, and with no screen at all (headless tests) a 30 Hz Timer
// keeps the old behavior.

import AppKit
import Foundation
import QuartzCore
import SwiftUI

/// Decides which vsync callbacks become 30 fps frames. Pure and testable:
/// feed it `CADisplayLink.targetTimestamp` values (presentation times).
/// Fires at the first callback at or after each due time and re-anchors to
/// the frame grid, skipping missed slots instead of bursting after a gap
/// (sleep, occlusion, screen switch); on a refresh rate that does not
/// divide 30 evenly the hold alternates between the two nearest refresh
/// counts, which is the closest a vsync-locked 30 fps can get.
struct DisplayFrameDivider {
    var interval: CFTimeInterval = 1.0 / 30
    /// Tolerance below the due time, far under one refresh period.
    private let epsilon: CFTimeInterval = 0.001
    private var nextDue: CFTimeInterval?

    mutating func reset() {
        nextDue = nil
    }

    mutating func shouldFire(targetTimestamp ts: CFTimeInterval) -> Bool {
        guard let due = nextDue else {
            nextDue = ts + interval
            return true
        }
        if ts < due - interval {
            // Time jumped backwards across a discontinuity (screen
            // switch): rebase instead of waiting out the old grid.
            nextDue = ts + interval
            return true
        }
        if ts < due - epsilon {
            return false
        }
        let late = ts - due
        let steps = 1 + Int(late / interval)
        nextDue = due + Double(steps) * interval
        return true
    }
}

@MainActor
@Observable
final class DisplayClock {
    static let shared = DisplayClock()
    /// Frame interval of every clocked view (score, dot matrix, marquee).
    nonisolated static let interval = 1.0 / 30

    /// Presentation time of the latest tick (DisplayTimeline's subscription).
    private(set) var now = Date()
    /// Same presentation instant as `now`, in Core Animation's monotonic time domain.
    @ObservationIgnored private(set) var frameTarget = CACurrentMediaTime()

    /// Presentation time of the tick currently being delivered, set before
    /// observers run and cleared after; nil outside a tick. The view model
    /// reads it so interpolation targets the moment the frame is shown,
    /// not the moment the callback happened to run.
    @ObservationIgnored private(set) var currentFrameDate: Date?

    @ObservationIgnored private var observers: [UUID: () -> Void] = [:]
    @ObservationIgnored private var timer: Timer?
    @ObservationIgnored private var displayLink: CADisplayLink?
    @ObservationIgnored private var linkTarget: DisplayLinkTarget?
    @ObservationIgnored private var divider = DisplayFrameDivider()
    @ObservationIgnored private var attachedWindows: [WeakWindow] = []
    @ObservationIgnored private var screenObserver: NSObjectProtocol?
    /// Identity of the current link source, to detect screen switches.
    @ObservationIgnored private weak var sourceWindow: NSWindow?
    @ObservationIgnored private var sourceIsWindow = false
    /// Eligibility check for a window to drive the display link (visible,
    /// unoccluded, and placed on a screen). Overridable in tests.
    @ObservationIgnored var windowEligibility: @MainActor (NSWindow) -> Bool = DisplayClock.defaultWindowEligibility
    /// Count of driver starts (used by tests to ensure no redundant restarts).
    @ObservationIgnored private(set) var driverStartCount = 0

    var isRunning: Bool { displayLink != nil || timer != nil }
    var currentSourceWindow: NSWindow? { sourceWindow }

    private static func defaultWindowEligibility(_ window: NSWindow) -> Bool {
        window.isVisible && window.occlusionState.contains(.visible) && window.screen != nil
    }

    /// Registers a tick observer (runs before `now` advances) and returns
    /// a token for `stop(observer:)`. Multiple observers may register —
    /// a second start never replaces the first.
    @discardableResult
    func start(onTick: @escaping () -> Void) -> UUID {
        let id = UUID()
        observers[id] = onTick
        if observers.count == 1 {
            startDriver()
        }
        return id
    }

    /// Removes one observer; the driver stops when the last one leaves.
    func stop(observer id: UUID) {
        observers[id] = nil
        if observers.isEmpty {
            stopDriver()
        }
    }

    /// A window offers itself as the display-link source so ticks follow
    /// the refresh cadence of the screen the window is currently on
    /// (the link tracks moves between screens automatically). Called from
    /// WindowVisibilityReporter on the main thread.
    func attach(window: NSWindow) {
        attachedWindows = attachedWindows.filter { $0.value != nil }
        if !attachedWindows.contains(where: { $0.value === window }) {
            attachedWindows.append(WeakWindow(value: window))
        }
        if isRunning {
            refreshDriverSource()
        }
    }

    func detach(window: NSWindow) {
        attachedWindows.removeAll { $0.value == nil || $0.value === window }
        if isRunning {
            refreshDriverSource()
        }
    }

    private struct WeakWindow {
        weak var value: NSWindow?
    }

    // MARK: - Driver (display link, Timer fallback)

    private func preferredWindow() -> NSWindow? {
        attachedWindows = attachedWindows.filter { $0.value != nil }
        if let current = sourceWindow,
            attachedWindows.contains(where: { $0.value === current }),
            windowEligibility(current)
        {
            return current
        }
        return attachedWindows.first(where: { entry in
            guard let window = entry.value else { return false }
            return windowEligibility(window)
        })?.value
    }

    private func startDriver() {
        driverStartCount += 1
        divider.reset()
        ensureScreenObserver()
        let target = DisplayLinkTarget()
        target.clock = self
        linkTarget = target
        if let window = preferredWindow() {
            let link = window.displayLink(target: target, selector: #selector(DisplayLinkTarget.onDisplayLink))
            link.add(to: .main, forMode: .common)
            displayLink = link
            sourceWindow = window
            sourceIsWindow = true
            return
        }
        if let screen = NSScreen.main {
            let link = screen.displayLink(target: target, selector: #selector(DisplayLinkTarget.onDisplayLink))
            link.add(to: .main, forMode: .common)
            displayLink = link
            sourceWindow = nil
            sourceIsWindow = false
            return
        }
        // No screen (headless test runners): the pre-link behavior.
        let timer = Timer(timeInterval: Self.interval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick(frameDate: Date()) }
        }
        timer.tolerance = 0
        // Common modes: keeps ticking while a menu or a slider drag is tracking.
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    private func stopDriver() {
        displayLink?.invalidate()
        displayLink = nil
        linkTarget = nil
        timer?.invalidate()
        timer = nil
        sourceWindow = nil
        sourceIsWindow = false
        divider.reset()
    }

    /// Re-picks the link source after attach/detach or window visibility
    /// changes (such as `orderOut` / occlusion / screen placement); a no-op
    /// when the preferred window (or fallback) is unchanged. A window's own
    /// link already follows it across screens, so moves need no restart.
    func refreshDriverSource() {
        guard isRunning else { return }
        let preferred = preferredWindow()
        let unchanged = (preferred != nil && sourceIsWindow && preferred === sourceWindow)
            || (preferred == nil && !sourceIsWindow
                && (displayLink != nil || (NSScreen.main == nil && timer != nil)))
        guard !unchanged else { return }
        stopDriver()
        startDriver()
    }

    private func ensureScreenObserver() {
        guard screenObserver == nil else { return }
        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil, queue: .main
        ) { [weak self] _ in
            // Delivered on the main queue, like the link callbacks.
            MainActor.assumeIsolated { self?.restartIfRunning() }
        }
    }

    private func restartIfRunning() {
        guard isRunning else { return }
        stopDriver()
        startDriver()
    }

    // MARK: - Tick delivery

    /// vsync callback entry (main thread: the link lives on RunLoop.main).
    func handleDisplayLink(targetTimestamp: CFTimeInterval, callbackMachTime: CFTimeInterval) {
        guard divider.shouldFire(targetTimestamp: targetTimestamp) else { return }
        let frameDate = Date().addingTimeInterval(targetTimestamp - callbackMachTime)
        tick(frameDate: frameDate, target: targetTimestamp)
    }

    private func tick(frameDate: Date, target: CFTimeInterval = CACurrentMediaTime()) {
        frameTarget = target
        currentFrameDate = frameDate
        for observer in observers.values { observer() }
        currentFrameDate = nil
        now = frameDate
    }
}

/// CADisplayLink target. NSObject because the link dispatches by selector;
/// the link is added to RunLoop.main in .common mode only, so callbacks
/// arrive on the main thread and `assumeIsolated` is sound here.
final class DisplayLinkTarget: NSObject {
    weak var clock: DisplayClock?

    @objc func onDisplayLink(_ link: CADisplayLink) {
        // Read both clocks before crossing to the main actor so the
        // presentation-time conversion uses one consistent instant.
        let target = link.targetTimestamp
        let callbackMachTime = CACurrentMediaTime()
        let clock = clock
        MainActor.assumeIsolated {
            clock?.handleDisplayLink(
                targetTimestamp: target, callbackMachTime: callbackMachTime)
        }
    }
}

/// TimelineView replacement driven by the shared DisplayClock. While paused
/// it does not subscribe to the clock, so the subtree stays still.
struct DisplayTimeline<Content: View>: View {
    let paused: Bool
    let content: (Date) -> Content

    init(paused: Bool, @ViewBuilder content: @escaping (Date) -> Content) {
        self.paused = paused
        self.content = content
    }

    var body: some View {
        // Reading `now` subscribes this subtree to the tick; the content
        // receives that tick's presentation time (while paused, a fresh
        // wall clock — nothing subscribes, so redraws never step back).
        let frameDate = paused ? nil : DisplayClock.shared.now
        content(frameDate ?? Date())
    }
}
