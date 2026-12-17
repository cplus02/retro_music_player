// SPDX-License-Identifier: GPL-3.0-or-later
// system file-open plan (pure, unit-tested). Finder double-click and
// multi-select route through PlayerViewModel.handleSystemOpen, which reuses
// the single main window + same engine. Never declares .m3u8 association.

import Foundation

/// Supported Finder-open extensions (v1.8 B3). `.m3u8` stays in-app only.
/// `.m` is a PLAY5 sequence (elf PC-98); macOS also knows it as Objective-C
/// source, so the app registers as an alternate handler only.
public let systemOpenExtensions: Set<String> = ["mid", "midi", "smf", "rmi", "kar", "m"]

/// Outcome of a system-open request (single window, same ViewModel).
public enum SystemOpenOutcome: Sendable, Equatable {
    case openedSingle(URL)
    case openedQueue(start: URL, total: Int, skipped: Int)
    case needsConfirm([URL])
    case ignored(skipped: Int)
}

/// Pure filter+sort: keep supported extensions, sort by path, count skips.
public func planSystemOpen(urls: [URL]) -> (supported: [URL], skipped: Int) {
    var kept: [URL] = []
    var seenPaths: Set<String> = []
    var skipped = 0
    for url in urls {
        let key = url.standardizedFileURL.path
        if systemOpenExtensions.contains(url.pathExtension.lowercased()) {
            if seenPaths.insert(key).inserted {
                kept.append(url)
            }
        } else {
            if seenPaths.insert(key).inserted {
                skipped += 1
            }
        }
    }
    kept.sort { $0.path < $1.path }
    return (kept, skipped)
}
