// SPDX-License-Identifier: GPL-3.0-or-later
// Control layer `queue` verbs: list/add/next/move/remove/save/save-as/
// clear/undo/sort/relink/cleanup plus top-level repeat/shuffle/skip-short.
// Destructive verbs must require --yes and leave the queue untouched
// (and undoable) when unconfirmed.

import Foundation
import MidiEngineKit
@_spi(Testing) import MidiEngineKit
import Testing

@testable import MidiPlayerAppKit

@MainActor
final class ControlQueueHarness {
    let player: PlayerViewModel
    let service: PlayerControlService
    let root: URL
    private let suite: String
    private let pump: Task<Void, Never>

    init() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("midi-control-queue-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        suite = "midi-control-queue-\(UUID().uuidString)"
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
        player.queueCoordinator.setQueueAutoSort(.off)
    }

    private func minimalMIDI() -> Data {
        let track: [UInt8] = [0, 0x90, 60, 90, 0x83, 0x60, 0x80, 60, 0, 0, 0xff, 0x2f, 0]
        return Data(
            [
                0x4d, 0x54, 0x68, 0x64, 0, 0, 0, 6, 0, 0, 0, 1, 1, 0xe0,
                0x4d, 0x54, 0x72, 0x6b, 0, 0, 0, UInt8(track.count),
            ] + track)
    }

    func song(_ name: String) throws -> URL {
        let url = root.appendingPathComponent(name)
        try minimalMIDI().write(to: url)
        return url
    }

    /// Seeds the queue directly through the coordinator (fixture setup,
    /// not the surface under test).
    func seed(_ names: [String]) throws {
        player.queueCoordinator.appendToQueue(urls: try names.map { try song($0) })
    }

    var titles: [String] { player.queueCoordinator.queue.queue.map(\.title) }

    func tearDown() {
        pump.cancel()
        try? FileManager.default.removeItem(at: root)
        UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
    }
}

private func queueError(_ error: any Error) -> String {
    switch error {
    case ControlError.invalid(let message): return "invalid:\(message)"
    case ControlError.notFound(let message): return "notFound:\(message)"
    case ControlError.failed(let message): return "failed:\(message)"
    case ControlError.confirmation(let message): return "confirmation:\(message)"
    case ControlError.busy(let message): return "busy:\(message)"
    default: return "other:\(error)"
    }
}

@Suite("Control queue verbs") struct ControlQueueTests {
    @Test @MainActor func listReflectsSeededQueue() async throws {
        let h = try ControlQueueHarness()
        defer { h.tearDown() }
        try h.seed(["a.mid", "b.mid", "c.mid"])
        let result = try await h.service.queue(["queue", "list"]) as! [String: Any]
        #expect(result["count"] as? Int == 3)
        #expect(result["currentIndex"] as? Int == 1)
        #expect(result["shuffleEnabled"] as? Bool == false)
        #expect(result["repeatMode"] as? String == "off")
        let items = try #require(result["items"] as? [[String: Any]])
        #expect(items.map { $0["title"] as? String } == ["a", "b", "c"])
        #expect(items.map { $0["index"] as? Int } == [1, 2, 3])
    }

    @Test @MainActor func addByPathAndRejectsMissingFile() async throws {
        let h = try ControlQueueHarness()
        defer { h.tearDown() }
        let url = try h.song("new.mid")
        let result = try await h.service.queue(["add", url.path]) as! [String: Any]
        #expect(result["addedCount"] as? Int == 1)
        #expect(h.titles == ["new"])

        do {
            _ = try await h.service.queue(["add", "/nonexistent/nope.mid"])
            Issue.record("expected notFound")
        } catch {
            #expect(queueError(error).hasPrefix("notFound:"))
        }
        #expect(h.titles == ["new"])  // unchanged

        do {
            _ = try await h.service.queue(["add"])
            Issue.record("expected invalid")
        } catch {
            #expect(queueError(error).hasPrefix("invalid:"))
        }
    }

