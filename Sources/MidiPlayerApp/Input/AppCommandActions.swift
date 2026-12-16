// SPDX-License-Identifier: GPL-3.0-or-later
// Action bridge between the menu system / AppKit key monitor and the
// main window. The main window registers its closures here; menus and
// the monitor call them without needing to know which window is key.
// Kept independent of any single window's lifetime (weak-free value
// holder owned by the App, refreshed by the main window).

import Foundation

@MainActor
@Observable
public final class AppCommandActions {
    /// ⌘N — open the new-playlist name dialog.
    public var openNewPlaylist: (() -> Void)?
    /// ⇧⌘N — new playlist from the current selection.
    public var openNewPlaylistFromSelection: (() -> Void)?
    /// ⌘L — go to Now Playing.
    public var goToNowPlaying: (() -> Void)?
    /// ⌘F — focus the main window's search field.
    public var focusSearch: (() -> Void)?
    /// ⌥⌘E — toggle the SoundStage quick panel.
    public var toggleSoundStage: (() -> Void)?
    /// ⌘E — open the export sheet (toolbar scope rules).
    public var openExport: (() -> Void)?
    /// Return — play the selected track; false when nothing applies.
    public var playSelectedTrack: (() -> Bool)?

    /// True when exactly one track is selected (Return can play it).
    public var hasTrackSelection = false
    /// True when anything is selected (⇧⌘N carries the selection).
    public var hasAnySelection = false
    /// Mirrors the toolbar export enablement.
    public var canExport = false
    /// True while a text field/editor is being edited. The key monitor
    /// maintains this so unmodified menu shortcuts (Space, ⇧←/⇧→) can
    /// be suppressed and never steal keys from text entry.
    public var isEditingText = false

    public init() {}
}
