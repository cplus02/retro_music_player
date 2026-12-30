// SPDX-License-Identifier: GPL-3.0-or-later
// Per-item routing (PlayerViewModel + SynthTrackCatalog): copies of one
// file in the lists and the queue carry independent UUIDs and routings.
// Switching standard -> source -> standard -> automatic on one copy must
// never overwrite another copy, a matched write must never touch the
// legacy per-file preference, and the result must survive a reopen and
// list/queue sorting. Orphans (no UUID match) keep the legacy file mode
// with last-setting-wins. Only the playing item applies live.

import Foundation
import MidiEngineKit
@_spi(Testing) import MidiEngineKit
import Testing

@testable import MidiPlayerAppKit

@Suite(TraditionalChinese()) struct ItemRoutingViewModelTests {
    private func tempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// Eight quarter notes at 480 ppq / default tempo: about 4 seconds.
    private func song(_ name: String, in dir: URL, basePitch: UInt8 = 60) throws -> URL {
        var track: [UInt8] = []
        for i in 0..<8 {
            track += [0, 0x90, UInt8(Int(basePitch) + i), 90, 0x83, 0x60, 0x80, UInt8(Int(basePitch) + i), 0]
        }
        track += [0, 0xff, 0x2f, 0]
        let midi = Data(
            [
                0x4d, 0x54, 0x68, 0x64, 0, 0, 0, 6, 0, 0, 0, 1, 0x01, 0xe0,
            ] + [0x4d, 0x54, 0x72, 0x6b, 0, 0, 0, UInt8(track.count)] + track)
        let url = dir.appendingPathComponent(name)
        try midi.write(to: url)
        return url
    }

    @MainActor private func wait(
        _ timeout: TimeInterval = 10, _ condition: @MainActor () -> Bool
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(30))
        }
        return condition()
    }

    private func waitLive(_ engine: MIDIPlayerEngine, equals id: BackendID) async -> Bool {
        for _ in 0..<300 {
            if await engine.liveBackendID() == id { return true }
            try? await Task.sleep(for: .milliseconds(30))
        }
        return false
    }

    private func waitLiveNot(_ engine: MIDIPlayerEngine, equals id: BackendID) async -> Bool {
        // Long deadline: engine loads can crawl when many heavy suites
        // run in parallel on a saturated machine.
        for _ in 0..<1000 {
            if await engine.liveBackendID() != id { return true }
            try? await Task.sleep(for: .milliseconds(30))
        }
        return false
    }

    @MainActor private func makePlayer(
        songPreferences: SongPreferencesStore, root: URL
    ) throws -> (PlayerViewModel, MIDIPlayerEngine, SettingsStore) {
        let suite = "item-routing-vm-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        let settings = SettingsStore(defaults: defaults)
        let engine = MIDIPlayerEngine(
            soundFontProfile: settings.soundFontProfile(), startAudio: false)
        let player = PlayerViewModel(
            engine: engine, settings: settings,
            playlistStore: PlaylistStore(baseDirectory: root.appendingPathComponent("lists")),
            romLibrary: MT32ROMLibrary(directory: root.appendingPathComponent("roms")),
            songPreferences: songPreferences)
        return (player, engine, settings)
    }

    private func startPump(_ engine: MIDIPlayerEngine) -> Task<Void, Never> {
        Task.detached {
            while !Task.isCancelled {
                engine.testHooks.pump(frames: 512)
                try? await Task.sleep(for: .milliseconds(2))
            }
        }
    }

    private func routedItem(title: String, path: String, routing: ItemRouting?) -> PlaylistItem {
        var item = PlaylistItem(title: title, bookmark: Data(), fallbackPath: path)
        item.routing = routing
        return item
    }

    // MARK: - Pure catalog split

    @Test func catalogSplitsSameFileByEffectiveRouting() {
        let std = routedItem(title: "Same", path: "/m/same.mid", routing: .standard(.gs))
        let stdCopy = routedItem(title: "Same", path: "/m/same.mid", routing: .standard(.gs))
        let src = routedItem(title: "Same", path: "/m/same.mid", routing: .source("ymf262"))
        let auto = routedItem(title: "Same", path: "/m/same.mid", routing: .automatic)
        let legacy = routedItem(title: "Same", path: "/m/same.mid", routing: nil)
        let entries = SynthTrackCatalog.build(
            playlists: [
                PlaylistDocument(name: "L1", items: [std]),
                PlaylistDocument(name: "L2", items: [src, legacy]),
            ],
            queue: [stdCopy, auto], inspectedByPath: [:],
            overridesByPath: ["/m/same.mid": .mt32],
            playbackSourcesByPath: ["/m/same.mid": "coremidi"])
        // Four distinct effective routings; the two GS copies merge.
        #expect(entries.count == 4)
        let gs = entries.first { $0.item.routing == .standard(.gs) }
        #expect(gs?.category == .gs)
        #expect(gs?.id == std.id)
        #expect(gs?.sourceNames == ["L1", SynthTrackCatalog.queueSourceName])
        // Legacy copy resolves through the file caches, source first, so
        // the MT-32 file standard must not surface as its category.
        let legacyEntry = entries.first { $0.id == legacy.id }
        #expect(legacyEntry != nil)
        #expect(legacyEntry?.category == .unidentified)
        // Explicit automatic never falls back to the legacy values either.
        #expect(entries.first { $0.id == auto.id }?.category == .unidentified)
        #expect(entries.first { $0.id == src.id } != nil)
    }

    // MARK: - End to end

    @Test @MainActor func sameFileCopiesSwitchIndependentlyAndSurviveReopenAndSort() async throws {
        let music = try tempDir()
        let url = try song("same.mid", in: music)
        let pathKey = SynthTrackCatalog.normalizedPath(url.path)
        let prefs = SongPreferencesStore.inMemory()
        // Legacy per-file values exist from before: nil-routing copies
        // resolve source-first, and matched writes must not touch these.
        try prefs.setStandardOverride(.xg, for: url)
        try prefs.setPlaybackSource("ymf262", for: url)

        let root = try tempDir()
        let (player, _, _) = try makePlayer(songPreferences: prefs, root: root)

        func titled(_ title: String, for file: URL = url) -> PlaylistItem {
            var item = player.playlistStore.makeItem(for: file)
            item.title = title
            return item
        }

        // Same file: two copies in list A, one in list B, one in the queue.
        let listA = player.playlistStore.createPlaylist(
            named: "List A", items: [titled("Alpha"), titled("Beta")])
        let listB = player.playlistStore.createPlaylist(
            named: "List B", items: [titled("Gamma")])
        player.queueCoordinator.queue.appendItems([titled("Delta")])
        player.queueCoordinator.syncQueueState()
        player.refreshSynthCatalog()

        func stored(_ listID: UUID, _ title: String) -> PlaylistItem? {
            player.playlistStore.loadDocument(id: listID)?
                .items.first { $0.title == title }
        }
        let a1 = try #require(stored(listA.id, "Alpha"))
        let a2 = try #require(stored(listA.id, "Beta"))
        let b = try #require(stored(listB.id, "Gamma"))
        let queuedDelta = try #require(
            player.queueCoordinator.queue.queue.first { $0.title == "Delta" })
        #expect(Set([a1.id, a2.id, b.id, queuedDelta.id]).count == 4)

        // Legacy state: source wins over standard for nil-routing copies.
        #expect(player.cachedRouting(for: a1) == .source("ymf262"))
        #expect(player.cachedRouting(for: a2) == .source("ymf262"))

        // Standard on A1 only.
        player.setStandardOverride(.gs, for: [a1])
        #expect(await wait { player.cachedRouting(for: a1) == .standard(.gs) })
        #expect(stored(listA.id, "Alpha")?.routing == .standard(.gs))
        #expect(stored(listA.id, "Beta")?.routing == nil)
        #expect(player.cachedRouting(for: a2) == .source("ymf262"))
        #expect(player.cachedRouting(for: b) == .source("ymf262"))
        #expect(player.cachedRouting(for: queuedDelta) == .source("ymf262"))
        // Matched writes never touch the per-file preference.
        #expect(prefs.standardOverride(for: url) == .xg)
        #expect(prefs.playbackSource(for: url) == "ymf262")
        // The catalog keeps the GS copy separate from the legacy copies.
        #expect(await wait {
            player.synthEntries.contains { $0.id == a1.id && $0.category == .gs }
        })
        #expect(player.synthEntries.filter { $0.normalizedPath == pathKey }.count == 2)

        // Device on A1 replaces the standard (last setting wins).
        player.setPlaybackSource("emu88", for: [a1])
        #expect(await wait { player.cachedRouting(for: a1) == .source("emu88") })
        #expect(stored(listA.id, "Alpha")?.routing == .source("emu88"))
        #expect(player.cachedRouting(for: a2) == .source("ymf262"))
        #expect(player.cachedRouting(for: b) == .source("ymf262"))
        #expect(prefs.standardOverride(for: url) == .xg)
        #expect(prefs.playbackSource(for: url) == "ymf262")

        // Standard again on A1 replaces the device.
        player.setStandardOverride(.mt32, for: [a1])
        #expect(await wait { player.cachedRouting(for: a1) == .standard(.mt32) })
        #expect(stored(listA.id, "Alpha")?.routing == .standard(.mt32))
        #expect(player.cachedRouting(for: a2) == .source("ymf262"))

        // Other copies move independently of A1 and of each other.
        player.setPlaybackSource("coremidi", for: [queuedDelta])
        #expect(await wait {
            player.queueCoordinator.queue.queue.first { $0.id == queuedDelta.id }?.routing
                == .source("coremidi")
        })
        player.setStandardOverride(.xg, for: [b])
        #expect(await wait { stored(listB.id, "Gamma")?.routing == .standard(.xg) })
        #expect(player.cachedRouting(for: a1) == .standard(.mt32))
        #expect(player.cachedRouting(for: a2) == .source("ymf262"))
        #expect(prefs.standardOverride(for: url) == .xg)
        #expect(prefs.playbackSource(for: url) == "ymf262")

        // Sort list A (Beta before Alpha) and the queue (Aardvark first),
        // flush the session, then reopen from disk: routing follows the
        // item UUID, not its position.
        player.playlistStore.moveItems(from: IndexSet(integer: 1), to: 0, in: listA.id)
        let otherURL = try song("other.mid", in: music, basePitch: 72)
        player.queueCoordinator.queue.appendItems([titled("Aardvark", for: otherURL)])
        player.queueCoordinator.queue.sort(by: .title)
        player.queueCoordinator.syncQueueState()
        player.queueCoordinator.flushSessionNow()

        let reopenedStore = PlaylistStore(
            baseDirectory: root.appendingPathComponent("lists"))
        let reopenedA = try #require(reopenedStore.loadDocument(id: listA.id))
        #expect(reopenedA.items.map(\.title) == ["Beta", "Alpha"])
        #expect(
            reopenedA.items.first { $0.title == "Alpha" }?.routing == .standard(.mt32))
        #expect(reopenedA.items.first { $0.title == "Beta" }?.routing == nil)
        let reopenedB = try #require(reopenedStore.loadDocument(id: listB.id))
        #expect(reopenedB.items.first { $0.title == "Gamma" }?.routing == .standard(.xg))
        let session = try #require(reopenedStore.loadSession())
        #expect(session.items.map(\.title) == ["Aardvark", "Delta"])
        #expect(
            session.items.first { $0.title == "Delta" }?.routing == .source("coremidi"))

        // Automatic on A1 is an explicit routing: it must not resurrect
        // the legacy per-file values, and must leave them (and the other
        // copies) untouched.
        player.setStandardOverride(nil, for: [a1])
        #expect(await wait { player.cachedRouting(for: a1) == .automatic })
        let automaticA1 = try #require(stored(listA.id, "Alpha"))
        #expect(automaticA1.routing == .automatic)
        #expect(ItemRouting.resolved(automaticA1, preferences: prefs) == .automatic)
        #expect(player.cachedRouting(for: a2) == .source("ymf262"))
        #expect(player.cachedRouting(for: b) == .standard(.xg))
        #expect(prefs.standardOverride(for: url) == .xg)
        #expect(prefs.playbackSource(for: url) == "ymf262")

        // A fresh view model over the same directory sees the same state.
        player.queueCoordinator.flushSessionNow()
        let (reopened, _, _) = try makePlayer(songPreferences: prefs, root: root)
        reopened.refreshSynthCatalog()
        #expect(reopened.cachedRouting(for: automaticA1) == .automatic)
        #expect(
            reopened.queueCoordinator.queue.queue.first { $0.title == "Delta" }?.routing
                == .source("coremidi"))
        #expect(
            reopened.synthEntries.filter { $0.normalizedPath == pathKey }.count >= 3)
    }

    @Test @MainActor func orphanItemKeepsLegacyFileModeLastWins() async throws {
        let music = try tempDir()
        let url = try song("orphan.mid", in: music)
        let prefs = SongPreferencesStore.inMemory()
        let (player, _, _) = try makePlayer(songPreferences: prefs, root: try tempDir())
        // Never added to any list or the queue: orphan by UUID.
        let orphan = player.playlistStore.makeItem(for: url)

        #expect(player.cachedRouting(for: orphan) == .automatic)

        player.setStandardOverride(.gs, for: [orphan])
        // Wait on the cache itself, not only the store: the apply task
        // writes the per-file store (detached) before it reflects the
        // write in the path caches, so the store can already read .gs
        // while cachedRouting still lags under parallel load.
        #expect(await wait {
            prefs.standardOverride(for: url) == .gs
                && player.cachedRouting(for: orphan) == .standard(.gs)
        })

        player.setPlaybackSource("ymf262", for: [orphan])
        #expect(await wait {
            prefs.playbackSource(for: url) == "ymf262"
                && prefs.standardOverride(for: url) == nil
                && player.cachedRouting(for: orphan) == .source("ymf262")
        })

        player.setPlaybackSource(nil, for: [orphan])
        #expect(await wait {
            prefs.playbackSource(for: url) == nil
                && player.cachedRouting(for: orphan) == .automatic
        })

        player.setStandardOverride(.mt32, for: [orphan])
        #expect(await wait {
            prefs.standardOverride(for: url) == .mt32
                && prefs.playbackSource(for: url) == nil
                && player.cachedRouting(for: orphan) == .standard(.mt32)
        })
    }

    @Test @MainActor func onlyActiveItemAppliesLive() async throws {
        let music = try tempDir()
        let url = try song("active.mid", in: music)
        let prefs = SongPreferencesStore.inMemory()
        let (player, engine, _) = try makePlayer(
            songPreferences: prefs, root: try tempDir())
        let pump = startPump(engine)
        defer { pump.cancel() }

        var firstDraft = player.playlistStore.makeItem(for: url)
        firstDraft.title = "First"
        var secondDraft = player.playlistStore.makeItem(for: url)
        secondDraft.title = "Second"
        player.queueCoordinator.queue.loadSingle(firstDraft)
        player.queueCoordinator.queue.appendItems([secondDraft])
        let queued = player.queueCoordinator.queue.queue
        try #require(queued.count == 2)
        let first = queued[0]
        let second = queued[1]
        #expect(first.id != second.id)

        _ = await player.queueCoordinator.playQueueItem(at: 0)
        try #require(player.hasSong, "load failed: \(player.toasts.toasts.map(\.text))")
        #expect(player.activeRoutingItemID == first.id)

        await player.transport.play()
        #expect(await wait { player.transport.playbackState == .playing })
        await player.transport.seek(to: 1.0)
        await player.transport.pause()
        #expect(await wait { player.transport.playbackState == .paused })
        #expect(await wait { abs(player.displaySeconds - 1.0) < 0.3 })

        // Same file, non-playing copy: stored, but the live song is untouched.
        player.setPlaybackSource("ymf262", for: [second])
        #expect(await wait { player.cachedRouting(for: second) == .source("ymf262") })
        try? await Task.sleep(for: .milliseconds(300))
        #expect(player.transport.songPlaybackSource == nil)
        #expect(player.transport.playbackState != .playing)

        // Playing copy: reloads in place, paused state and position kept.
        player.setPlaybackSource("ymf262", for: [first])
        #expect(await wait {
            player.hasSong && player.transport.songPlaybackSource == "ymf262"
                && abs(player.displaySeconds - 1.0) < 0.6
        })
        #expect(await waitLive(engine, equals: .ymf262))
        #expect(player.transport.playbackState != .playing)
        #expect(abs(player.displaySeconds - 1.0) < 0.6)

        // Standard on the non-playing copy does not apply live either.
        player.setStandardOverride(.gs, for: [second])
        #expect(await wait { player.cachedRouting(for: second) == .standard(.gs) })
        try? await Task.sleep(for: .milliseconds(300))
        #expect(player.transport.songStandardOverride == nil)

        // Standard on the playing copy applies live (no file write).
        // The source component changed, so this reloads in place: the
        // pinned ymf262 source is cleared instead of left winning
        // every engine rebuild behind the GS lock.
        player.setStandardOverride(.gs, for: [first])
        #expect(await wait {
            player.transport.songStandardOverride == .gs
                && player.transport.songPlaybackSource == nil
        })
        #expect(player.cachedRouting(for: first) == .standard(.gs))
        #expect(prefs.standardOverride(for: url) == nil)
        #expect(prefs.playbackSource(for: url) == nil)

        // An orphan copy of the same file must not match the playing
        // row by URL while a queue row governs the load: it writes the
        // legacy file preference only and leaves the live song alone.
        let orphan = player.playlistStore.makeItem(for: url)
        player.setPlaybackSource("emu88", for: [orphan])
        #expect(await wait { prefs.playbackSource(for: url) == "emu88" })
        try? await Task.sleep(for: .milliseconds(300))
        #expect(player.transport.songPlaybackSource == nil)
        #expect(player.transport.songStandardOverride == .gs)
        #expect(player.cachedRouting(for: first) == .standard(.gs))
    }

    /// Regression: switching the playing queue row from a pinned source
    /// to a standard must go through the complete old/new routing
    /// difference, not the producing-menu (toast) dimension. The old
    /// code answered a standard press with engine.setSongStandard only,
    /// so the loaded song's playbackBackend (ymf262) kept winning every
    /// rebuild and transport.songPlaybackSource stayed pinned. The
    /// source component changed (ymf262 -> nil), so the song must reload
    /// in place: source cleared, GS locked, backend no longer ymf262.
    /// A standard -> unavailable-source press is the mirror case: the
    /// invalid id must not collapse to "no source change" (nil == nil)
    /// and skip the reload. The untouched duplicate queue row and the
    /// per-file preferences must never change (matched routing lives
    /// on the item).
    @Test @MainActor func playingSourceToStandardReloadsAndInvalidSourceReloadsCleanly() async throws {
        let music = try tempDir()
        let url = try song("source-to-standard.mid", in: music)
        let prefs = SongPreferencesStore.inMemory()
        let (player, engine, _) = try makePlayer(
            songPreferences: prefs, root: try tempDir())
        let pump = startPump(engine)
        defer { pump.cancel() }

        var firstDraft = player.playlistStore.makeItem(for: url)
        firstDraft.title = "First"
        var secondDraft = player.playlistStore.makeItem(for: url)
        secondDraft.title = "Second"
        player.queueCoordinator.queue.loadSingle(firstDraft)
        player.queueCoordinator.queue.appendItems([secondDraft])
        let queued = player.queueCoordinator.queue.queue
        try #require(queued.count == 2)
        let first = queued[0]
        let second = queued[1]

        _ = await player.queueCoordinator.playQueueItem(at: 0)
        try #require(player.hasSong, "load failed: \(player.toasts.toasts.map(\.text))")
        #expect(player.activeRoutingItemID == first.id)

        // Playing queue row pinned to ymf262 (duplicate stays automatic).
        player.setPlaybackSource("ymf262", for: [first])
        #expect(await wait {
            player.hasSong && player.transport.songPlaybackSource == "ymf262"
        })
        #expect(await waitLive(engine, equals: .ymf262))
        #expect(player.cachedRouting(for: second) == .automatic)

        // Source -> GS standard on the playing row: reload in place.
        player.setStandardOverride(.gs, for: [first])
        #expect(await wait {
            player.hasSong && player.transport.songPlaybackSource == nil
                && player.transport.songStandardOverride == .gs
        })
        #expect(await waitLiveNot(engine, equals: .ymf262))
        #expect(player.cachedRouting(for: first) == .standard(.gs))
        #expect(player.cachedRouting(for: second) == .automatic)
        // Matched routing lives on the item: no per-file write.
        #expect(prefs.standardOverride(for: url) == nil)
        #expect(prefs.playbackSource(for: url) == nil)

        // Standard -> unavailable source: the source component appears
        // even though the id is not in the available catalog, so this
        // must reload too (verbatim pass, engine falls back, GS cleared).
        let invalid = "mt32:no_such_machine_9z"
        player.setPlaybackSource(invalid, for: [first])
        #expect(await wait {
            player.hasSong && player.transport.songPlaybackSource == invalid
                && player.transport.songPlaybackSourceFellBack
                && player.transport.songStandardOverride == nil
        })
        #expect(player.cachedRouting(for: second) == .automatic)

        // Explicit automatic clears the fallen-back source live as well.
        player.setPlaybackSource(nil, for: [first])
        #expect(await wait {
            player.hasSong && player.transport.songPlaybackSource == nil
                && !player.transport.songPlaybackSourceFellBack
                && player.transport.songStandardOverride == nil
        })
        #expect(player.cachedRouting(for: first) == .automatic)
        #expect(player.cachedRouting(for: second) == .automatic)
    }

    /// Now Playing 規格選單（NowPlayingStage 的 SongStandardMenu action）：
    /// 正在播放列已指定音源時，改規格必須走逐列 setStandardOverride
    /// （最後指定者生效：音源被清除、規格即時生效），不能走
    /// transport.setSongStandard——後者只寫逐檔規格且不清已載入的指定
    /// 音源。另一重複列與逐檔偏好都不變。
    @Test @MainActor func nowPlayingStandardMenuOnPlayingRowReplacesPinnedSource() async throws {
        let music = try tempDir()
        let url = try song("now-playing-menu.mid", in: music)
        let prefs = SongPreferencesStore.inMemory()
        let (player, engine, _) = try makePlayer(
            songPreferences: prefs, root: try tempDir())
        let pump = startPump(engine)
        defer { pump.cancel() }

        var firstDraft = player.playlistStore.makeItem(for: url)
        firstDraft.title = "First"
        var secondDraft = player.playlistStore.makeItem(for: url)
        secondDraft.title = "Second"
        player.queueCoordinator.queue.loadSingle(firstDraft)
        player.queueCoordinator.queue.appendItems([secondDraft])
        let queued = player.queueCoordinator.queue.queue
        try #require(queued.count == 2)
        let first = queued[0]
        let second = queued[1]

        _ = await player.queueCoordinator.playQueueItem(at: 0)
        try #require(player.hasSong, "load failed: \(player.toasts.toasts.map(\.text))")
        #expect(player.activeRoutingItemID == first.id)

        // 正在播放列指定音源（重複列保持自動）。
        player.setPlaybackSource("ymf262", for: [first])
        #expect(await wait {
            player.hasSong && player.transport.songPlaybackSource == "ymf262"
        })
        #expect(await waitLive(engine, equals: .ymf262))
        #expect(player.cachedRouting(for: second) == .automatic)

        // 用正在播放舞台的規格選單改規格（即選單 action 本體）。
        NowPlayingStage.selectStandard(.gs, shell: player)

        // 音源被清除、GS 生效並即時套用（原地重載，後端不再是 ymf262）。
        #expect(await wait {
            player.hasSong && player.transport.songPlaybackSource == nil
                && player.transport.songStandardOverride == .gs
        })
        #expect(await waitLiveNot(engine, equals: .ymf262))
        #expect(player.cachedRouting(for: first) == .standard(.gs))
        // 另一重複列不變，逐檔偏好也不寫入（不是逐檔 setSongStandard）。
        #expect(player.cachedRouting(for: second) == .automatic)
        #expect(
            player.queueCoordinator.queue.queue.first { $0.id == second.id }?.routing == nil)
        #expect(prefs.standardOverride(for: url) == nil)
        #expect(prefs.playbackSource(for: url) == nil)
    }

    /// Regression: rapid consecutive routing presses on the playing row
    /// are applied by separate async batches. A stale batch finishing
    /// after a newer press must compare against the latest UUID routing
    /// and back off instead of overwriting the live song with its own
    /// (older) setting.
    @Test @MainActor func rapidRoutingPressesOnPlayingItemDoNotOverwriteLatest() async throws {
        let music = try tempDir()
        let url = try song("rapid-presses.mid", in: music)
        let prefs = SongPreferencesStore.inMemory()
        let (player, engine, _) = try makePlayer(
            songPreferences: prefs, root: try tempDir())
        let pump = startPump(engine)
        defer { pump.cancel() }

        var firstDraft = player.playlistStore.makeItem(for: url)
        firstDraft.title = "First"
        var secondDraft = player.playlistStore.makeItem(for: url)
        secondDraft.title = "Second"
        player.queueCoordinator.queue.loadSingle(firstDraft)
        player.queueCoordinator.queue.appendItems([secondDraft])
        let queued = player.queueCoordinator.queue.queue
        try #require(queued.count == 2)
        let first = queued[0]
        let second = queued[1]

        _ = await player.queueCoordinator.playQueueItem(at: 0)
        try #require(player.hasSong, "load failed: \(player.toasts.toasts.map(\.text))")
        player.setPlaybackSource("ymf262", for: [first])
        #expect(await wait {
            player.hasSong && player.transport.songPlaybackSource == "ymf262"
        })
        #expect(await waitLive(engine, equals: .ymf262))

        // Back-to-back presses before any live apply runs: MT-32 is the
        // latest setting and must be the final live state.
        player.setStandardOverride(.gs, for: [first])
        player.setStandardOverride(.mt32, for: [first])
        #expect(await wait(30) {
            player.hasSong && player.transport.songPlaybackSource == nil
                && player.transport.songStandardOverride == .mt32
        })
        #expect(await waitLiveNot(engine, equals: .ymf262))
        // Any stale GS batch landing late must not overwrite MT-32.
        try? await Task.sleep(for: .milliseconds(500))
        #expect(player.transport.songStandardOverride == .mt32)
        #expect(player.transport.songPlaybackSource == nil)
        #expect(player.cachedRouting(for: first) == .standard(.mt32))
        #expect(player.cachedRouting(for: second) == .automatic)
        #expect(prefs.standardOverride(for: url) == nil)
        #expect(prefs.playbackSource(for: url) == nil)
    }

    @Test @MainActor func synthEntriesAppendAndPlayByRoutingNotPath() async throws {
        let music = try tempDir()
        let url = try song("two-routings.mid", in: music)
        let pathKey = SynthTrackCatalog.normalizedPath(url.path)
        let prefs = SongPreferencesStore.inMemory()
        let (player, engine, _) = try makePlayer(
            songPreferences: prefs, root: try tempDir())
        let pump = startPump(engine)
        defer { pump.cancel() }

        // Two copies of one file in one list, routed differently.
        var stdDraft = player.playlistStore.makeItem(for: url)
        stdDraft.title = "StdCopy"
        var srcDraft = player.playlistStore.makeItem(for: url)
        srcDraft.title = "SrcCopy"
        let list = player.playlistStore.createPlaylist(
            named: "Two Routings", items: [stdDraft, srcDraft])
        let stdItem = try #require(
            player.playlistStore.loadDocument(id: list.id)?.items.first { $0.title == "StdCopy" })
        let srcItem = try #require(
            player.playlistStore.loadDocument(id: list.id)?.items.first { $0.title == "SrcCopy" })
        player.setStandardOverride(.gs, for: [stdItem])
        #expect(await wait { player.cachedRouting(for: stdItem) == .standard(.gs) })
        player.setPlaybackSource("ymf262", for: [srcItem])
        #expect(await wait { player.cachedRouting(for: srcItem) == .source("ymf262") })
        player.refreshSynthCatalog()

        let entries = player.synthEntries.filter { $0.normalizedPath == pathKey }
        #expect(entries.count == 2)
        let stdEntry = try #require(entries.first { $0.item.routing == .standard(.gs) })
        let srcEntry = try #require(entries.first { $0.item.routing == .source("ymf262") })

        // Both entries append as their own queue rows, routings kept —
        // a URL round-trip would collapse them to one file setting.
        player.appendSynthEntriesToQueue([stdEntry, srcEntry])
        var queued = player.queueCoordinator.queue.queue
        #expect(queued.count == 2)
        #expect(queued.contains { $0.routing == .standard(.gs) })
        #expect(queued.contains { $0.routing == .source("ymf262") })
        #expect(queued[0].id != queued[1].id)

        // Re-appending the same entries is a no-op (already queued by
        // file+routing, even though the queue copies have fresh UUIDs).
        player.appendSynthEntriesToQueue([stdEntry, srcEntry])
        queued = player.queueCoordinator.queue.queue
        #expect(queued.count == 2)

        let queuedSrc = try #require(queued.first { $0.routing == .source("ymf262") })
        let queuedStd = try #require(queued.first { $0.routing == .standard(.gs) })

        // Playing the source entry jumps to its queue row, not the
        // other same-file row that happens to share the path.
        await player.playSynthEntry(srcEntry)
        try #require(player.hasSong)
        #expect(player.activeRoutingItemID == queuedSrc.id)
        #expect(player.transport.songPlaybackSource == "ymf262")

        await player.playSynthEntry(stdEntry)
        try #require(player.hasSong)
        #expect(player.activeRoutingItemID == queuedStd.id)
        #expect(player.transport.songStandardOverride == .gs)
        #expect(player.transport.songPlaybackSource == nil)
        // Playing from the catalog never writes the per-file preference.
        #expect(prefs.standardOverride(for: url) == nil)
        #expect(prefs.playbackSource(for: url) == nil)
    }
}
