// SPDX-License-Identifier: GPL-3.0-or-later
// .m3u8 import/export (UTF-8, #EXTM3U + #EXTINF; relative paths when the
// target stays on the same volume, absolute across disks).

import Foundation

/// One decoded m3u entry (title/duration optional; path raw from file).
public struct M3UEntry: Sendable, Equatable {
    public var path: String
    public var title: String?
    public var durationSec: Double?

    public init(path: String, title: String? = nil, durationSec: Double? = nil) {
        self.path = path
        self.title = title
        self.durationSec = durationSec
    }
}

/// Import result (counts for toast + UI).
public struct M3UImportResult: Sendable, Equatable {
    public var entries: [M3UEntry]
    public var foundCount: Int
    public var missingCount: Int

    public init(entries: [M3UEntry], foundCount: Int, missingCount: Int) {
        self.entries = entries
        self.foundCount = foundCount
        self.missingCount = missingCount
    }
}

public enum M3UCodec: Sendable {
    /// Encodes items to .m3u8 text. Paths are relativized against the export
    /// location when they share the export directory prefix; otherwise
    /// absolute. Titles default to filename stems.
    public static func encode(
        items: [(path: String, title: String?, durationSec: Double?)],
        exportURL: URL
    ) -> String {
        var lines = ["#EXTM3U"]
        let base = exportURL.deletingLastPathComponent()
        for item in items {
            let title =
                item.title
                ?? URL(fileURLWithPath: item.path).deletingPathExtension().lastPathComponent
            let secs = item.durationSec.map { String(format: "%.0f", $0) } ?? "-1"
            lines.append("#EXTINF:\(secs),\(title)")
            lines.append(relativeOrAbsolute(path: item.path, base: base))
        }
        return lines.joined(separator: "\n") + "\n"
    }

    /// Decodes raw M3U/M3U8 bytes with UTF-8 first, then legacy CJK/Western
    /// encodings (Big5, Shift-JIS, GB18030, Windows-1252, ISO Latin 1) so
    /// non-UTF-8 playlists do not import as empty.
    public static func decodeText(from data: Data) -> String {
        guard !data.isEmpty else { return "" }
        if data.starts(with: [0xEF, 0xBB, 0xBF]),
            let s = String(data: data.dropFirst(3), encoding: .utf8)
        {
            return s
        }
        if let s = String(data: data, encoding: .utf8) {
            return s
        }
        if data.starts(with: [0xFF, 0xFE]) || data.starts(with: [0xFE, 0xFF]),
            let s = String(data: data, encoding: .utf16)
        {
            return s
        }
        let big5 = String.Encoding(
            rawValue: CFStringConvertEncodingToNSStringEncoding(
                CFStringEncoding(CFStringEncodings.big5_HKSCS_1999.rawValue)))
        let gb18030 = String.Encoding(
            rawValue: CFStringConvertEncodingToNSStringEncoding(
                CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)))
        let candidates: [String.Encoding] = [
            big5, .shiftJIS, gb18030, .windowsCP1252, .isoLatin1,
        ]
        var converted: NSString?
        let options: [StringEncodingDetectionOptionsKey: Any] = [
            .suggestedEncodingsKey: candidates.map(\.rawValue),
            .allowLossyKey: false,
        ]
        if NSString.stringEncoding(
            for: data, encodingOptions: options, convertedString: &converted,
            usedLossyConversion: nil) != 0,
            let result = converted as String?
        {
            return result
        }
        for enc in candidates {
            if let s = String(data: data, encoding: enc) { return s }
        }
        return String(decoding: data, as: UTF8.self)
    }

    /// Decodes .m3u8 text. Relative paths resolve against the list file's
    /// directory. Unknown # directives are ignored. Reports found/missing.
    public static func decode(_ text: String, baseDirectory: URL) -> M3UImportResult {
        let fileManager = FileManager.default
        var entries: [M3UEntry] = []
        var pendingTitle: String?
        var pendingDuration: Double?
        var found = 0
        var missing = 0
        for raw in text.components(separatedBy: .newlines) {
            let line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.isEmpty { continue }
            if line.hasPrefix("#EXTM3U") { continue }
            if line.hasPrefix("#EXTINF:") {
                let payload = String(line.dropFirst("#EXTINF:".count))
                if let comma = payload.firstIndex(of: ",") {
                    pendingDuration = Double(payload[..<comma].trimmingCharacters(in: .whitespaces))
                    let t = String(payload[payload.index(after: comma)...]).trimmingCharacters(
                        in: .whitespaces)
                    pendingTitle = t.isEmpty ? nil : t
                }
                continue
            }
            if line.hasPrefix("#") { continue }  // unknown directive: ignore
            let resolved: String
            if (line as NSString).isAbsolutePath {
                resolved = line
            } else {
                resolved = baseDirectory.appendingPathComponent(line).standardized.path
            }
            entries.append(
                M3UEntry(path: resolved, title: pendingTitle, durationSec: pendingDuration))
            pendingTitle = nil
            pendingDuration = nil
            if fileManager.fileExists(atPath: resolved) { found += 1 } else { missing += 1 }
        }
        return M3UImportResult(entries: entries, foundCount: found, missingCount: missing)
    }

    static func relativeOrAbsolute(path: String, base: URL) -> String {
        let basePath = base.standardized.path
        if path.hasPrefix(basePath + "/") {
            return String(path.dropFirst(basePath.count + 1))
        }
        return path
    }
}
