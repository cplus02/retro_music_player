// SPDX-License-Identifier: GPL-3.0-or-later
// E26: lightweight SoundFont header inspection (v1.7 A2/A3).
//
// Reads only RIFF chunk headers, INFO strings and the preset/instrument
// directory. Sample data (`sdta` / `wvpl`) is skipped with seeks, never
// decoded — a 100 MB file stays a header walk, not a load.

import Foundation
import MidiEngineCore

public enum SoundFontInspector {
    /// Inspect one .sf2/.sf3/.dls file without decoding samples.
    public static func inspect(url: URL) throws -> SoundFontInfo {
        let handle: FileHandle
        do {
            handle = try FileHandle(forReadingFrom: url)
        } catch {
            throw EngineError.fileReadFailed(url.lastPathComponent)
        }
        defer { try? handle.close() }
        let size: Int64
        do {
            size = Int64(try handle.seekToEnd())
        } catch {
            throw EngineError.fileReadFailed(url.lastPathComponent)
        }
        guard size >= 12 else {
            throw EngineError.invalidMIDIFormat("Not a RIFF SoundFont/DLS file")
        }
        let header: Data
        do {
            header = try read(handle, at: 0, count: 12)
        } catch {
            throw EngineError.fileReadFailed(url.lastPathComponent)
        }
        guard header.count == 12, tag(header, 0) == "RIFF" else {
            throw EngineError.invalidMIDIFormat("Not a RIFF SoundFont/DLS file")
        }
        let riffSize = Int64(le32(header, 4))
        let form = tag(header, 8)
        let end = min(size, 8 + riffSize)
        switch form {
        case "sfbk":
            var info = InfoStrings()
            var presetCount = 0
            var hasDrumBank = false
            var isSF3 = url.pathExtension.lowercased() == "sf3"
            try walk(handle, from: 12, to: end) { id, payload, payloadSize in
                guard id == "LIST", payloadSize >= 4 else { return }
                let listType = try? tag(handle, at: payload, length: 4)
                switch listType {
                case "INFO":
                    info.merge(try parseInfo(handle, from: payload + 4, to: payload + payloadSize))
                case "pdta":
                    let parsed = try parsePDTA(handle, from: payload + 4, to: payload + payloadSize)
                    presetCount = parsed.presetCount
                    hasDrumBank = parsed.hasDrumBank
                case "sdta":
                    if try containsOggSmpl(handle, from: payload + 4, to: payload + payloadSize) {
                        isSF3 = true
                    }
                default:
                    break
                }
            }
            return SoundFontInfo(
                format: isSF3 ? .sf3 : .sf2, name: info.name,
                copyright: info.copyright, presetCount: presetCount,
                hasDrumBank: hasDrumBank, fileSize: size
            )
        case "DLS ":
            var info = InfoStrings()
            var instrumentCount = 0
            var hasDrumBank = false
            try walk(handle, from: 12, to: end) { id, payload, payloadSize in
                guard id == "LIST", payloadSize >= 4 else { return }
                let listType = try? tag(handle, at: payload, length: 4)
                switch listType {
                case "INFO":
                    info.merge(try parseInfo(handle, from: payload + 4, to: payload + payloadSize))
                case "lins":
                    let parsed = try parseDLSInstruments(
                        handle, from: payload + 4, to: payload + payloadSize
                    )
                    instrumentCount = parsed.count
                    hasDrumBank = parsed.hasDrumBank
                default:
                    break
                }
            }
            return SoundFontInfo(
                format: .dls, name: info.name, copyright: info.copyright,
                presetCount: instrumentCount, hasDrumBank: hasDrumBank, fileSize: size
            )
        default:
            throw EngineError.invalidMIDIFormat("Unknown RIFF form '\(form)'")
        }
    }

    // MARK: - RIFF walking

    private struct InfoStrings {
        var name: String?
        var copyright: String?

        mutating func merge(_ other: InfoStrings) {
            if let value = other.name { name = value }
            if let value = other.copyright { copyright = value }
        }
    }

    private static func walk(
        _ handle: FileHandle, from start: Int64, to end: Int64,
        _ body: (String, Int64, Int64) throws -> Void
    ) throws {
        var offset = start
        while offset + 8 <= end {
            guard let header = try? read(handle, at: offset, count: 8), header.count == 8
            else { return }
            let id = tag(header, 0)
            let payloadSize = Int64(le32(header, 4))
            let payload = offset + 8
            guard payload <= end else { return }
            let available = end - payload
            let effective = min(payloadSize, available)
            try body(id, payload, effective)
            let next = payload + effective + (effective & 1)
            if next <= offset { return }
            offset = min(next, end)
        }
    }

