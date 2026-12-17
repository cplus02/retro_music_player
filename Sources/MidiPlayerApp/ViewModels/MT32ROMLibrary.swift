// SPDX-License-Identifier: GPL-3.0-or-later
import CryptoKit
import Foundation
import MidiEngineKit

/// User-supplied ROMs only. Scanning never writes, and importing never downloads.
@MainActor @Observable
public final class MT32ROMLibrary {
    public typealias Scanner = @Sendable ([URL]) async -> MT32ROMInspection
    public let directory: URL
    public private(set) var inspection = MT32ROMInspection()
    public private(set) var preview: MT32ROMInspection?
    private var refreshGeneration: UInt64 = 0
    private var previewGeneration: UInt64 = 0
    public var generation: UInt64 { refreshGeneration &+ previewGeneration }
    private let scan: Scanner

    public init(
        directory: URL? = nil,
        scanner: @escaping Scanner = { urls in
            await MIDIPlayerEngine.inspectMT32ROMs(at: urls)
        }
    ) {
        self.directory =
            directory
            ?? AppPaths.applicationSupportDirectory
            .appendingPathComponent("MIDIPlayer/MT32ROMs", isDirectory: true)
        self.scan = scanner
    }

    public func prepare() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    public func refresh() async {
        refreshGeneration &+= 1
        let current = refreshGeneration
        let result = await scan([directory])
        guard current == refreshGeneration else { return }
        inspection = result
    }

    public func inspectSelection(_ urls: [URL]) async {
        previewGeneration &+= 1
        let current = previewGeneration
        preview = nil
        let result = await scan(urls)
        guard current == previewGeneration else { return }
        preview = result
    }

    /// Hash is rechecked immediately before the atomic write, preventing a
    /// changed source from entering the library under a false identity.
    public func importPreview() async throws {
        guard let preview else { return }
        try prepare()
        for file in preview.identifiedFiles {
            let data = try Data(contentsOf: file.sourceURL)
            let hash = Insecure.SHA1.hash(data: data).map { String(format: "%02x", $0) }.joined()
            guard hash == file.sha1, hash.count == 40 else {
                throw CocoaError(.fileReadCorruptFile)
            }
            let destination = directory.appendingPathComponent(hash + ".rom")
            if FileManager.default.fileExists(atPath: destination.path) {
                let existing = try Data(contentsOf: destination)
                let existingHash = Insecure.SHA1.hash(data: existing).map {
                    String(format: "%02x", $0)
                }.joined()
                guard existingHash == hash else { throw CocoaError(.fileReadCorruptFile) }
            } else {
                let temporary = directory.appendingPathComponent(".\(UUID().uuidString).tmp")
                defer { try? FileManager.default.removeItem(at: temporary) }
                try data.write(to: temporary, options: .atomic)
                do { try FileManager.default.moveItem(at: temporary, to: destination) } catch {
                    guard let concurrent = try? Data(contentsOf: destination),
                        Insecure.SHA1.hash(data: concurrent).map({ String(format: "%02x", $0) })
                            .joined() == hash
                    else { throw error }
                }
            }
        }
        self.preview = nil
        await refresh()
    }

    public func discardPreview() {
        previewGeneration &+= 1
        preview = nil
    }
}
