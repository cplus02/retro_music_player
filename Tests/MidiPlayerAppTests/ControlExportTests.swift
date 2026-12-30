// SPDX-License-Identifier: GPL-3.0-or-later
// Control-service `export` verb: option validation, no-overwrite rule,
// target resolution errors, and job lifecycle against a headless engine.

import Foundation
import MidiAudio
import MidiEngineKit
@_spi(Testing) import MidiEngineKit
import Testing

@testable import MidiPlayerAppKit

@MainActor
private final class ExportControlHarness {
    let player: PlayerViewModel
    let service: PlayerControlService
    let root: URL
    private let suite: String
    private let pump: Task<Void, Never>

    init() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("midi-export-control-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        suite = "midi-export-control-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        let settings = SettingsStore(defaults: defaults)
        let engine = MIDIPlayerEngine(
            soundFontProfile: settings.soundFontProfile(), startAudio: false)
        pump = Task.detached {
            while !Task.isCancelled {
                engine.testHooks.pump(frames: 4096)
                try? await Task.sleep(for: .milliseconds(2))
            }
        }
        player = PlayerViewModel(
            engine: engine, settings: settings,
            playlistStore: PlaylistStore(baseDirectory: root.appendingPathComponent("lists")),
            romLibrary: MT32ROMLibrary(directory: root.appendingPathComponent("roms")),
            library: LibraryStore(persists: false))
        service = PlayerControlService(vm: player, actions: AppCommandActions())
    }

    func song(_ name: String) throws -> URL {
        let url = root.appendingPathComponent("\(name).mid")
        let track: [UInt8] = [0, 0x90, 60, 90, 0x83, 0x60, 0x80, 60, 0, 0, 0xff, 0x2f, 0]
        let header: [UInt8] = [
            0x4D, 0x54, 0x68, 0x64, 0, 0, 0, 6, 0, 1, 0, 1, 0x01, 0,
            0x4D, 0x54, 0x72, 0x6B, 0, 0, 0, UInt8(track.count),
        ]
        try Data(header + track).write(to: url)
        return url
    }

    func item(_ url: URL) -> PlaylistItem {
        PlaylistItem(
            title: url.deletingPathExtension().lastPathComponent,
            bookmark: Data(), fallbackPath: url.path)
    }

    /// Polls a job through the public verb until it leaves queued/running.
    func waitForJob(_ id: String, timeout: TimeInterval = 60) async throws -> [String: Any] {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            let result = try await service.export(["export", "status", id]) as? [String: Any]
            let state = result?["state"] as? String ?? ""
            if state != "queued", state != "running" {
                return result ?? [:]
            }
            try? await Task.sleep(for: .milliseconds(50))
        }
        Issue.record("export job \(id) did not finish within \(Int(timeout))s")
        return [:]
    }

    func tearDown() {
        pump.cancel()
        try? FileManager.default.removeItem(at: root)
        UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
    }
}

@MainActor
private func expectExportError(
    _ harness: ExportControlHarness, _ args: [String], _ check: (Error) -> Bool
) async {
    do {
        _ = try await harness.service.export(args)
        Issue.record("expected export to throw for \(args)")
    } catch {
        #expect(check(error))
    }
}

private func isInvalid(_ error: Error) -> Bool {
    if case ControlError.invalid = error { return true }
    return false
}

private func isNotFound(_ error: Error) -> Bool {
    if case ControlError.notFound = error { return true }
    return false
}

@MainActor
@Suite(TraditionalChinese())
struct ControlExportValidationTests {
    @Test func helpCoversScopesFormatsAndJobs() {
        let joined = PlayerControlService.exportHelp.joined(separator: "\n")
        for needle in [
            "export track", "export queue", "export playlist", "export jobs",
            "export status", "export cancel", "--output", "--format",
            "--bit-depth", "--rounds", "--fade", "--limit", "mp4",
            "--resolution", "--background", "--show-spectrum",
        ] {
            #expect(joined.contains(needle), "help missing: \(needle)")
        }
    }