    private static func parseInfo(
        _ handle: FileHandle, from start: Int64, to end: Int64
    ) throws -> InfoStrings {
        var out = InfoStrings()
        try walk(handle, from: start, to: end) { id, payload, payloadSize in
            guard id == "INAM" || id == "ICOP" else { return }
            let count = Int(min(payloadSize, 4096))
            guard let data = try? read(handle, at: payload, count: count) else { return }
            var bytes = Array(data)
            while bytes.last == 0 { bytes.removeLast() }
            let text = String(decoding: bytes, as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if id == "INAM" { out.name = text } else { out.copyright = text }
        }
        return out
    }

    private static func parsePDTA(
        _ handle: FileHandle, from start: Int64, to end: Int64
    ) throws -> (presetCount: Int, hasDrumBank: Bool) {
        var presetCount = 0
        var hasDrumBank = false
        try walk(handle, from: start, to: end) { id, payload, payloadSize in
            guard id == "phdr" else { return }
            // phdr record: name[20], wPreset(2), wBank(2), ... = 38 bytes;
            // terminal record included. Fewer than 2 records = no presets.
            let records = max(0, Int(payloadSize / 38) - 1)
            presetCount = records
            guard records > 0 else { return }
            // Bank bytes sit at +22..+23 in each record. Read the whole
            // directory when sane; otherwise stream record-by-record.
            if payloadSize <= 4 << 20 {
                if let data = try? read(handle, at: payload, count: Int(payloadSize)),
                    data.count >= records * 38
                {
                    for index in 0..<records {
                        let bank = le16(data, index * 38 + 22)
                        if bank == 128 {
                            hasDrumBank = true
                            return
                        }
                    }
                }
            } else {
                for index in 0..<records {
                    if let data = try? read(
                        handle, at: payload + Int64(index * 38 + 22), count: 2
                    ), data.count == 2, le16(data, 0) == 128 {
                        hasDrumBank = true
                        return
                    }
                }
            }
        }
        return (presetCount, hasDrumBank)
    }

    private static func containsOggSmpl(
        _ handle: FileHandle, from start: Int64, to end: Int64
    ) throws -> Bool {
        var found = false
        try walk(handle, from: start, to: end) { id, payload, payloadSize in
            guard id == "smpl", payloadSize >= 4 else { return }
            if let data = try? read(handle, at: payload, count: 4), data.count == 4,
                tag(data, 0) == "OggS"
            {
                found = true
            }
        }
        return found
    }

    private static func parseDLSInstruments(
        _ handle: FileHandle, from start: Int64, to end: Int64
    ) throws -> (count: Int, hasDrumBank: Bool) {
        var count = 0
        var hasDrumBank = false
        try walk(handle, from: start, to: end) { id, payload, payloadSize in
            guard id == "LIST", payloadSize >= 4,
                (try? tag(handle, at: payload, length: 4)) == "ins "
            else { return }
            try walk(handle, from: payload + 4, to: payload + payloadSize) {
                innerID, innerPayload, innerSize in
                guard innerID == "insh", innerSize >= 12,
                    let data = try? read(handle, at: innerPayload, count: 12),
                    data.count == 12
                else { return }
                count += 1
                let bank = le32(data, 4)
                if bank & 0x8000_0000 != 0 { hasDrumBank = true }
            }
        }
        return (count, hasDrumBank)
    }

    // MARK: - Byte helpers

    private static func read(_ handle: FileHandle, at offset: Int64, count: Int) throws -> Data {
        try handle.seek(toOffset: UInt64(max(0, offset)))
        return try handle.read(upToCount: count) ?? Data()
    }

    private static func tag(_ data: Data, _ offset: Int) -> String {
        guard data.count >= offset + 4 else { return "" }
        let start = data.startIndex + offset
        return String(decoding: data[start..<(start + 4)], as: UTF8.self)
    }

    private static func tag(_ handle: FileHandle, at offset: Int64, length: Int) throws -> String {
        let data = try read(handle, at: offset, count: length)
        return tag(data, 0)
    }

    private static func le16(_ data: Data, _ offset: Int) -> UInt16 {
        guard data.count >= offset + 2 else { return 0 }
        let start = data.startIndex + offset
        return UInt16(data[start]) | UInt16(data[start + 1]) << 8
    }

    private static func le32(_ data: Data, _ offset: Int) -> UInt32 {
        guard data.count >= offset + 4 else { return 0 }
        let start = data.startIndex + offset
        return UInt32(data[start]) | UInt32(data[start + 1]) << 8
            | UInt32(data[start + 2]) << 16 | UInt32(data[start + 3]) << 24
    }
}
