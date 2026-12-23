// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import MidiEngineKit
@testable import MidiPlayerAppKit
import Testing

@Suite struct ROMSourceTests {
    @Test func rolandArchiveValidatesAndPersistsOnlyCompleteSets() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let bad = root.appendingPathComponent("bad.zip")
        try Data([0, 1, 2]).write(to: bad)
        let target = root.appendingPathComponent("import")
        #expect(throws: Error.self) { try ROMSource.resolveRoland(bad, into: target) }
        #expect(!FileManager.default.fileExists(atPath: target.path))
        guard let input = ProcessInfo.processInfo.environment["RMP_ROLAND_ARCHIVE"] else { return }
        let archive = URL(fileURLWithPath: input)
        let (url, keys) = try ROMSource.resolveRoland(archive, into: target)
        #expect(!keys.isEmpty)
        #expect(RolandROM.scan(url) == keys)
        #expect(try ROMSource.resolveRoland(archive, into: target).0 == url)
        #expect(try FileManager.default.contentsOfDirectory(atPath: target.path).count == 1)
    }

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

    /// The view-model forwarder owns the MU-2000 resolve path now (views
    /// must not call the engine directly): an empty folder is neither a
    /// validated in-place set nor importable, so it throws.
    @Test @MainActor func resolveMU2000ROMRejectsEmptyFolder() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        try fm.createDirectory(at: root.appendingPathComponent("empty"), withIntermediateDirectories: true)
        let suite = "midi-mu2000-resolve-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = SettingsStore(defaults: defaults)
        let engine = MIDIPlayerEngine(
            soundFontProfile: settings.soundFontProfile(), startAudio: false)
        let player = PlayerViewModel(
            engine: engine, settings: settings,
            playlistStore: PlaylistStore(baseDirectory: root.appendingPathComponent("lists")),
            romLibrary: MT32ROMLibrary(directory: root.appendingPathComponent("roms")))
        await #expect(throws: Error.self) {
            _ = try await player.resolveMU2000ROM(
                at: root.appendingPathComponent("empty"),
                into: root.appendingPathComponent("Imported"))
        }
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
