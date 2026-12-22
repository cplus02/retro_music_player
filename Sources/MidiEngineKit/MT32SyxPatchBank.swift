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
import MidiBackends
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

    /// The one bank to apply when several sit side by side. Ranking:
    /// a same-stem pair (``xxx.mid`` ↔ ``xxx.syx``) beats the shared
    /// pool; then a plain name beats a parenthesised annotation
    /// (``CNI.SYX`` over ``CNI (2026-12-14 Sierra批).SYX``); then the
    /// shorter file name; then name order for determinism.
    static func preferred(_ urls: [URL], songURL: URL? = nil) -> URL? {
        let songStem = songURL?.deletingPathExtension().lastPathComponent.lowercased()
        func rank(_ url: URL) -> (sameStem: Int, annotated: Int, length: Int, name: String) {
            let name = url.lastPathComponent
            let stem = url.deletingPathExtension().lastPathComponent.lowercased()
            return (
                sameStem: stem == songStem ? 0 : 1,
                annotated: name.contains("(") ? 1 : 0,
                length: name.count,
                name: name)
        }
        return urls.min { lhs, rhs in
            let l = rank(lhs)
            let r = rank(rhs)
            if l.sameStem != r.sameStem { return l.sameStem < r.sameStem }
            if l.annotated != r.annotated { return l.annotated < r.annotated }
            if l.length != r.length { return l.length < r.length }
            return l.name < r.name
        }
    }

    /// Parses a .syx file into normalised F0…F7 messages. Two framings
    /// occur in the wild: the raw SyX stream (``F0 <data…> F7``) and the
    /// SMF-style framing (``F0 <varlen length> <data…> F7``, as shipped
    /// in HOF_SYX.syx) whose length prefix is stripped here — synths
    /// reject it if sent verbatim. Short SMF messages (<128 payload
    /// bytes) have a single varlen byte indistinguishable from data by
    /// size alone, so framing is decided per message: a DT1 header
    /// immediately after F0 means raw; otherwise a varlen that lands
    /// exactly on F7 wins; anything else falls back to the next F7.
    /// Returns nil for empty, oversize, or malformed input (the caller
    /// then skips the bank and keeps playing).
    static func parse(data: Data) -> [[UInt8]]? {
        guard !data.isEmpty, data.count <= maxFileBytes else { return nil }
        let bytes = [UInt8](data)
        var messages: [[UInt8]] = []
        var start = 0
        while start < bytes.count {
            guard bytes[start] == 0xF0 else { return nil }
            if isRawDT1Header(at: start, in: bytes) {
                guard let end = bytes[start...].firstIndex(of: 0xF7) else { return nil }
                messages.append(Array(bytes[start...end]))
                start = end + 1
                continue
            }
            if let framed = parseVarlenFramed(at: start, in: bytes) {
                messages.append(framed.message)
                start = framed.nextIndex
                continue
            }
            guard let end = bytes[start...].firstIndex(of: 0xF7) else { return nil }
            messages.append(Array(bytes[start...end]))
            start = end + 1
        }
        return messages.isEmpty ? nil : messages
    }

    /// `F0 41 <device> 16 12` at `start` — the message is already raw.
    private static func isRawDT1Header(at start: Int, in bytes: [UInt8]) -> Bool {
        start + 4 < bytes.count
            && bytes[start + 1] == 0x41
            && bytes[start + 3] == 0x16
            && bytes[start + 4] == 0x12
    }

    /// Parses one SMF-framed message at `start` (`F0 <varlen> <data…> F7`)
    /// and returns it normalised (`F0 <data…> F7`). Succeeds only when
    /// the announced length lands exactly on an F7 — the validation
    /// that keeps raw messages from being misread as framed ones.
    private static func parseVarlenFramed(
        at start: Int, in bytes: [UInt8]
    ) -> (message: [UInt8], nextIndex: Int)? {
        var index = start + 1
        var length = 0
        var varlenBytes = 0
        while index < bytes.count, varlenBytes < 4 {
            let byte = bytes[index]
            length = (length << 7) | Int(byte & 0x7F)
            index += 1
            varlenBytes += 1
            if byte & 0x80 == 0 { break }
        }
        guard varlenBytes > 0, bytes[index - 1] & 0x80 == 0,
            length >= 2, index + length <= bytes.count,
            bytes[index + length - 1] == 0xF7
        else { return nil }
        var message: [UInt8] = [0xF0]
        message.append(contentsOf: bytes[index..<(index + length)])
        return (message, index + length)
    }

    /// Inspect the final event stream (including any injected sibling bank).
    /// Munt's Timbre Temp and Memory regions are separate from patches and system setup.
    static func containsTimbreData(segments: [PreparedSegment], arena: PayloadArena) -> Bool {
        for segment in segments {
            for merged in segment.events where merged.event.kind == .sysEx {
                guard let slice = merged.event.payloadSlice else { continue }
                if writesTimbre(arena[slice]) { return true }
            }
        }
        return false
    }

    static func writesTimbre(_ message: ArraySlice<UInt8>) -> Bool {
        let i = message.startIndex
        guard message.count >= 11, message[i] == 0xF0, message[i + 1] == 0x41,
            message[i + 3] == 0x16, message[i + 4] == 0x12, message.last == 0xF7,
            message.dropFirst(5).dropLast().allSatisfy({ $0 < 128 }) else { return false }
        let device = message[i + 2]
        let region = message[i + 5]
        let offset = UInt32(message[i + 6]) * 128 + UInt32(message[i + 7])
        switch (device, region) {
        case (0x10, 0x08): return offset % 256 < MT32ShadowMemory.timbreTempStride
        case (0x10, 0x04): return offset < 8 * MT32ShadowMemory.timbreTempStride
        case (0...0x0F, 0x02): return offset < MT32ShadowMemory.timbreTempStride
        default: return false
        }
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
