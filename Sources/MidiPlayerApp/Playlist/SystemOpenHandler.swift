// SPDX-License-Identifier: GPL-3.0-or-later
// U12: system file-open plan (pure, unit-tested). Finder double-click and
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
    var skipped = 0
    for url in urls {
        if systemOpenExtensions.contains(url.pathExtension.lowercased()) {
            kept.append(url)
        } else {
            skipped += 1
        }
    }
    kept.sort { $0.path < $1.path }
    return (kept, skipped)
}
