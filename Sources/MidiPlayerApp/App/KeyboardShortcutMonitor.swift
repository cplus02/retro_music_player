// SPDX-License-Identifier: GPL-3.0-or-later
// Thin AppKit key monitor for unmodified playback keys (Space / Return /
// arrows). Installed once at app launch from the main window's onAppear
// (never in unit-test hosts). Each key-down is reduced to the pure
// policy inputs; a claimed action is dispatched and the event consumed
// (nil), so lists never beep or double-trigger. Text editing, sheets,
// modals and non-playback windows always pass through untouched.

import AppKit
import MidiPlayerAppKit

@MainActor
enum KeyboardShortcutMonitor {
    private static var monitor: Any?
    private static var editingObservers: [NSObjectProtocol] = []
    private static weak var viewModel: PlayerViewModel?
    private static weak var actions: AppCommandActions?

    /// Installs the local monitor + text-editing observers exactly once.
    static func install(viewModel: PlayerViewModel, actions: AppCommandActions) {
        self.viewModel = viewModel
        self.actions = actions
        AppCommandActionsHolder.shared = actions
        updateEditingFlag()
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            handle(event)
        }
        let center = NotificationCenter.default
        editingObservers.append(
            center.addObserver(
                forName: NSText.didBeginEditingNotification, object: nil, queue: .main
            ) { _ in
                Task { @MainActor in AppCommandActionsHolder.shared?.isEditingText = true }
            })
        editingObservers.append(
            center.addObserver(
                forName: NSText.didEndEditingNotification, object: nil, queue: .main
            ) { _ in
                Task { @MainActor in
                    AppCommandActionsHolder.shared?.isEditingText = false
                }
            })
    }

    static func uninstall() {
        if let monitor {
            NSEvent.removeMonitor(monitor)
        }
        monitor = nil
        let center = NotificationCenter.default
        editingObservers.forEach { center.removeObserver($0) }
        editingObservers = []
    }

    // MARK: - Event handling

    private static func handle(_ event: NSEvent) -> NSEvent? {
        guard let viewModel, let actions else { return event }
        let context = makeContext(event: event, actions: actions)
        actions.isEditingText = context.isTextInputActive
        let keyEvent = ShortcutKeyEvent(
            keyCode: event.keyCode,
            modifiers: modifierFlags(from: event.modifierFlags),
            isRepeat: event.isARepeat)
        guard let action = KeyboardShortcutPolicy.resolve(keyEvent, in: context) else {
            return event
        }
        dispatch(action, viewModel: viewModel, actions: actions)
        return nil  // consumed: prevents beeps, QuickLook and double-fire
    }

    private static func dispatch(
        _ action: ShortcutAction, viewModel: PlayerViewModel, actions: AppCommandActions
    ) {
        switch action {
        case .togglePlay:
            Task { await viewModel.transport.togglePlay() }
        case .playSelectedTrack:
            _ = actions.playSelectedTrack?()
        case .seekBackShort:
            Task { await viewModel.transport.seekBy(seconds: -DesignTokens.seekStepShort) }
        case .seekForwardShort:
            Task { await viewModel.transport.seekBy(seconds: DesignTokens.seekStepShort) }
        case .seekBackLong:
            Task { await viewModel.transport.seekBy(seconds: -DesignTokens.seekStepLong) }
        case .seekForwardLong:
            Task { await viewModel.transport.seekBy(seconds: DesignTokens.seekStepLong) }
        }
    }

    // MARK: - Context snapshot

    private static func makeContext(
        event: NSEvent, actions: AppCommandActions
    ) -> ShortcutContext {
        let window = event.window ?? NSApp.keyWindow
        let firstResponder = window?.firstResponder
        let hasModalOrSheet =
            NSApp.modalWindow != nil
            || (window?.attachedSheet != nil)
            || (window?.sheetParent != nil)
        return ShortcutContext(
            windowRole: windowRole(for: window),
            hasModalOrSheet: hasModalOrSheet,
            isTextInputActive: isTextInput(firstResponder),
            isSidebarOutlineFocused: firstResponder is NSOutlineView,
            isSliderFocused: firstResponder is NSSlider,
            isFullKeyboardAccessButtonFocused:
                NSApp.isFullKeyboardAccessEnabled && firstResponder is NSButton,
            canPlaySelectedTrack: actions.hasTrackSelection)
    }

    private static func windowRole(for window: NSWindow?) -> ShortcutWindowRole {
        guard let window else { return .other }
        if MiniPlayerMode.isMiniWindow(window) {
            return .miniPlayer
        }
        if window.identifier?.rawValue == MidiPlayerApp.mainWindowID {
            return .main
        }
        // The Settings scene window is the only other titled app window
        // that should never claim playback keys; everything else also
        // falls through to .other, which the policy passes through.
        if window.title == "Settings" || window.title == "設定" {
            return .settings
        }
        return .other
    }

    private static func isTextInput(_ responder: NSResponder?) -> Bool {
        guard let responder else { return false }
        if responder is NSTextView || responder is NSTextField {
            return true
        }
        // Field editors are NSTextViews, but a control may report the
        // NSText protocol through its editor before becoming first
        // responder in some paths; container views cover SwiftUI fields.
        return responder is NSText
    }

    private static func updateEditingFlag() {
        guard let actions else { return }
        actions.isEditingText = isTextInput(NSApp.keyWindow?.firstResponder)
    }

    /// AppKit flags → policy flags. `.numericPad` / `.function` /
    /// `.capsLock` on arrow keys are deliberately dropped.
    private static func modifierFlags(from flags: NSEvent.ModifierFlags) -> ShortcutModifierFlags {
        var result: ShortcutModifierFlags = []
        if flags.contains(.command) { result.insert(.command) }
        if flags.contains(.option) { result.insert(.option) }
        if flags.contains(.control) { result.insert(.control) }
        if flags.contains(.shift) { result.insert(.shift) }
        return result
    }
}

/// Weak bridge so the (non-isolated) notification closures can reach the
/// actions object without capturing the monitor enum's static state.
@MainActor
private enum AppCommandActionsHolder {
    static weak var shared: AppCommandActions?
}
