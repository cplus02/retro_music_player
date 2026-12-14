// SPDX-License-Identifier: GPL-3.0-or-later
// Shared 30 Hz display clock. Any running TimelineView makes AppKit lay out
// the whole window at display refresh rate (about 200 passes/s on a 100 Hz
// panel) whatever its minimumInterval, so per-frame views use DisplayTimeline
// instead. The PlayerViewModel's tick runs first and applies the coalesced
// engine streams (position, telemetry, spectrum frame); `now` advances after
// it, so every change of one frame lands in a single layout pass.

import Foundation
import SwiftUI

@MainActor
@Observable
final class DisplayClock {
    static let shared = DisplayClock()
    /// Frame interval of every clocked view (score, dot matrix, marquee).
    nonisolated static let interval = 1.0 / 30

    /// Wall-clock time of the latest tick (DisplayTimeline's subscription).
    private(set) var now = Date()

    @ObservationIgnored private var timer: Timer?
    @ObservationIgnored private var onTick: (() -> Void)?

    var isRunning: Bool { timer != nil }

    /// Starts ticking; `onTick` runs before `now` advances on every frame.
    func start(onTick: @escaping () -> Void) {
        self.onTick = onTick
        guard timer == nil else { return }
        let timer = Timer(timeInterval: Self.interval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        timer.tolerance = 0
        // Common modes: keeps ticking while a menu or a slider drag is tracking.
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        onTick = nil
    }

    private func tick() {
        onTick?()
        now = Date()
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
        // Reading `now` subscribes this subtree to the tick; the content gets
        // the wall clock so a redraw between ticks never steps backwards.
        let _ = paused ? nil : DisplayClock.shared.now
        content(Date())
    }
}
