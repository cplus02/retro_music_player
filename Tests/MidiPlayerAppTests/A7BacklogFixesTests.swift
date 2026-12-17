// SPDX-License-Identifier: GPL-3.0-or-later
// Regression tests for the A7 backlog fixes.

import Foundation
import MidiEngineKit
import Testing

@testable import MidiPlayerAppKit

@Suite struct A7BacklogFixesTests {

    private func tempDir() -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("a7-tests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func item(_ title: String, path: String? = nil) -> PlaylistItem {
        PlaylistItem(title: title, bookmark: Data(), fallbackPath: path ?? "/tmp/\(title).mid")
    }

    @Test @MainActor func shuffleWithRepeatOffStopsAfterAllSongs() {
        let c = PlaybackQueueCoordinator()
        c.forceLoad(PlaylistDocument(name: "S", items: (0..<5).map { item("s\($0)") }))
        c.play(at: 0)
        c.setShuffle(true)
        #expect(c.repeatMode == .off)

        var visited: [Int] = [0]
        while let nxt = c.nextIndex(auto: true) {
            visited.append(nxt)
            c.play(at: nxt)
            #expect(visited.count <= 5, "Shuffle with repeat off must stop after playing all songs")
        }
        #expect(Set(visited) == Set(0..<5))
        #expect(c.nextIndex(auto: true) == nil)
    }

    @Test @MainActor func shuffleWithRepeatAllRefillsAfterCycle() {
        let c = PlaybackQueueCoordinator()
        c.forceLoad(PlaylistDocument(name: "S", items: (0..<3).map { item("s\($0)") }))
        c.play(at: 0)
        c.cycleRepeat()  // off -> all
        c.setShuffle(true)

        var draws: [Int] = []
        for _ in 0..<6 {
            let nxt = c.nextIndex(auto: true)
            #expect(nxt != nil)
            if let nxt {
                draws.append(nxt)
                c.play(at: nxt)
            }
        }
        #expect(draws.count == 6)
    }

    @Test @MainActor func shuffleBagRemapsIndicesAfterRemove() {
        let c = PlaybackQueueCoordinator()
        c.forceLoad(PlaylistDocument(name: "Remap", items: ["A", "B", "C", "D", "E"].map { item($0) }))
        c.play(at: 0)
        c.setShuffle(true)

        // Draw first shuffled track to initialize the bag.
        let first = c.nextIndex(auto: false)
        #expect(first != nil && first != 0)
        c.play(at: first!)
        let firstTitle = c.queue[first!].title

        // Remove index 0 ("A") — shifts every remaining item index down by 1.
        c.remove(at: IndexSet(integer: 0))

        // Remaining unplayed items should be exactly the 3 titles other than "A" and firstTitle.
        let expectedRemaining = Set(["B", "C", "D", "E"]).subtracting([firstTitle])
        var playedTitles: Set<String> = []
        while let nxt = c.nextIndex(auto: true) {
            playedTitles.insert(c.queue[nxt].title)
            c.play(at: nxt)
        }
        #expect(playedTitles == expectedRemaining)
    }

    @Test @MainActor func autoAdvanceSkipsCorruptFile() async throws {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let badURL = dir.appendingPathComponent("corrupt.mid")
        let goodURL = dir.appendingPathComponent("good.mid")
        try Data("not-a-midi".utf8).write(to: badURL)
        try Data("MThd".utf8).write(to: goodURL)

        let store = PlaylistStore(baseDirectory: dir.appendingPathComponent("lists"))
        let settings = SettingsStore(defaults: UserDefaults(suiteName: "a7-\(UUID().uuidString)")!)
        let qc = QueueCoordinator(
            playlistStore: store,
            library: LibraryStore(directory: dir.appendingPathComponent("lib")),
            engine: MIDIPlayerEngine(soundFontProfile: settings.soundFontProfile(), startAudio: false),
            settings: settings,
            toasts: ToastCenter()
        )

        var loadedURL: URL?
        var playedCount = 0
        qc.hasSongProvider = { loadedURL != nil }
        qc.currentSongURLProvider = { loadedURL }
        qc.loadSongAction = { url in
            if url.lastPathComponent == "corrupt.mid" {
                loadedURL = nil  // simulate corrupt parse failure
            } else {
                loadedURL = url
            }
        }
        qc.playAction = { playedCount += 1 }

        qc.queue.forceLoad(PlaylistDocument(name: "Q", items: [
            item("start", path: dir.appendingPathComponent("start.mid").path),
            item("corrupt", path: badURL.path),
            item("good", path: goodURL.path),
        ]))
        qc.queue.play(at: 0)

        await qc.autoAdvance()
        #expect(loadedURL?.standardizedFileURL == goodURL.standardizedFileURL)
        #expect(playedCount == 1)
        #expect(qc.queue.currentIndex == 2)
    }

