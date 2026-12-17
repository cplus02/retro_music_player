// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import MidiEngineKit
@testable import MidiPlayerAppKit
import Testing

@Suite struct ROMSourceTests {
    @Test func nestedFolderAndArchive() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        let dir = root.appendingPathComponent("one/two")
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appendingPathComponent("sample.rom")
        try Data(repeating: 42, count: 65536).write(to: file)
        try fm.createSymbolicLink(at: dir.appendingPathComponent("link"), withDestinationURL: file)
        let zip = Process()
        zip.currentDirectoryURL = root
        zip.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
        zip.arguments = ["-qry", "one/archive.ZIP", "one/two"]
        try zip.run()
        zip.waitUntilExit()
        #expect(zip.terminationStatus == 0)
        let bad = dir.appendingPathComponent("broken.zip")
        try Data("not zip".utf8).write(to: bad)
        #expect(throws: Error.self) { try ROMSource(bad, mu: false) }
        var scratch: URL?
        do {
            let scan = try ROMSource(root, mu: false)
            #expect(scan.files.count == 2)
            scratch = scan.files.first { $0.resolvingSymlinksInPath() != file.resolvingSymlinksInPath() }
            #expect(scan.files.allSatisfy { $0.lastPathComponent == "sample.rom" })
        }
        #expect(!fm.fileExists(atPath: try #require(scratch).path))
        #expect(fm.fileExists(atPath: file.path))
    }

    @Test @MainActor func archivedMT32() async throws {
        guard let input = ProcessInfo.processInfo.environment["RMP_MT_ZIP"] else { return }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let library = MT32ROMLibrary(directory: root)
        let scan = try ROMSource(URL(fileURLWithPath: input), mu: false)
        defer { withExtendedLifetime(scan) {} }
        await library.inspectSelection(scan.files)
        let preview = try #require(library.preview)
        #expect(!preview.complete.isEmpty)
        try await library.importPreview()
        let reopened = MT32ROMLibrary(directory: root)
        await reopened.refresh()
        #expect(Set(reopened.inspection.complete.map(\.machineID)) == Set(preview.complete.map(\.machineID)))
    }

    @Test func yamahaSources() async throws {
        guard let input = ProcessInfo.processInfo.environment["RMP_MU_FIXTURES"] else { return }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        func load(_ name: String, into target: String) throws -> URL? {
            let scan = try ROMSource(URL(fileURLWithPath: input).appendingPathComponent(name), mu: true)
            return try withExtendedLifetime(scan) {
                try MIDIPlayerEngine.importMU2000ROM(files: scan.files, into: root.appendingPathComponent(target))
            }
        }
        #expect(try load("mu2r1_uw.zip", into: "combined") == nil)
        #expect(FileManager.default.fileExists(atPath: root.appendingPathComponent("combined/mu2000_flash.bin").path))
        for (name, target) in [("mu2000.7z", "combined"), ("mu2000.7z", "split"), ("MU-2000", "folder")] {
            let folder = try #require(try load(name, into: target))
            #expect(await MIDIPlayerEngine.validateMU2000ROM(at: folder))
        }
    }
}
