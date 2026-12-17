// SPDX-License-Identifier: GPL-3.0-or-later
import CryptoKit
import Foundation

extension MIDIPlayerEngine {
    /// Only write known content, under canonical names. An incomplete set
    /// stays inactive until all five files pass the playback validator.
    public nonisolated static func importMU2000ROM(files: [URL], into root: URL) throws -> URL? {
        let fm = FileManager.default
        let manifest = MU2000Backend.files
        func hash(_ bytes: Data) -> String {
            SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        }
        let flash = manifest[0]
        var found = [String: Data]()
        let parts = [
            "f2a6fb8c3575a4b633c576c7f2701d5b10363a478c12f3e248d836e9169f292f": "high",
            "46bfb95edfd89cc3252deff9ac837ce8b13b85a6207b0524da44758af9d1620c": "low",
            "af0a0b87fe744eda72713212c88fc1dc2d015532b8062993505a50f74d2c13d3": "part1",
            "d62f7f57e222f743b18c46cf1908ba8c92f91b2cc0cb9c16b85897727a2b4b2f": "part2"
        ]
        for url in files {
            try Task.checkCancellation()
            guard let bytes = try? Data(contentsOf: url) else { continue }
            let digest = hash(bytes)
            if let key = parts[digest] ?? manifest.first(where: { $0.1 == digest })?.0 {
                found[key] = bytes
            }
        }
        if found[flash.0] == nil {
            if let h = found["high"], let l = found["low"] {
                var image = Data(capacity: 4194304)
                for i in stride(from: 0, to: h.count, by: 2) {
                    image.append(h[i+1])
                    image.append(h[i])
                    image.append(l[i+1])
                    image.append(l[i])
                }
                found[flash.0] = image
            } else if let first = found["part1"], let second = found["part2"] {
                found[flash.0] = try decodeUpdater([first, second])
            }
        }
        let selected = manifest.filter { found[$0.0] != nil }
        guard !selected.isEmpty else { throw CocoaError(.fileReadCorruptFile) }
        try fm.createDirectory(at: root.appendingPathComponent("dump"), withIntermediateDirectories: true)
        for (name, digest) in selected {
            guard let data = found[name], hash(data) == digest else { throw CocoaError(.fileReadCorruptFile) }
            try data.write(to: root.appendingPathComponent(name), options: .atomic)
        }
        return MU2000Backend.valid(root) ? root : nil
    }

    // Yamaha mu2r1_uw, packet format documented by S-MU2000 tools/dump/ydl_extract.py.
    // Both input hashes are pinned above. Only decode data, never run the updater.
    private static func decodeUpdater(_ parts: [Data]) throws -> Data {
        var image = Data(repeating: 255, count: 4194304)
        var base = 0
        let invalid = CocoaError(.fileReadCorruptFile)
        for bytes in parts {
            var pos = 22
            func read() throws -> UInt8 {
                guard pos < bytes.count else { throw invalid }
                defer { pos += 1 }
                return bytes[pos]
            }
            func variableLength() throws -> Int {
                var value = 0
                for _ in 0..<4 {
                    let b = try read()
                    value = value * 128 + Int(b & 127)
                    if b < 128 { return value }
                }
                throw invalid
            }
            while pos < bytes.count {
                _ = try variableLength()
                let status = try read()
                if status == 255 { _ = try read() }
                let length = try variableLength()
                let end = pos + length
                guard end <= bytes.count else { throw invalid }
                defer { pos = end }
                guard status == 240, length >= 9, bytes[pos] == 67, bytes[pos+2] == 89 else { continue }
                let command = bytes[pos+3]
                let start = pos + (command == 0 ? 5 : 4)
                let address = bytes[start..<pos+8].reduce(0) { $0 * 128 + Int($1) }
                if bytes[pos+1] == 16 && command == 1 { base = address }
                guard bytes[pos+1] == 0, command == 2 || command == 0 else { continue }
                var offset = base + address
                let limit = command == 0 ? pos + 8 + Int(bytes[pos+4]) : end - 2
                guard limit <= end - 2 else { throw invalid }
                for i in stride(from: pos+8, to: limit, by: 8) {
                    let last = min(i+7, limit-1)
                    for j in i..<last {
                        guard offset < image.count else { throw invalid }
                        image[offset] = bytes[j] | ((bytes[last] << (j-i+1)) & 128)
                        offset += 1
                    }
                }
            }
        }
        return image
    }
}