    @Test @MainActor func telemetryDetectsReorderWithoutTrackOrCountChange() async throws {
        let h = try ControlQueueHarness()
        defer { h.tearDown() }
        try h.seed(["a.mid", "b.mid", "c.mid"])
        let queue = h.player.queueCoordinator.queue
        queue.play(at: 0)
        let before = await h.service.telemetryDict()
        queue.move(from: IndexSet(integer: 2), to: 1)
        let after = await h.service.telemetryDict()
        #expect(h.titles == ["a", "c", "b"])
        #expect(before["queueIndex"] as? Int == after["queueIndex"] as? Int)
        #expect(before["queueRevision"] as? Int != after["queueRevision"] as? Int)
    }

    @Test @MainActor func nextAndMoveUseOneBasedIndexes() async throws {
        let h = try ControlQueueHarness()
        defer { h.tearDown() }
        try h.seed(["a.mid", "b.mid", "c.mid", "d.mid"])
        h.player.queueCoordinator.queue.play(at: 0)
        _ = try await h.service.queue(["next", "4"])
        #expect(h.titles == ["a", "d", "b", "c"])
        #expect(h.player.queueCoordinator.queue.currentItem?.title == "a")

        // Move position 4 -> position 2 (final position is what counts).
        _ = try await h.service.queue(["move", "4", "2"])
        #expect(h.titles == ["a", "c", "d", "b"])
        // And backward move to the front by id.
        let lastID = h.player.queueCoordinator.queue.queue[3].id.uuidString
        _ = try await h.service.queue(["move", lastID, "1"])
        #expect(h.titles == ["b", "a", "c", "d"])
        #expect(h.player.queueCoordinator.queue.currentItem?.title == "a")

        do {
            _ = try await h.service.queue(["move", "9", "1"])
            Issue.record("expected notFound")
        } catch {
            #expect(queueError(error).hasPrefix("notFound:"))
        }
        #expect(h.titles == ["b", "a", "c", "d"])  // unchanged
    }

    @Test @MainActor func removeRequiresYesThenUndoRestores() async throws {
        let h = try ControlQueueHarness()
        defer { h.tearDown() }
        try h.seed(["a.mid", "b.mid", "c.mid"])

        do {
            _ = try await h.service.queue(["remove", "2"])
            Issue.record("expected confirmation")
        } catch {
            #expect(queueError(error).hasPrefix("confirmation:"))
        }
        #expect(h.titles == ["a", "b", "c"])

        let result = try await h.service.queue(["remove", "2", "--yes"]) as! [String: Any]
        #expect(result["removedCount"] as? Int == 1)
        #expect(h.titles == ["a", "c"])

        _ = try await h.service.queue(["undo"])
        #expect(h.titles == ["a", "b", "c"])
    }

    @Test @MainActor func clearRequiresYesAndUndoRestoresAll() async throws {
        let h = try ControlQueueHarness()
        defer { h.tearDown() }
        try h.seed(["a.mid", "b.mid"])

        do {
            _ = try await h.service.queue(["clear"])
            Issue.record("expected confirmation")
        } catch {
            #expect(queueError(error).hasPrefix("confirmation:"))
        }
        #expect(h.titles == ["a", "b"])

        _ = try await h.service.queue(["clear", "--yes"])
        #expect(h.titles.isEmpty)

        _ = try await h.service.queue(["undo"])
        #expect(h.titles == ["a", "b"])
    }

    @Test @MainActor func undoWithoutHistoryFails() async throws {
        let h = try ControlQueueHarness()
        defer { h.tearDown() }
        do {
            _ = try await h.service.queue(["undo"])
            Issue.record("expected failed")
        } catch {
            #expect(queueError(error).hasPrefix("failed:"))
        }
    }

