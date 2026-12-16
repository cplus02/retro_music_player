// SPDX-License-Identifier: GPL-3.0-or-later
// Playlist search: names + songs inside saved playlists only.

import Foundation
import Testing

@testable import MidiPlayerAppKit

private func item(_ title: String) -> PlaylistItem {
    PlaylistItem(title: title, bookmark: Data(), fallbackPath: "/tmp/\(title).mid")
}

private func doc(_ name: String, _ titles: [String]) -> PlaylistDocument {
    PlaylistDocument(name: name, items: titles.map(item))
}

@Suite("PlaylistSearchEngine")
struct PlaylistSearchEngineTests {
    @Test func blankQueryReturnsEmpty() {
        let docs = [doc("Boss", ["Alpha"])]
        #expect(PlaylistSearchEngine.search(query: "", in: docs).isEmpty)
        #expect(PlaylistSearchEngine.search(query: "   \n", in: docs).isEmpty)
    }

    @Test func matchesCaseInsensitivelyAndTrimsQuery() {
        let docs = [doc("Boss Battles", ["Victory Fanfare", "Final Boss"])]
        let result = PlaylistSearchEngine.search(query: "  boss ", in: docs)
        #expect(result.playlists.map(\.name) == ["Boss Battles"])
        #expect(result.playlists.first?.trackCount == 2)
        #expect(result.tracks.map(\.item.title) == ["Final Boss"])
        let upper = PlaylistSearchEngine.search(query: "FANFARE", in: docs)
        #expect(upper.tracks.map(\.item.title) == ["Victory Fanfare"])
        #expect(upper.playlists.isEmpty)
    }

    @Test func searchesOnlyTheGivenSavedDocuments() {
        // Songs that are not in any provided document (e.g. the unsaved queue) never appear.
        let docs = [doc("A", ["Alpha"])]
        let result = PlaylistSearchEngine.search(query: "Queue Only Song", in: docs)
        #expect(result.isEmpty)
        #expect(PlaylistSearchEngine.search(query: "x", in: []).isEmpty)
    }

    @Test func hitsPlaylistNameAndTrackTitleTogether() {
        let docs = [doc("Zelda", ["Zelda Main Theme", "Epona"]), doc("Misc", ["Song of Zelda"])]
        let result = PlaylistSearchEngine.search(query: "zelda", in: docs)
        #expect(result.playlists.map(\.name) == ["Zelda"])
        #expect(result.tracks.count == 2)
        #expect(Set(result.tracks.map(\.playlistName)) == ["Zelda", "Misc"])
    }

    @Test func sameSongInSeveralPlaylistsListsEachOnce() {
        let shared = item("Shared Song")
        let a = PlaylistDocument(name: "List A", items: [shared])
        let b = PlaylistDocument(name: "List B", items: [shared, item("Other")])
        let result = PlaylistSearchEngine.search(query: "shared", in: [a, b])
        #expect(result.tracks.count == 2)
        #expect(Set(result.tracks.map(\.id)).count == 2)
        #expect(result.tracks.map(\.playlistName) == ["List A", "List B"])
        #expect(result.tracks.allSatisfy { $0.item.id == shared.id })
    }

    @Test func prefixHitsRankBeforeMiddleHits() {
        let docs = [
            doc("The Boss Collection", ["Last Boss", "Boss Intro", "Mini boss"]),
            doc("Boss Rush", []),
        ]
        let result = PlaylistSearchEngine.search(query: "boss", in: docs)
        #expect(result.playlists.map(\.name) == ["Boss Rush", "The Boss Collection"])
        #expect(result.tracks.map(\.item.title) == ["Boss Intro", "Last Boss", "Mini boss"])
    }

    @Test func noMatchGivesEmptyResult() {
        let result = PlaylistSearchEngine.search(query: "zzz", in: [doc("A", ["Alpha"])])
        #expect(result.isEmpty)
    }

    /// Regression: search rows read only the item's stored durationSec,
    /// which saved-list items usually lack — durations must fall back
    /// to the library scan, like the playlist detail rows do.
    @Test @MainActor func searchRowDurationFallsBackToLibraryScan() {
        var stored = item("Stored")
        stored.durationSec = 95
        let unstored = item("Unstored")  // durationSec == nil

        #expect(PlaylistSearchResultsView.durationText(for: stored, scannedDuration: 12) == "01:35")
        #expect(PlaylistSearchResultsView.durationText(for: unstored, scannedDuration: 65) == "01:05")
        #expect(PlaylistSearchResultsView.durationText(for: unstored, scannedDuration: nil) == "--:--")
        #expect(PlaylistSearchResultsView.durationText(for: unstored, scannedDuration: 0) == "--:--")
    }
}
