// SPDX-License-Identifier: GPL-3.0-or-later
// Pure decision layer for unmodified keys (Space / Return / arrows):
// given a key event and a snapshot of the UI context, decide whether the
// playback area should claim the key. No AppKit or view-model types here,
// so every rule is unit-testable without a running GUI. Command-modified
// shortcuts stay with the menu system and are never resolved here.

import Foundation

/// Which window the key event belongs to. Only the main and mini-player
/// windows may claim unmodified playback keys.
public enum ShortcutWindowRole: Sendable, Equatable {
    public static let settingsID = "retro-music-player.settings"

    public static func auxiliaryRole(identifier: String?) -> Self {
        identifier == settingsID ? .settings : .other
    }

    case main
    case miniPlayer
    case settings
    case other
}

/// Modifier subset relevant to playback keys. AppKit arrow keys arrive
/// with `.numericPad` / `.function` set; those flags are filtered out at
/// construction so plain arrows compare equal to an empty set.
public struct ShortcutModifierFlags: OptionSet, Sendable, Hashable {
    public var rawValue: UInt8
    public init(rawValue: UInt8) { self.rawValue = rawValue }

    public static let command = ShortcutModifierFlags(rawValue: 1 << 0)
    public static let option = ShortcutModifierFlags(rawValue: 1 << 1)
    public static let control = ShortcutModifierFlags(rawValue: 1 << 2)
    public static let shift = ShortcutModifierFlags(rawValue: 1 << 3)
}

/// One key-down, reduced to the fields the policy needs.
public struct ShortcutKeyEvent: Sendable, Equatable {
    public var keyCode: UInt16
    public var modifiers: ShortcutModifierFlags
    public var isRepeat: Bool

    public init(keyCode: UInt16, modifiers: ShortcutModifierFlags = [], isRepeat: Bool = false) {
        self.keyCode = keyCode
        self.modifiers = modifiers
        self.isRepeat = isRepeat
    }
}

/// Snapshot of everything that decides whether a key belongs to playback.
public struct ShortcutContext: Sendable, Equatable {
    public var windowRole: ShortcutWindowRole
    public var hasModalOrSheet: Bool
    /// A text field / editor is being edited (includes IME composition):
    /// Space, Return and arrows must pass through untouched.
    public var isTextInputActive: Bool
    /// The sidebar outline view owns focus (arrow keys collapse/expand).
    public var isSidebarOutlineFocused: Bool
    /// A slider owns focus (arrow keys nudge it).
    public var isSliderFocused: Bool
    /// Full Keyboard Access is on and a button owns focus: Space keeps
    /// its accessibility meaning (activate the button).
    public var isFullKeyboardAccessButtonFocused: Bool
    /// Exactly one track is selected in a list Return could play.
    public var canPlaySelectedTrack: Bool

    public init(
        windowRole: ShortcutWindowRole,
        hasModalOrSheet: Bool = false,
        isTextInputActive: Bool = false,
        isSidebarOutlineFocused: Bool = false,
        isSliderFocused: Bool = false,
        isFullKeyboardAccessButtonFocused: Bool = false,
        canPlaySelectedTrack: Bool = false
    ) {
        self.windowRole = windowRole
        self.hasModalOrSheet = hasModalOrSheet
        self.isTextInputActive = isTextInputActive
        self.isSidebarOutlineFocused = isSidebarOutlineFocused
        self.isSliderFocused = isSliderFocused
        self.isFullKeyboardAccessButtonFocused = isFullKeyboardAccessButtonFocused
        self.canPlaySelectedTrack = canPlaySelectedTrack
    }
}

/// A playback action claimed from an unmodified key.
public enum ShortcutAction: Sendable, Equatable {
    case togglePlay
    case playSelectedTrack
    case seekBackShort
    case seekForwardShort
    case seekBackLong
    case seekForwardLong
}

public enum KeyboardShortcutPolicy {
    // ANSI / numeric-pad virtual key codes.
    public static let spaceKeyCode: UInt16 = 49
    public static let returnKeyCode: UInt16 = 36
    public static let keypadEnterKeyCode: UInt16 = 76
    public static let leftArrowKeyCode: UInt16 = 123
    public static let rightArrowKeyCode: UInt16 = 124

    /// Returns the playback action for an unmodified key, or nil when the
    /// key must be left to its normal owner (text editing, sidebar,
    /// slider, accessibility button activation, modal dialogs…).
    public static func resolve(
        _ event: ShortcutKeyEvent, in context: ShortcutContext
    ) -> ShortcutAction? {
        // Only the playback windows may claim keys.
        guard context.windowRole == .main || context.windowRole == .miniPlayer else {
            return nil
        }
        // Dialogs, sheets and modal panels keep their keys.
        guard !context.hasModalOrSheet else { return nil }
        // Text entry (search field, rename dialog, IME) keeps its keys.
        guard !context.isTextInputActive else { return nil }

        switch event.keyCode {
        case spaceKeyCode:
            guard event.modifiers.isEmpty else { return nil }
            guard !event.isRepeat else { return nil }
            guard !context.isFullKeyboardAccessButtonFocused else { return nil }
            return .togglePlay

        case returnKeyCode, keypadEnterKeyCode:
            guard event.modifiers.isEmpty, !event.isRepeat else { return nil }
            guard context.windowRole == .main, context.canPlaySelectedTrack else { return nil }
            return .playSelectedTrack

        case leftArrowKeyCode, rightArrowKeyCode:
            let forward = event.keyCode == rightArrowKeyCode
            if event.modifiers.isEmpty {
                guard !context.isSidebarOutlineFocused, !context.isSliderFocused else {
                    return nil
                }
                return forward ? .seekForwardShort : .seekBackShort
            }
            if event.modifiers == [.shift] {
                guard !context.isSliderFocused else { return nil }
                return forward ? .seekForwardLong : .seekBackLong
            }
            // Command/option-modified arrows belong to the menu system.
            return nil

        default:
            return nil
        }
    }
}
