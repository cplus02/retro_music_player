// SPDX-License-Identifier: GPL-3.0-or-later
// Pure search over saved playlists (names + the songs inside them).
// Only `PlaylistDocument`s from the PlaylistStore are searched — never external
// files or the unsaved queue. Prefix hits rank before mid-string hits; ties keep
// the order the caller supplied (playlist order, then song order).

import Foundation

struct PlaylistMatch: Equatable, Identifiable, Sendable {
    let id: UUID
    let name: String
    let trackCount: Int
}

struct TrackMatch: Equatable, Identifiable, Sendable {
    /// "<playlistID>/<itemID>": unique even when one song sits in several lists.
    let id: String
    let playlistID: UUID
    let playlistName: String
    let item: PlaylistItem
}

struct PlaylistSearchResult: Equatable, Sendable {
    var playlists: [PlaylistMatch] = []
    var tracks: [TrackMatch] = []
    var isEmpty: Bool { playlists.isEmpty && tracks.isEmpty }
    static let empty = PlaylistSearchResult()
}

enum PlaylistSearchEngine {
    static func search(query: String, in documents: [PlaylistDocument]) -> PlaylistSearchResult {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return .empty }

        var playlistHits: [(rank: Int, order: Int, match: PlaylistMatch)] = []
        var trackHits: [(rank: Int, order: Int, match: TrackMatch)] = []
        var order = 0
        for doc in documents {
            if let rank = rank(of: doc.name, query: q) {
                playlistHits.append(
                    (
                        rank, order,
                        PlaylistMatch(id: doc.id, name: doc.name, trackCount: doc.items.count)
                    ))
            }
            for item in doc.items {
                order += 1
                guard let rank = rank(of: item.title, query: q) else { continue }
                trackHits.append(
                    (
                        rank, order,
                        TrackMatch(
                            id: "\(doc.id.uuidString)/\(item.id.uuidString)", playlistID: doc.id,
                            playlistName: doc.name, item: item)
                    ))
            }
            order += 1
        }
        let sortedPlaylists = playlistHits.sorted { ($0.rank, $0.order) < ($1.rank, $1.order) }
        let sortedTracks = trackHits.sorted { ($0.rank, $0.order) < ($1.rank, $1.order) }
        return PlaylistSearchResult(
            playlists: sortedPlaylists.map(\.match), tracks: sortedTracks.map(\.match))
    }

    /// 0 = starts with the query, 1 = contains it, nil = no match (case/diacritic-insensitive).
    private static func rank(of text: String, query: String) -> Int? {
        guard text.localizedCaseInsensitiveContains(query) else { return nil }
        let prefix = text.range(
            of: query, options: [.anchored, .caseInsensitive, .diacriticInsensitive],
            locale: .current)
        return prefix != nil ? 0 : 1
    }
}
