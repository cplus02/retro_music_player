// SPDX-License-Identifier: GPL-3.0-or-later
import CryptoKit
import Foundation
import MidiEngineKit
import MidiPlayerAppKit
import Testing

private actor ScanGate {
    var pending: [String: CheckedContinuation<MT32ROMInspection, Never>] = [:]
    func scan(_ urls: [URL]) async -> MT32ROMInspection {
        await withCheckedContinuation { pending[urls[0].lastPathComponent] = $0 }
    }
    func has(_ key: String) -> Bool { pending[key] != nil }
    func finish(_ key: String, result: MT32ROMInspection) {
        pending.removeValue(forKey: key)?.resume(returning: result)
    }
}

@Suite struct MT32ROMLibraryTests {
    @Test @MainActor func importFolderIfROMsProvided() async throws {
        guard let path = ProcessInfo.processInfo.environment["MIDI_PLAYER_MT32_ROM"] else { return }
        let source = URL(fileURLWithPath: path, isDirectory: true)
        let managed = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: managed) }
        let library = MT32ROMLibrary(directory: managed)
        await library.inspectSelection([source])
        let preview = try #require(library.preview)
        guard !preview.identifiedFiles.isEmpty else { return }
        library.discardPreview()
        #expect(!FileManager.default.fileExists(atPath: managed.path))
        await library.inspectSelection([source])
        try await library.importPreview()
        #expect(library.preview == nil)
        let reopened = MT32ROMLibrary(directory: managed)
        await reopened.refresh()
        #expect(Set(reopened.inspection.identifiedFiles.map(\.sha1)) == Set(preview.identifiedFiles.map(\.sha1)))
        #expect(Set(reopened.inspection.complete.map(\.machineID)) == Set(preview.complete.map(\.machineID)))
    }

    @Test @MainActor func folderPreviewAndCancelLeaveLibraryUntouched() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("unknown.rom")
        try Data("invalid".utf8).write(to: file)
        let managed = folder.appendingPathComponent("managed")
        let library = MT32ROMLibrary(directory: managed)
        await library.inspectSelection([folder])
        #expect(library.preview?.unrecognized.map(\.lastPathComponent) == ["unknown.rom"])
        #expect(library.preview?.identifiedFiles.isEmpty == true)
        library.discardPreview()
        #expect(library.preview == nil)
        #expect(!FileManager.default.fileExists(atPath: managed.path))
    }

    @Test @MainActor func latestSelectionWins() async {
        let gate = ScanGate()
        let library = MT32ROMLibrary(scanner: { await gate.scan($0) })
        let a = URL(fileURLWithPath: "/tmp/A")
        let b = URL(fileURLWithPath: "/tmp/B")
        let first = Task { await library.inspectSelection([a]) }
        while !(await gate.has("A")) { await Task.yield() }
        let second = Task { await library.inspectSelection([b]) }
        while !(await gate.has("B")) { await Task.yield() }
        await gate.finish("B", result: MT32ROMInspection(unrecognized: [b]))
        await second.value
        await gate.finish("A", result: MT32ROMInspection(unrecognized: [a]))
        await first.value
        #expect(library.preview?.unrecognized == [b])
    }

    @Test @MainActor func importsOnlyRecognizedContentByHash() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("same.rom")
        let data = Data("user-owned test data".utf8)
        try data.write(to: source)
        let hash = Insecure.SHA1.hash(data: data).map { String(format: "%02x", $0) }.joined()
        let result = MT32ROMInspection(
            identifiedFiles: [.init(sourceURL: source, sha1: hash, matchedMachineIDs: ["test"])],
            unrecognized: [root.appendingPathComponent("bad")])
        let secondDir = root.appendingPathComponent("second")
        try FileManager.default.createDirectory(at: secondDir, withIntermediateDirectories: true)
        let second = secondDir.appendingPathComponent("same.rom")
        let otherData = Data("other version".utf8)
        try otherData.write(to: second)
        let otherHash = Insecure.SHA1.hash(data: otherData).map { String(format: "%02x", $0) }
            .joined()
        let otherResult = MT32ROMInspection(identifiedFiles: [
            .init(sourceURL: second, sha1: otherHash, matchedMachineIDs: ["test"])
        ])
        let library = MT32ROMLibrary(
            directory: root.appendingPathComponent("managed"),
            scanner: { urls in
                if urls == [source] { return result }
                if urls == [second] { return otherResult }
                return MT32ROMInspection()
            })
        await library.inspectSelection([source])
        try await library.importPreview()
        await library.inspectSelection([source])
        try await library.importPreview()
        await library.inspectSelection([second])
        try await library.importPreview()
        let names = try FileManager.default.contentsOfDirectory(atPath: library.directory.path)
        #expect(Set(names) == Set([hash + ".rom", otherHash + ".rom"]))
    }

    @Test @MainActor func migratesLegacyDirectoryOnce() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let legacy = root.appendingPathComponent("legacy")
        try FileManager.default.createDirectory(at: legacy, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = legacy.appendingPathComponent("control.rom")
        let data = Data("mock user ROM".utf8)
        try data.write(to: source)
        let hash = Insecure.SHA1.hash(data: data).map { String(format: "%02x", $0) }.joined()
        let suite = "rom-migration-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = SettingsStore(defaults: defaults)
        settings.mt32ROMDirectory = legacy
        let library = MT32ROMLibrary(
            directory: root.appendingPathComponent("managed"),
            scanner: { urls in
                urls.first?.standardizedFileURL.path == legacy.standardizedFileURL.path
                    ? MT32ROMInspection(identifiedFiles: [
                        .init(sourceURL: source, sha1: hash, matchedMachineIDs: ["test"])
                    ]) : MT32ROMInspection()
            })
        let engine = MIDIPlayerEngine(
            soundFontProfile: settings.soundFontProfile(), startAudio: false)
        let player = PlayerViewModel(
            engine: engine, settings: settings,
            playlistStore: PlaylistStore(baseDirectory: root.appendingPathComponent("lists")),
            romLibrary: library)
        await player.ensureROMLibraryReady()
        #expect(settings.mt32ROMDirectory == nil)
        #expect(
            try Data(contentsOf: library.directory.appendingPathComponent(hash + ".rom")) == data)
        #expect(FileManager.default.fileExists(atPath: source.path))
    }

    @Test @MainActor func keepsHalfUntilOtherHalfArrives() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let control = root.appendingPathComponent("control.rom")
        let pcm = root.appendingPathComponent("pcm.rom")
        let controlData = Data("mock control".utf8)
        let pcmData = Data("mock pcm".utf8)
        try controlData.write(to: control)
        try pcmData.write(to: pcm)
        let controlHash = Insecure.SHA1.hash(data: controlData).map { String(format: "%02x", $0) }
            .joined()
        let pcmHash = Insecure.SHA1.hash(data: pcmData).map { String(format: "%02x", $0) }.joined()
        let managed = root.appendingPathComponent("managed")
        let library = MT32ROMLibrary(
            directory: managed,
            scanner: { urls in
                if urls.first?.lastPathComponent == "control.rom" {
                    return MT32ROMInspection(identifiedFiles: [
                        .init(sourceURL: control, sha1: controlHash, matchedMachineIDs: ["test"])
                    ])
                }
                if urls.first?.lastPathComponent == "pcm.rom" {
                    return MT32ROMInspection(identifiedFiles: [
                        .init(sourceURL: pcm, sha1: pcmHash, matchedMachineIDs: ["test"])
                    ])
                }
                let hasControl = FileManager.default.fileExists(
                    atPath: managed.appendingPathComponent(controlHash + ".rom").path)
                let hasPCM = FileManager.default.fileExists(
                    atPath: managed.appendingPathComponent(pcmHash + ".rom").path)
                if hasControl && hasPCM {
                    return MT32ROMInspection(complete: [
                        .init(
                            machineID: "test", family: .unknown, controlDescription: "Control",
                            pcmDescription: "PCM", controlSHA1: controlHash, pcmSHA1: pcmHash)
                    ])
                }
                return hasControl
                    ? MT32ROMInspection(incomplete: [
                        .init(machineID: "test", family: .unknown, hasControl: true, hasPCM: false)
                    ]) : MT32ROMInspection()
            })
        await library.inspectSelection([control])
        try await library.importPreview()
        #expect(library.inspection.incomplete.first?.missing == .pcm)
        await library.inspectSelection([pcm])
        try await library.importPreview()
        #expect(library.inspection.complete.first?.machineID == "test")
        #expect(library.inspection.incomplete.isEmpty)
    }
}
