// SPDX-License-Identifier: GPL-3.0-or-later
// UI activity flag: a closed, minimized, fully covered or hidden window stops
// its per-frame views. Default true keeps previews/tests unchanged.

import AppKit
import SwiftUI

private struct MidiUIActiveKey: EnvironmentKey {
    static let defaultValue = true
}

extension EnvironmentValues {
    var midiUIActive: Bool {
        get { self[MidiUIActiveKey.self] }
        set { self[MidiUIActiveKey.self] = newValue }
    }
}

/// Windows whose visibility drives the per-frame work.
enum DisplaySurface: Hashable {
    case main, miniPlayer
}

/// Reports whether the hosting window can be seen: on screen, not closed,
/// not minimized and not fully covered (occlusion). Closing a single
/// `Window` scene only orders it out, so its views would keep animating.
struct WindowVisibilityReporter: NSViewRepresentable {
    let onChange: (Bool) -> Void

    func makeNSView(context: Context) -> ReporterView {
        let view = ReporterView()
        view.onChange = onChange
        return view
    }

    func updateNSView(_ view: ReporterView, context: Context) {
        view.onChange = onChange
    }

    final class ReporterView: NSView {
        var onChange: ((Bool) -> Void)?
        var clock: DisplayClock = .shared
        private weak var observed: NSWindow?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            let center = NotificationCenter.default
            if let old = observed {
                center.removeObserver(self, name: nil, object: old)
                // AppKit calls this on the main thread.
                MainActor.assumeIsolated { clock.detach(window: old) }
            }
            observed = window
            guard let window else {
                onChange?(false)
                return
            }
            // Offer the window as the display clock's vsync source so its
            // ticks follow the screen this window currently sits on. Done
            // before the first visibility report, so the clock never
            // starts against the wrong screen at launch.
            MainActor.assumeIsolated { clock.attach(window: window) }
            center.addObserver(
                self, selector: #selector(stateChanged),
                name: NSWindow.didChangeOcclusionStateNotification, object: window)
            center.addObserver(
                self, selector: #selector(stateChanged),
                name: NSWindow.didMiniaturizeNotification, object: window)
            center.addObserver(
                self, selector: #selector(stateChanged),
                name: NSWindow.didDeminiaturizeNotification, object: window)
            center.addObserver(
                self, selector: #selector(screenChanged),
                name: NSWindow.didChangeScreenNotification, object: window)
            center.addObserver(
                self, selector: #selector(willClose),
                name: NSWindow.willCloseNotification, object: window)
            stateChanged()
        }

        @objc private func stateChanged() {
            guard let window = observed else { return }
            let visible = window.isVisible && window.occlusionState.contains(.visible)
            if visible {
                // Re-attach if a prior willClose() detached this reused
                // SwiftUI Window scene, before onChange possibly starts
                // the display clock.
                MainActor.assumeIsolated { clock.attach(window: window) }
                onChange?(true)
            } else {
                // Report invisibility first so the clock can stop cleanly
                // when no surface remains visible; otherwise migrate the
                // display link off this hidden/occluded window immediately.
                onChange?(false)
                MainActor.assumeIsolated { clock.refreshDriverSource() }
            }
        }

        @objc private func screenChanged() {
            MainActor.assumeIsolated { clock.refreshDriverSource() }
        }

        @objc private func willClose() {
            onChange?(false)
            if let window = observed {
                MainActor.assumeIsolated { clock.detach(window: window) }
            }
        }
    }
}
