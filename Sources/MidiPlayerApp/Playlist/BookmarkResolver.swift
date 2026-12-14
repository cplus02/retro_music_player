// SPDX-License-Identifier: GPL-3.0-or-later
// U09: Bookmark resolution (cross-file A5). Ad-hoc non-Sandbox uses plain
// bookmark data; Sandbox uses security scope. Falls back to fallbackPath.

import Foundation

/// Bookmark resolution outcome.
public struct ResolvedTrack: Sendable, Equatable {
    public var url: URL?
    public var isMissing: Bool
    public var isStale: Bool

    public init(url: URL?, isMissing: Bool, isStale: Bool = false) {
        self.url = url
        self.isMissing = isMissing
        self.isStale = isStale
    }
}

public enum BookmarkResolver: Sendable {
    /// True inside an app Sandbox (uses security scope); ad-hoc builds use
    /// plain bookmarks per A5. Computed once: `ProcessInfo.environment` builds
    /// a dictionary on every access and used to run in every row render.
    public static let isSandboxed: Bool =
        ProcessInfo.processInfo.environment["APP_SANDBOX_CONTAINER_ID"] != nil

    /// Creates bookmark data for a file URL (A5 behavior).
    public static func makeBookmark(for url: URL) throws -> Data {
        #if os(macOS)
            if isSandboxed {
                return try url.bookmarkData(
                    options: .withSecurityScope,
                    includingResourceValuesForKeys: nil, relativeTo: nil)
            }
            return try url.bookmarkData(
                options: [], includingResourceValuesForKeys: nil,
                relativeTo: nil)
        #else
            return try url.bookmarkData(
                options: [], includingResourceValuesForKeys: nil,
                relativeTo: nil)
        #endif
    }

    /// Resolves one playlist item to a live URL (bookmark first, then
    /// fallbackPath). Never throws; missing files report isMissing.
    public static func resolve(_ item: PlaylistItem) -> ResolvedTrack {
        if !item.bookmark.isEmpty {
            var stale = false
            if let url = try? URL(
                resolvingBookmarkData: item.bookmark,
                options: isSandboxed ? .withSecurityScope : [],
                relativeTo: nil, bookmarkDataIsStale: &stale
            ),
                FileManager.default.fileExists(atPath: url.path)
            {
                return ResolvedTrack(url: url, isMissing: false, isStale: stale)
            }
        }
        if !item.fallbackPath.isEmpty,
            FileManager.default.fileExists(atPath: item.fallbackPath)
        {
            return ResolvedTrack(
                url: URL(fileURLWithPath: item.fallbackPath), isMissing: false,
                isStale: true)
        }
        return ResolvedTrack(url: nil, isMissing: true)
    }

    /// Whether the resolved URL needs a bookmark refresh (stale or fell back
    /// to path). Callers rebuild bookmark and write back.
    public static func needsRefresh(_ item: PlaylistItem, resolved: ResolvedTrack) -> Bool {
        resolved.isStale || (!item.bookmark.isEmpty && resolved.url == nil)
    }

    /// Rebuilds bookmark + fallback for a moved file.
    public static func relinked(_ item: PlaylistItem, newURL: URL) -> PlaylistItem {
        var copy = item
        copy.fallbackPath = newURL.path
        if let data = try? makeBookmark(for: newURL) {
            copy.bookmark = data
        }
        return copy
    }

    /// Batch repair: when several items are missing, finding one in a new
    /// directory suggests matches for siblings by filename in that directory.
    /// Returns candidate URLs for each missing item found in `directory`.
    public static func batchCandidates(
        missing: [PlaylistItem], in directory: URL
    ) -> [UUID: URL] {
        var out: [UUID: URL] = [:]
        for item in missing {
            let name = URL(fileURLWithPath: item.fallbackPath).lastPathComponent
            guard !name.isEmpty else { continue }
            let candidate = directory.appendingPathComponent(name)
            if FileManager.default.fileExists(atPath: candidate.path) {
                out[item.id] = candidate
            }
        }
        return out
    }
}