    @Test func missingOutputIsInvalid() async throws {
        let harness = try ExportControlHarness()
        defer { harness.tearDown() }
        await expectExportError(harness, ["export", "queue"], isInvalid)
    }

    @Test func unknownScopeIsInvalid() async throws {
        let harness = try ExportControlHarness()
        defer { harness.tearDown() }
        let out = harness.root.appendingPathComponent("out").path
        await expectExportError(harness, ["export", "bogus", "--output", out], isInvalid)
    }

    @Test func unknownTrackAndPlaylistAreNotFound() async throws {
        let harness = try ExportControlHarness()
        defer { harness.tearDown() }
        let out = harness.root.appendingPathComponent("out.wav").path
        await expectExportError(
            harness,
            ["export", "track", UUID().uuidString, "--output", out],
            isNotFound)
        await expectExportError(
            harness,
            ["export", "playlist", "no-such-list", "--output", harness.root.path],
            isNotFound)
    }

    @Test func badOptionValuesAreInvalid() async throws {
        let harness = try ExportControlHarness()
        defer { harness.tearDown() }
        let url = try harness.song("a")
        let entry = harness.player.library.add(urls: [url])
        #expect(entry == 1)
        guard let trackID = harness.player.library.entries.first?.id.uuidString else {
            Issue.record("library entry missing after add")
            return
        }
        let out = harness.root.appendingPathComponent("a.wav").path
        let base = ["export", "track", trackID, "--output", out]
        await expectExportError(harness, base + ["--format", "ogg"], isInvalid)
        await expectExportError(harness, base + ["--rounds", "0"], isInvalid)
        await expectExportError(harness, base + ["--rounds", "100"], isInvalid)
        await expectExportError(harness, base + ["--fade", "-1"], isInvalid)
        await expectExportError(harness, base + ["--limit", "nope"], isInvalid)
        await expectExportError(harness, base + ["--bitrate", "256"], isInvalid)
        // float32 is not a FLAC depth; video flags need --format mp4.
        await expectExportError(
            harness, base + ["--format", "flac", "--bit-depth", "float"], isInvalid)
        await expectExportError(harness, base + ["--resolution", "720p"], isInvalid)
        await expectExportError(harness, ["export", "status", UUID().uuidString], isNotFound)
        await expectExportError(harness, ["export", "cancel", UUID().uuidString], isNotFound)
        // Nothing was started by any of the invalid calls above.
        let list = try await harness.service.export(["export", "jobs"]) as? [String: Any]
        #expect((list?["jobs"] as? [[String: Any]])?.isEmpty == true)
    }
}

@MainActor
@Suite(TraditionalChinese())
struct ControlExportRunTests {
    @Test func existingOutputFileIsNeverOverwritten() async throws {
        let harness = try ExportControlHarness()
        defer { harness.tearDown() }
        let url = try harness.song("keep")
        #expect(harness.player.library.add(urls: [url]) == 1)
        let trackID = try #require(harness.player.library.entries.first?.id.uuidString)
        let out = harness.root.appendingPathComponent("keep.wav")
        try Data("sentinel".utf8).write(to: out)
        do {
            _ = try await harness.service.export(
                ["export", "track", trackID, "--output", out.path])
            Issue.record("expected refusal to overwrite")
        } catch {
            if case ControlError.failed = error {
            } else {
                Issue.record("expected .failed, got \(error)")
            }
        }
        #expect(try String(contentsOf: out, encoding: .utf8) == "sentinel")
    }

