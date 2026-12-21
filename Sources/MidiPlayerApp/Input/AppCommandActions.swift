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
    /// ⇧⌘F equivalent for the CLI: bring the main window forward (registered
    /// by the main window; nil in headless tests).
    public var showMainWindow: (() -> Void)?
    /// Open the mini player (registered by the main window, which owns the
    /// SwiftUI open-window action).
    public var enterMiniPlayer: (() -> Void)?
    /// Close the mini player and bring the main window back.
    public var exitMiniPlayer: (() -> Void)?

    // MARK: - Presentation state (shared GUI navigation)

    /// Current main-window page. The window mirrors its sidebar selection
    /// into this and applies changes made here (e.g. by the CLI service),
    /// so both directions always describe the same screen.
    public var page: PresentationPage = .nowPlaying
    /// Search-field text (⌘F text). Empty means no active search.
    public var searchQuery = ""
    public var searchPresented = false
    /// SoundStage quick-panel popover visibility (⌥⌘E panel).
    public var soundStagePanelVisible = false
    /// Last mini-player state requested through this bridge. The real
    /// window visibility is authoritative when a mini window exists;
    /// this keeps headless callers (tests, CLI) observable.
    public var miniPlayerActive = false
    /// Requested score zoom (0.5 / 1 / 2); nil until someone asks.
    public var scoreZoom: Double?
    /// 1-based score channel whose instrument inspector should open
    /// (port 1); nil = no request / inspector closed by request.
    public var instrumentChannel: Int?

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

/// Main-window destinations, mirroring `AppleMusicSelection` without
/// depending on any view type.
public enum PresentationPage: Equatable, Sendable {
    case nowPlaying
    case synthCategory(SynthCategory)
    case playlist(UUID)

    /// Stable CLI token for this page.
    public var token: String {
        switch self {
        case .nowPlaying: return "now-playing"
        case .synthCategory(let category): return "synth:\(category.rawValue)"
        case .playlist(let id): return "playlist:\(id.uuidString)"
        }
    }
}