    @Test @MainActor func saveAsCreatesPlaylistAndClearsDirty() async throws {
        let h = try ControlQueueHarness()
        defer { h.tearDown() }
        try h.seed(["a.mid", "b.mid"])
        #expect(h.player.queueCoordinator.queue.isDirty)

        let result = try await h.service.queue(["queue", "save-as", "My List"]) as! [String: Any]
        #expect(result["savedListName"] as? String == "My List")
        #expect(result["isDirty"] as? Bool == false)
        let savedID = try #require(result["savedListID"] as? String)
        let doc = h.player.playlistStore.loadDocument(id: try #require(UUID(uuidString: savedID)))
        #expect(doc?.items.map(\.title) == ["a", "b"])

        // Plain save now writes back to the same list, still clean.
        _ = try await h.service.queue(["save"])
        #expect(!h.player.queueCoordinator.queue.isDirty)
    }

    @Test @MainActor func saveEmptyQueueFails() async throws {
        let h = try ControlQueueHarness()
        defer { h.tearDown() }
        do {
            _ = try await h.service.queue(["save"])
            Issue.record("expected failed")
        } catch {
            #expect(queueError(error).hasPrefix("failed:"))
        }
    }

    /// 目錄唯讀 → save-as 必須回報失敗，而且不能清掉 dirty
    /// 或把來源切到寫不出來的清單；連續兩次失敗也一樣
    /// （訊息完全相同，看不出變化）。
    @Test @MainActor func saveAsFailureKeepsQueueDirtyAndUnlinked() async throws {
        let h = try ControlQueueHarness()
        defer { h.tearDown() }
        try h.seed(["a.mid", "b.mid"])
        let lists = h.player.playlistStore.baseDirectory
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: lists.path)
        defer {
            try? FileManager.default.setAttributes(
                [.posixPermissions: 0o755], ofItemAtPath: lists.path)
        }

        for _ in 0..<2 {
            do {
                _ = try await h.service.playlist(["playlist", "create", "Locked", "--from-queue"])
                Issue.record("expected failed playlist creation")
            } catch {
                #expect(queueError(error).hasPrefix("failed:"))
            }
            do {
                _ = try await h.service.queue(["queue", "save-as", "Locked"])
                Issue.record("expected failed")
            } catch {
                #expect(queueError(error).hasPrefix("failed:"))
            }
            #expect(h.player.queueCoordinator.queue.isDirty)
            #expect(h.player.queueCoordinator.queue.sourceListID == nil)
            #expect(h.player.playlistStore.summaries.isEmpty)
        }

        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: lists.path)
        let result = try await h.service.queue(["queue", "save-as", "Locked"]) as! [String: Any]
        #expect(result["savedListName"] as? String == "Locked")
        #expect(result["isDirty"] as? Bool == false)
        #expect(h.player.queueCoordinator.queue.sourceListID != nil)
    }

    /// 已有來源清單時的儲存失敗：dirty 保留、來源不變、舊檔內容完好，
    /// 目錄恢復可寫後重試成功。
    @Test @MainActor func saveFailureKeepsDirtyAndKeepsSource() async throws {
        let h = try ControlQueueHarness()
        defer { h.tearDown() }
        try h.seed(["a.mid", "b.mid"])
        let saved = try await h.service.queue(["queue", "save-as", "L"]) as! [String: Any]
        let savedID = try #require(
            (saved["savedListID"] as? String).flatMap { UUID(uuidString: $0) })

        try h.seed(["c.mid"])
        #expect(h.player.queueCoordinator.queue.isDirty)

        let lists = h.player.playlistStore.baseDirectory
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: lists.path)
        defer {
            try? FileManager.default.setAttributes(
                [.posixPermissions: 0o755], ofItemAtPath: lists.path)
        }

        for _ in 0..<2 {
            do {
                _ = try await h.service.queue(["queue", "save"])
                Issue.record("expected failed")
            } catch {
                #expect(queueError(error).hasPrefix("failed:"))
            }
            #expect(h.player.queueCoordinator.queue.isDirty)
            #expect(h.player.queueCoordinator.queue.sourceListID == savedID)
        }
        #expect(h.player.playlistStore.loadDocument(id: savedID)?.items.map(\.title) == ["a", "b"])

        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: lists.path)
        let again = try await h.service.queue(["queue", "save"]) as! [String: Any]
        #expect(again["isDirty"] as? Bool == false)
        #expect(
            h.player.playlistStore.loadDocument(id: savedID)?.items.map(\.title) == ["a", "b", "c"])
    }

    @Test @MainActor func sortDescendingAndRejectsUnknownKey() async throws {
        let h = try ControlQueueHarness()
        defer { h.tearDown() }
        try h.seed(["apple.mid", "Cherry.mid", "banana.mid"])
        h.player.queueCoordinator.queue.play(at: 0)
        _ = try await h.service.queue(["sort", "desc"])
        #expect(h.titles == ["Cherry", "banana", "apple"])
        #expect(h.player.queueCoordinator.queue.currentItem?.title == "apple")

        do {
            _ = try await h.service.queue(["sort", "duration"])
            Issue.record("expected invalid")
        } catch {
            #expect(queueError(error).hasPrefix("invalid:"))
        }
        #expect(h.titles == ["Cherry", "banana", "apple"])
    }

    @Test @MainActor func relinkPointsItemAtExistingFile() async throws {
        let h = try ControlQueueHarness()
        defer { h.tearDown() }
        try h.seed(["a.mid", "b.mid"])
        let replacement = try h.song("replacement.mid")

        let result = try await h.service.queue(["relink", "2", replacement.path]) as! [String: Any]
        let item = try #require(result["item"] as? [String: Any])
        let path = try #require(item["path"] as? String)
        let inode =
            try FileManager.default.attributesOfItem(atPath: path)[.systemFileNumber] as? NSNumber
        let expected =
            try FileManager.default.attributesOfItem(atPath: replacement.path)[.systemFileNumber]
            as? NSNumber
        #expect(inode != nil && inode == expected)
        #expect(item["title"] as? String == "b")  // title kept
        #expect(item["missing"] as? Bool == false)

        do {
            _ = try await h.service.queue(["relink", "2", "/nonexistent/x.mid"])
            Issue.record("expected notFound")
        } catch {
            #expect(queueError(error).hasPrefix("notFound:"))
        }
    }

    @Test @MainActor func cleanupRequiresYesAndRemovesOnlyMissing() async throws {
        let h = try ControlQueueHarness()
        defer { h.tearDown() }
        try h.seed(["keep.mid"])
        let gone = h.root.appendingPathComponent("gone.mid")
        h.player.queueCoordinator.appendToQueue(urls: [gone])
        #expect(h.titles == ["keep", "gone"])

        do {
            _ = try await h.service.queue(["cleanup"])
            Issue.record("expected confirmation")
        } catch {
            #expect(queueError(error).hasPrefix("confirmation:"))
        }
        #expect(h.titles == ["keep", "gone"])

        let result = try await h.service.queue(["cleanup", "--yes"]) as! [String: Any]
        #expect(result["removedCount"] as? Int == 1)
        #expect(h.titles == ["keep"])
    }

    @Test @MainActor func repeatShuffleSkipShortTopLevel() async throws {
        let h = try ControlQueueHarness()
        defer { h.tearDown() }
        try h.seed(["a.mid"])

        var result = try await h.service.queue(["repeat"]) as! [String: Any]
        #expect(result["repeatMode"] as? String == "off")
        result = try await h.service.queue(["repeat", "all"]) as! [String: Any]
        #expect(result["repeatMode"] as? String == "all")
        #expect(h.player.queueCoordinator.queue.repeatMode == .all)
        result = try await h.service.queue(["repeat", "cycle"]) as! [String: Any]
        #expect(result["repeatMode"] as? String == "one")

        result = try await h.service.queue(["shuffle", "on"]) as! [String: Any]
        #expect(result["shuffleEnabled"] as? Bool == true)
        result = try await h.service.queue(["shuffle"]) as! [String: Any]
        #expect(result["shuffleEnabled"] as? Bool == true)
        result = try await h.service.queue(["shuffle", "toggle"]) as! [String: Any]
        #expect(result["shuffleEnabled"] as? Bool == false)

        result =
            try await h.service.queue(["skip-short", "on", "--threshold", "30"]) as! [String: Any]
        #expect(result["scope"] as? String == "session")
        #expect(
            h.player.settings.shortTrackSkip != h.player.queueCoordinator.effectiveShortTrackSkip)
        #expect(result["enabled"] as? Bool == true)
        #expect(result["thresholdSeconds"] as? Int == 30)
        #expect(result["minSeconds"] as? Int == ShortTrackSkipPreference.minThresholdSeconds)
        #expect(result["maxSeconds"] as? Int == ShortTrackSkipPreference.maxThresholdSeconds)
        result = try await h.service.queue(["skip-short", "off"]) as! [String: Any]
        #expect(result["enabled"] as? Bool == false)
        #expect(result["thresholdSeconds"] as? Int == 30)

        do {
            _ = try await h.service.queue(["skip-short", "--threshold", "0"])
            Issue.record("expected invalid")
        } catch {
            #expect(queueError(error).hasPrefix("invalid:"))
        }
        #expect(h.player.queueCoordinator.effectiveShortTrackSkip.thresholdSeconds == 30)
    }

    @Test @MainActor func queueDurationCountsEverySlotAndSeparatesUnknowns() async throws {
        let h = try ControlQueueHarness()
        defer { h.tearDown() }
        let qc = h.player.queueCoordinator
        func item(_ seconds: Double?) -> PlaylistItem {
            PlaylistItem(title: "same", bookmark: Data(), fallbackPath: "/tmp/same.mid",
                         durationSec: seconds)
        }

        #expect(qc.queueDuration.clock == "00:00")
        #expect(qc.queueDuration.unknownCount == 0)
        qc.queue.appendItems([item(nil), item(-1), item(.nan), item(.infinity)])
        #expect(qc.queueDuration.unknownCount == 4)
        qc.queue.appendItems([item(1800.75), item(0), item(1800.75)])
        qc.queue.play(at: 6)
        #expect(qc.queueDuration.clock == "1:00:01")
        #expect(qc.queueDuration.unknownCount == 4)
        let result = try await h.service.queue(["queue", "list"]) as! [String: Any]
        #expect(result["knownDurationSeconds"] as? Double == 3601.5)
        #expect(result["unknownDurationCount"] as? Int == 4)

        qc.queue.remove(at: IndexSet(integer: 4))
        #expect(qc.queueDuration.clock == "30:00")
        qc.queue.clear()
        #expect(qc.queueDuration.clock == "00:00")
        #expect(qc.queueDuration.unknownCount == 0)
    }

    @Test @MainActor func queueListReportsIsSkippedShort() async throws {
        let h = try ControlQueueHarness()
        defer { h.tearDown() }
        let qc = h.player.queueCoordinator
        func item(_ title: String, _ duration: Double?) -> PlaylistItem {
            PlaylistItem(
                id: UUID(), title: title, bookmark: Data(),
                fallbackPath: "/tmp/\(title).mid", durationSec: duration)
        }
        qc.queue.appendItems([item("short", 10), item("long", 100), item("neg", -5)])
        qc.queue.play(at: 1)
        qc.syncQueueState()
        _ = try await h.service.queue(["skip-short", "on", "--threshold", "10"])

        var result = try await h.service.queue(["queue", "list"]) as! [String: Any]
        var items = try #require(result["items"] as? [[String: Any]])
        // Non-current known-short track is flagged; current and negative
        // (ignored, no library fallback hit) are not.
        #expect(items.map { $0["isSkippedShort"] as? Bool } == [true, false, false])

        // Making the short track current excludes it.
        qc.queue.play(at: 0)
        qc.syncQueueState()
        result = try await h.service.queue(["queue", "list"]) as! [String: Any]
        items = try #require(result["items"] as? [[String: Any]])
        #expect(items.map { $0["isSkippedShort"] as? Bool } == [false, false, false])

        // Disabled preference flags nothing.
        _ = try await h.service.queue(["skip-short", "off"])
        result = try await h.service.queue(["queue", "list"]) as! [String: Any]
        items = try #require(result["items"] as? [[String: Any]])
        #expect(items.map { $0["isSkippedShort"] as? Bool } == [false, false, false])
    }

    @Test @MainActor func unknownSubcommandAndBadIndexAreErrors() async throws {
        let h = try ControlQueueHarness()
        defer { h.tearDown() }
        try h.seed(["a.mid"])

        do {
            _ = try await h.service.queue(["bogus"])
            Issue.record("expected invalid")
        } catch {
            #expect(queueError(error).hasPrefix("invalid:"))
        }
        do {
            _ = try await h.service.queue(["next", "banana"])
            Issue.record("expected invalid")
        } catch {
            #expect(queueError(error).hasPrefix("invalid:"))
        }
        do {
            _ = try await h.service.queue(["remove", "5", "--yes"])
            Issue.record("expected notFound")
        } catch {
            #expect(queueError(error).hasPrefix("notFound:"))
        }
        #expect(h.titles == ["a"])  // untouched by every failure above
    }
}
