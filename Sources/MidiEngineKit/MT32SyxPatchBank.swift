// SPDX-License-Identifier: GPL-3.0-or-later
// Loose MT-32 .syx patch banks sitting next to a song file. Many DOS
// game soundtrack folders ship one bank per game (shared by every MT-32
// track in the folder) instead of embedding DT1 writes in each .mid.
// At load time the preparer looks for the bank beside the song (same
// folder, plus the conventional original-syx/ subfolder) and prepends
// its messages to the first segment, so they ride the exact same
// keyframe silent-drive preload as SysEx embedded in the file itself.
//
// Cross-song state needs no extra bookkeeping: every load builds a
// fresh MT-32 synth, so a bank is preloaded exactly once per load
// (like an embedded DT1 bank today) and timbres can never leak from
// one game into the next or into a GM/GS song — the old synth is
// discarded with the old song.

import Foundation
import MidiEngineCore
import MidiSequencer

enum MT32SyxBank {
    /// Upper bound for one bank file. Real banks are a few KB to ~64 KB;
    /// anything far beyond that is not a patch bank we should feed a synth.
    static let maxFileBytes = 4 * 1024 * 1024
    /// Roland MT-32 DT1 header (F0, manufacturer 0x41, device, model 0x16, command 0x12).
    static let dt1Prefix: [UInt8] = [0xF0, 0x41, 0x10, 0x16, 0x12]

    /// All `.syx` files (extension case-insensitive) in the song's folder
    /// and its `original-syx/` subfolder. Unreadable folders yield simply
    /// fewer candidates — the scan never throws.
    static func candidates(
        forSongAt songURL: URL, fileManager: FileManager = .default
    ) -> [URL] {
        let folder = songURL.deletingLastPathComponent()
        var urls = syxFiles(in: folder, fileManager: fileManager)
        urls += syxFiles(
            in: folder.appendingPathComponent("original-syx", isDirectory: true),
            fileManager: fileManager)
        return urls
    }

    private static func syxFiles(in folder: URL, fileManager: FileManager) -> [URL] {
        guard
            let names = try? fileManager.contentsOfDirectory(atPath: folder.path)
        else { return [] }
        return names
            .map { folder.appendingPathComponent($0) }
            .filter { url in
                url.pathExtension.lowercased() == "syx"
                    && (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile)
                        == true
            }
    }

    /// The one bank to apply when several sit side by side: a plain name
    /// beats a parenthesised annotation (``CNI.SYX`` over
    /// ``CNI (2026-12-14 Sierra批).SYX``), then the shorter file name,
    /// then name order for determinism.
    static func preferred(_ urls: [URL]) -> URL? {
        urls.min { lhs, rhs in
            let l = lhs.lastPathComponent
            let r = rhs.lastPathComponent
            let lAnnotated = l.contains("(")
            let rAnnotated = r.contains("(")
            if lAnnotated != rAnnotated { return !lAnnotated }
            if l.count != r.count { return l.count < r.count }
            return l < r
        }
    }

    /// Parses a .syx file: concatenated F0…F7 messages, nothing else.
    /// Returns nil for empty, oversize, or malformed input (the caller
    /// then skips the bank and keeps playing).
    static func parse(data: Data) -> [[UInt8]]? {
        guard !data.isEmpty, data.count <= maxFileBytes else { return nil }
        let bytes = [UInt8](data)
        var messages: [[UInt8]] = []
        var start = 0
        while start < bytes.count {
            guard bytes[start] == 0xF0 else { return nil }
            guard let end = bytes[start...].firstIndex(of: 0xF7) else { return nil }
            messages.append(Array(bytes[start...end]))
            start = end + 1
        }
        return messages.isEmpty ? nil : messages
    }

    /// True when any prepared segment already carries an MT-32 DT1 write
    /// (the song embeds its own patch bank — a loose .syx would only
    /// duplicate it).
    static func containsEmbeddedDT1(
        segments: [PreparedSegment], arena: PayloadArena
    ) -> Bool {
        for segment in segments {
            for merged in segment.events where merged.event.kind == .sysEx {
                guard let slice = merged.event.payloadSlice else { continue }
                let bytes = arena[slice]
                if bytes.count >= dt1Prefix.count,
                    Array(bytes.prefix(dt1Prefix.count)) == dt1Prefix
                {
                    return true
                }
            }
        }
        return false
    }
}