    @Test @MainActor func saveAndDeleteFailuresRecordToPersistenceHealth() throws {
        let dir = tempDir()
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dir.path)
            try? FileManager.default.removeItem(at: dir)
        }
        let health = PersistenceHealth()
        let store = PlaylistStore(baseDirectory: dir, health: health)
        let doc = store.createPlaylist(named: "LockMe", items: [])
        #expect(health.lastErrorBySource[.playlists] == nil)

        // Make directory read-only so save and delete both fail.
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: dir.path)
        var updated = doc
        updated.name = "ShouldFail"
        store.save(updated)
        #expect(health.lastErrorBySource[.playlists] != nil)

        health.recordSuccess(.playlists)
        #expect(health.lastErrorBySource[.playlists] == nil)
        store.delete(id: doc.id)
        #expect(health.lastErrorBySource[.playlists] != nil)
    }

    @Test @MainActor func flushSessionNowPersistsImmediately() {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = PlaylistStore(baseDirectory: dir.appendingPathComponent("lists"))
        let settings = SettingsStore(defaults: UserDefaults(suiteName: "a7-\(UUID().uuidString)")!)
        let qc = QueueCoordinator(
            playlistStore: store,
            library: LibraryStore(directory: dir.appendingPathComponent("lib")),
            engine: MIDIPlayerEngine(soundFontProfile: settings.soundFontProfile(), startAudio: false),
            settings: settings,
            toasts: ToastCenter()
        )
        qc.queue.forceLoad(PlaylistDocument(name: "Flush", items: [item("alpha"), item("beta")]))
        qc.queue.play(at: 1)
        qc.flushSessionNow()

        let loaded = store.loadSession()
        #expect(loaded?.items.map(\.title) == ["alpha", "beta"])
        #expect(loaded?.currentIndex == 1)
    }

    @Test @MainActor func m3uDecodesBig5AndShiftJIS() throws {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let big5Enc = String.Encoding(
            rawValue: CFStringConvertEncodingToNSStringEncoding(
                CFStringEncoding(CFStringEncodings.big5_HKSCS_1999.rawValue)))
        let big5Content = "#EXTM3U\n#EXTINF:120,測試曲目\n測試曲目.mid\n"
        let big5Data = try #require(big5Content.data(using: big5Enc))
        let big5Decoded = M3UCodec.decodeText(from: big5Data)
        #expect(big5Decoded.contains("測試曲目.mid"))

        let sjisContent = "#EXTM3U\n#EXTINF:90,テスト曲\nテスト曲.mid\n"
        let sjisData = try #require(sjisContent.data(using: .shiftJIS))
        let sjisDecoded = M3UCodec.decodeText(from: sjisData)
        #expect(sjisDecoded.contains("テスト曲.mid"))

        let m3uURL = dir.appendingPathComponent("big5.m3u")
        try big5Data.write(to: m3uURL)
        let store = PlaylistStore(baseDirectory: dir.appendingPathComponent("lists"))
        let imported = store.importM3U(from: m3uURL)
        #expect(imported.doc.items.count == 1)
        #expect(imported.doc.items.first?.title == "測試曲目")
    }

    @Test func planSystemOpenDeduplicatesRepeatedURLs() {
        let a = URL(fileURLWithPath: "/tmp/songA.mid")
        let aDup = URL(fileURLWithPath: "/tmp/./songA.mid")
        let b = URL(fileURLWithPath: "/tmp/songB.mid")
        let bad = URL(fileURLWithPath: "/tmp/notes.txt")
        let badDup = URL(fileURLWithPath: "/tmp/notes.txt")

        let plan = planSystemOpen(urls: [a, b, aDup, bad, badDup])
        #expect(plan.supported.map(\.lastPathComponent) == ["songA.mid", "songB.mid"])
        #expect(plan.skipped == 1)
    }

    @Test @MainActor func romRefreshAndInspectSelectionDoNotCancelEachOther() async {
        actor Gate {
            var continuations: [String: CheckedContinuation<MT32ROMInspection, Never>] = [:]
            func wait(_ key: String) async -> MT32ROMInspection {
                await withCheckedContinuation { continuations[key] = $0 }
            }
            func has(_ key: String) -> Bool { continuations[key] != nil }
            func resume(_ key: String, _ value: MT32ROMInspection) {
                continuations.removeValue(forKey: key)?.resume(returning: value)
            }
        }
        let gate = Gate()
        let managed = URL(fileURLWithPath: "/tmp/managed-rom-dir")
        let picked = URL(fileURLWithPath: "/tmp/picked-rom-dir")
        let lib = MT32ROMLibrary(directory: managed) { urls in
            let key = urls.first?.lastPathComponent ?? ""
            return await gate.wait(key)
        }

        let refreshTask = Task { await lib.refresh() }
        while !(await gate.has("managed-rom-dir")) { await Task.yield() }

        let previewTask = Task { await lib.inspectSelection([picked]) }
        while !(await gate.has("picked-rom-dir")) { await Task.yield() }

        await gate.resume("picked-rom-dir", MT32ROMInspection(unrecognized: [picked]))
        await previewTask.value
        await gate.resume("managed-rom-dir", MT32ROMInspection(unrecognized: [managed]))
        await refreshTask.value

        #expect(lib.preview?.unrecognized == [picked])
        #expect(lib.inspection.unrecognized == [managed])
    }
}
