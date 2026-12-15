// SPDX-License-Identifier: GPL-3.0-or-later
// One intake path for every way a song enters the app (⌘O, ⇧⌘O, file sheet,
// drawer drop, main-panel drop): same extensions, folders expand, stable order.

import Foundation
import UniformTypeIdentifiers

public enum MIDIFileIntake {
    /// Playlist files handled in-app (never a Finder association).
    public static let playlistExtensions: Set<String> = ["m3u8", "m3u"]

    public static func isMIDI(_ url: URL) -> Bool {
        systemOpenExtensions.contains(url.pathExtension.lowercased())
    }

    public static func isPlaylist(_ url: URL) -> Bool {
        playlistExtensions.contains(url.pathExtension.lowercased())
    }

    /// Content types for open panels (MIDI, optionally playlists).
    public static func contentTypes(includePlaylists: Bool) -> [UTType] {
        let exts =
            Array(systemOpenExtensions).sorted()
            + (includePlaylists ? Array(playlistExtensions).sorted() : [])
        return exts.map { UTType(filenameExtension: $0) ?? .data }
    }

    /// Expands folders recursively; keeps MIDI files only. Picked files keep
    /// their given order; each folder's contents sort by path.
    public static func midiFiles(in urls: [URL]) -> [URL] {
        var out: [URL] = []
        let fm = FileManager.default
        for url in urls {
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: url.path, isDirectory: &isDir) else { continue }
            if isDir.boolValue {
                var found: [URL] = []
                if let walker = fm.enumerator(
                    at: url, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])
                {
                    for case let file as URL in walker where isMIDI(file) { found.append(file) }
                }
                out.append(contentsOf: found.sorted { $0.path < $1.path })
            } else if isMIDI(url) {
                out.append(url)
            }
        }
        return out
    }

    /// Reads dropped file URLs in drop order (nil entries skipped).
    @MainActor
    public static func urls(from providers: [NSItemProvider]) async -> [URL] {
        var result: [URL] = []
        for provider in providers {
            let url: URL? = await withCheckedContinuation { cont in
                _ = provider.loadDataRepresentation(for: .fileURL) { data, _ in
                    cont.resume(
                        returning: data.flatMap { URL(dataRepresentation: $0, relativeTo: nil) })
                }
            }
            if let url { result.append(url) }
        }
        return result
    }
}
