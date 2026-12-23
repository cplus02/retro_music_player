// SPDX-License-Identifier: GPL-3.0-or-later
import CROMArchive
import CryptoKit
import MidiEngineKit
import Foundation

/// Owns temporary archive entries until preview is cancelled or committed.
final class ROMSource: Sendable {
    static let extensions = ["zip", "7z"]
    private let scratch = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let files: [URL]

    deinit { try? FileManager.default.removeItem(at: scratch) }

    /// Use folders in place. Only promote a bounded, link-free archive after firmware
    /// validation. Identical content reuses its private directory across imports.
    static func resolveRoland(_ url: URL, into root: URL) throws -> (URL, [String]) {
        let info = try url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard info.isSymbolicLink != true, url.standardizedFileURL.path != "/" else { throw CocoaError(.fileReadInvalidFileName) }
        if info.isDirectory == true { return (url, RolandROM.scan(url)) }
        let source = try ROMSource(url, mu: false, roland: true)
        return try withExtendedLifetime(source) {
            guard !source.files.isEmpty else { return (url, []) }
            let models = RolandROM.scan(source.scratch)
            guard !models.isEmpty else { return (url, []) }
            var digest = SHA256()
            for file in source.files {
                try Task.checkCancellation()
                digest.update(data: try Data(contentsOf: file, options: .mappedIfSafe))
            }
            let id = digest.finalize().map { String(format: "%02x", $0) }.joined()
            let destination = root.appendingPathComponent(id, isDirectory: true)
            let fm = FileManager.default
            try fm.createDirectory(at: root, withIntermediateDirectories: true)
            if !fm.fileExists(atPath: destination.path) {
                try fm.moveItem(at: source.scratch, to: destination)
            }
            return (destination, RolandROM.scan(destination))
        }
    }

    init(_ url: URL, mu: Bool, roland: Bool = false) throws {
        let fm = FileManager.default
        let root = scratch
        var result = [URL]()
        var remaining = 256 << 20
        var entries = 50000
        let sizes: Set<Int> = mu ? [59369, 4583144, 2097152, 4194304, 8388608]
                                 : [32768, 65536, 131072, 262144, 524288, 1048576]
        let accepted = roland ? sizes.union([2097152, 4194304, 8388608, 16777216, 33554432]) : sizes
        let invalid = CocoaError(.fileReadCorruptFile)
        func countEntry() throws {
            try Task.checkCancellation()
            entries -= 1
            if entries < 0 { throw invalid }
        }
        func archiveFiles(_ file: URL) throws {
            guard let reader = archive_read_new() else { throw invalid }
            defer { archive_read_free(reader) }
            archive_read_support_format_zip(reader)
            archive_read_support_format_7zip(reader)
            guard archive_read_open_filename(reader, file.path, 65536) == 0 else { throw invalid }
            var item: OpaquePointer?
            while true {
                let status = archive_read_next_header(reader, &item)
                if status == 1 { break } // ARCHIVE_EOF
                guard status == 0, let entry = item else { throw invalid }
                try countEntry()
                let size = Int(archive_entry_size(entry))
                guard archive_entry_filetype(entry) == S_IFREG, archive_entry_hardlink(entry) == nil,
                      accepted.contains(size), let raw = archive_entry_pathname(entry) else { continue }
                let path = String(cString: raw)
                let name = (path as NSString).lastPathComponent
                guard !path.hasPrefix("/"), !path.split(separator: "/").contains(".."),
                      !name.isEmpty, !name.hasPrefix("."), !name.contains("\\") else { continue }
                guard size <= remaining else { throw invalid }
                remaining -= size
                var data = Data(count: size)
                let read = data.withUnsafeMutableBytes { archive_read_data(reader, $0.baseAddress, size) }
                var extra: UInt8 = 0
                guard read == size, archive_read_data(reader, &extra, 1) == 0 else { throw invalid }
                // Never recreate archive paths, including links or duplicate names.
                let dir = root.appendingPathComponent(String(entries))
                try fm.createDirectory(at: dir, withIntermediateDirectories: true)
                let output = dir.appendingPathComponent(name)
                try data.write(to: output)
                result.append(output)
            }
        }
        let keys: [URLResourceKey] = [.isDirectoryKey, .isSymbolicLinkKey, .isRegularFileKey, .fileSizeKey]
        func collect(_ file: URL) throws {
            try countEntry()
            guard let info = try? file.resourceValues(forKeys: Set(keys)),
                  info.isSymbolicLink != true, info.isRegularFile == true else { return }
            if Self.extensions.contains(file.pathExtension.lowercased()) {
                let start = result.count
                do { try archiveFiles(file) }
                catch {
                    result.removeSubrange(start...)
                    if file == url || entries < 0 || Task.isCancelled { throw error }
                }
            } else if let size = info.fileSize, accepted.contains(size) {
                guard size <= remaining else { throw invalid }
                remaining -= size
                result.append(file)
            }
        }
        do {
            guard url.isFileURL else { throw invalid }
            let info = try url.resourceValues(forKeys: Set(keys))
            guard info.isSymbolicLink != true else { throw invalid }
            if info.isDirectory == true {
                guard let list = fm.enumerator(at: url, includingPropertiesForKeys: keys,
                    options: [.skipsHiddenFiles, .skipsPackageDescendants]) else { throw invalid }
                for case let file as URL in list { try collect(file) }
            } else {
                guard Self.extensions.contains(url.pathExtension.lowercased()) else { throw invalid }
                try collect(url)
            }
            files = result
        } catch {
            try? fm.removeItem(at: root)
            throw error
        }
    }
}
