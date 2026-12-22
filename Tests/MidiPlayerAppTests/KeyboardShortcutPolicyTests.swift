// SPDX-License-Identifier: GPL-3.0-or-later
// Unmodified-key policy (Space / Return / arrows): pure decisions over a
// context snapshot — no GUI, no audio device.

import Foundation
import MidiEngineKit
import SwiftUI
import Testing

@testable import MidiPlayerAppKit

@Suite struct KeyboardShortcutPolicyTests {
    private func context(
        role: ShortcutWindowRole = .main,
        modal: Bool = false,
        text: Bool = false,
        sidebar: Bool = false,
        slider: Bool = false,
        fkaButton: Bool = false,
        canPlay: Bool = false
    ) -> ShortcutContext {
        ShortcutContext(
            windowRole: role,
            hasModalOrSheet: modal,
            isTextInputActive: text,
            isSidebarOutlineFocused: sidebar,
            isSliderFocused: slider,
            isFullKeyboardAccessButtonFocused: fkaButton,
            canPlaySelectedTrack: canPlay)
    }

    private func resolve(
        _ keyCode: UInt16, modifiers: ShortcutModifierFlags = [], isRepeat: Bool = false,
        in context: ShortcutContext
    ) -> ShortcutAction? {
        KeyboardShortcutPolicy.resolve(
            ShortcutKeyEvent(keyCode: keyCode, modifiers: modifiers, isRepeat: isRepeat),
            in: context)
    }

    // MARK: Space

    @Test func spaceTogglesPlayInPlaybackContexts() {
        #expect(resolve(49, in: context()) == .togglePlay)
        #expect(resolve(49, in: context(sidebar: true)) == .togglePlay)
        #expect(resolve(49, in: context(slider: true)) == .togglePlay)
        #expect(resolve(49, in: context(role: .miniPlayer)) == .togglePlay)
        #expect(resolve(49, in: context(canPlay: true)) == .togglePlay)
    }

    @Test func spacePassesThroughWhenGuarded() {
        #expect(resolve(49, in: context(text: true)) == nil)
        #expect(resolve(49, in: context(modal: true)) == nil)
        #expect(resolve(49, in: context(role: .settings)) == nil)
        #expect(resolve(49, in: context(role: .other)) == nil)
        #expect(resolve(49, isRepeat: true, in: context()) == nil)
        #expect(resolve(49, in: context(fkaButton: true)) == nil)
        #expect(resolve(49, modifiers: [.command], in: context()) == nil)
        #expect(resolve(49, modifiers: [.shift], in: context()) == nil)
    }

    // MARK: Return

    @Test func returnPlaysOnlySingleSelectionInMainWindow() {
        #expect(resolve(36, in: context(canPlay: true)) == .playSelectedTrack)
        #expect(resolve(76, in: context(canPlay: true)) == .playSelectedTrack)
        #expect(resolve(36, in: context()) == nil)
        #expect(resolve(36, in: context(role: .miniPlayer, canPlay: true)) == nil)
        #expect(resolve(36, in: context(text: true, canPlay: true)) == nil)
        #expect(resolve(36, in: context(modal: true, canPlay: true)) == nil)
        #expect(resolve(36, isRepeat: true, in: context(canPlay: true)) == nil)
        #expect(resolve(36, modifiers: [.command], in: context(canPlay: true)) == nil)
    }

    // MARK: Arrows

    @Test func plainArrowsSeekFiveSeconds() {
        #expect(resolve(123, in: context()) == .seekBackShort)
        #expect(resolve(124, in: context()) == .seekForwardShort)
        #expect(resolve(123, in: context(role: .miniPlayer)) == .seekBackShort)
        #expect(resolve(124, in: context(role: .miniPlayer)) == .seekForwardShort)
    }

    @Test func shiftArrowsSeekThirtySeconds() {
        #expect(resolve(123, modifiers: [.shift], in: context()) == .seekBackLong)
        #expect(resolve(124, modifiers: [.shift], in: context()) == .seekForwardLong)
    }

    @Test func arrowsYieldToTheirOwners() {
        // Sidebar collapse/expand and slider nudging keep plain arrows.
        #expect(resolve(123, in: context(sidebar: true)) == nil)
        #expect(resolve(124, in: context(sidebar: true)) == nil)
        #expect(resolve(123, in: context(slider: true)) == nil)
        #expect(resolve(124, modifiers: [.shift], in: context(slider: true)) == nil)
        // Text entry, modals and other windows keep every arrow.
        #expect(resolve(123, in: context(text: true)) == nil)
        #expect(resolve(124, modifiers: [.shift], in: context(text: true)) == nil)
        #expect(resolve(123, in: context(modal: true)) == nil)
        #expect(resolve(123, in: context(role: .settings)) == nil)
        #expect(resolve(124, in: context(role: .other)) == nil)
    }

    @Test func commandModifiedArrowsAreNeverClaimed() {
        #expect(resolve(123, modifiers: [.command], in: context()) == nil)
        #expect(resolve(124, modifiers: [.command], in: context()) == nil)
        #expect(resolve(123, modifiers: [.command, .option], in: context()) == nil)
        #expect(resolve(124, modifiers: [.option], in: context()) == nil)
        #expect(resolve(123, modifiers: [.control], in: context()) == nil)
    }

    @MainActor @Test func soundSourceShortcutsFollowVisibleMenuRowsAndYieldToTyping() {
        let rows = BackendChoices.rows
        #expect(rows == [nil, .fluidsynth, .ymf262, .mt32, .mu2000, .audiounit])
        for (index, id) in rows.enumerated() {
            let shortcut = BackendChoices.shortcut(id, editing: false)
            #expect(shortcut?.key == KeyEquivalent(Character(String(index))))
            #expect(shortcut?.modifiers == [.command, .option])
            #expect(BackendChoices.shortcut(id, editing: true) == nil)
        }
        #expect(BackendChoices.shortcut(.opna, editing: false) == nil)
        #expect(BackendChoices.shortcut(.coremidi, editing: false) == nil)
    }

    @Test func unrelatedKeysPassThrough() {
        #expect(resolve(0, in: context()) == nil)  // A
        #expect(resolve(13, in: context()) == nil)  // W
        #expect(resolve(51, in: context(canPlay: true)) == nil)  // Delete
    }
}

@Test func settingsRoleUsesStableIdentifier() {
    #expect(ShortcutWindowRole.auxiliaryRole(identifier: ShortcutWindowRole.settingsID) == .settings)
    #expect(ShortcutWindowRole.auxiliaryRole(identifier: "Settings") == .other)
    #expect(ShortcutWindowRole.auxiliaryRole(identifier: nil) == .other)
}