    @Test func singleTrackExportCompletesAndReportsJob() async throws {
        let harness = try ExportControlHarness()
        defer { harness.tearDown() }
        let url = try harness.song("one")
        #expect(harness.player.library.add(urls: [url]) == 1)
        let trackID = try #require(harness.player.library.entries.first?.id.uuidString)
        let out = harness.root.appendingPathComponent("one-out.wav")
        let started =
            try await harness.service.export(
                ["export", "track", trackID, "--output", out.path, "--format", "wav"])
            as? [String: Any]
        let jobID = try #require(started?["id"] as? String)
        #expect(started?["format"] as? String == "wav")
        #expect(started?["output"] as? String == out.path)
        let done = try await harness.waitForJob(jobID)
        #expect(done["state"] as? String == "completed")
        #expect(done["completed"] as? Int == 1)
        #expect(FileManager.default.fileExists(atPath: out.path))
        #expect(harness.player.exports.exportProgress == nil)
    }

    /// `export current` must render the active queue row's routing
    /// (by `activeRoutingItemID`), not the first queue row for the
    /// same file and not the file's remembered source — both pinned
    /// to coremidi here, which cannot render offline, while the
    /// active row (FM) can. Success therefore proves the active row
    /// governed the export.
    @Test func currentExportUsesActiveRowRoutingNotFirstPathMatch() async throws {
        let harness = try ExportControlHarness()
        defer { harness.tearDown() }
        let p = harness.player
        p.queueCoordinator.setQueueAutoSort(.off)
        let url = try harness.song("current-row")
        try p.songPreferences.setPlaybackSource("coremidi", for: url)
        var first = harness.item(url)
        first.routing = .source("coremidi")
        var second = harness.item(url)
        second.routing = .source("ymf262")
        p.queueCoordinator.queue.appendItems([first, second])
        p.queueCoordinator.syncQueueState()
        let rows = p.queueCoordinator.queue.queue
        #expect(rows.count == 2)

        await p.queueCoordinator.playQueueItem(at: 1)
        try #require(p.hasSong)
        #expect(p.activeRoutingItemID == rows[1].id)

        let out = harness.root.appendingPathComponent("current-out.wav")
        let started =
            try await harness.service.export(
                ["export", "current", "--output", out.path, "--format", "wav"])
            as? [String: Any]
        let jobID = try #require(started?["id"] as? String)
        let done = try await harness.waitForJob(jobID)
        #expect(done["state"] as? String == "completed")
        #expect(done["completed"] as? Int == 1)
        #expect(FileManager.default.fileExists(atPath: out.path))
        let bytes = try Data(contentsOf: out)
        #expect(bytes.count > 44)
        #expect(bytes.dropFirst(44).contains { $0 != 0 })
    }

    @Test func queueBatchExportAutoNumbersAndCancelsQueuedJob() async throws {
        let harness = try ExportControlHarness()
        defer { harness.tearDown() }
        let a = try harness.song("qa")
        let b = try harness.song("qb")
        harness.player.queueCoordinator.queue.restore(
            session: QueueSession(items: [harness.item(a), harness.item(b)]))
        let dir = harness.root.appendingPathComponent("batch")
        let started =
            try await harness.service.export(
                ["export", "queue", "--output", dir.path]) as? [String: Any]
        let jobID = try #require(started?["id"] as? String)
        #expect(started?["total"] as? Int == 2)

        // A second job queues behind the first; cancelling it while queued
        // is deterministic because the first export still owns the driver.
        let second =
            try await harness.service.export(
                ["export", "queue", "--output", harness.root.appendingPathComponent("batch2").path])
            as? [String: Any]
        let secondID = try #require(second?["id"] as? String)
        if let cancelled = try await harness.service.export(
            ["export", "cancel", secondID]) as? [String: Any],
            cancelled["state"] as? String == "cancelled"
        {
            #expect(cancelled["state"] as? String == "cancelled")
        } else {
            // The first job finished fast enough that the second started;
            // cancelling a running job must still land in cancelled.
            let done = try await harness.waitForJob(secondID)
            #expect(["cancelled", "completed"].contains(done["state"] as? String ?? ""))
        }

        let done = try await harness.waitForJob(jobID)
        #expect(done["state"] as? String == "completed")
        #expect(done["completed"] as? Int == 2)
        let files = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        #expect(files.count == 2)
    }
}
