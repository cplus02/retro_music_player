// SPDX-License-Identifier: GPL-3.0-or-later
// 逐曲音源（PlayerViewModel / TransportController）：批次寫入與快取、載入時
// 套用到該曲、全域不受影響、失效時提示但保留設定、即時切換保留位置與
// 暫停／播放狀態。

import Foundation
import MidiEngineKit
@_spi(Testing) import MidiEngineKit
import Testing

@testable import MidiPlayerAppKit

@Suite(TraditionalChinese()) struct PlaybackSourceViewModelTests {
    private func tempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// Eight quarter notes at 480 ppq / default tempo: about 4 seconds.
    /// `basePitch` must differ between songs that need distinct
    /// preferences: remembered sources are keyed by content hash, so
    /// byte-identical files would share one remembered source.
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

    @MainActor private func makePlayer(
        songPreferences: SongPreferencesStore, root: URL
    ) throws -> (PlayerViewModel, MIDIPlayerEngine, SettingsStore) {
        let suite = "playback-source-vm-\(UUID().uuidString)"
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
                // Small blocks: a 4096-frame Debug render can hold the
                // exclusive-render gate past a commit's bounded wait.
                engine.testHooks.pump(frames: 512)
                try? await Task.sleep(for: .milliseconds(2))
            }
        }
    }

    @Test @MainActor func batchSetterStoresAndCachesThenClears() async throws {
        let music = try tempDir()
        let url = try song("a.mid", in: music)
        let prefs = SongPreferencesStore.inMemory()
        let (player, _, _) = try makePlayer(songPreferences: prefs, root: try tempDir())
        let item = player.playlistStore.makeItem(for: url)

        #expect(player.playbackSource(for: item) == nil)
        player.setPlaybackSource("ymf262", for: [item])
        #expect(await wait { player.playbackSource(for: item) == "ymf262" })
        #expect(prefs.playbackSource(for: url) == "ymf262")

        player.setPlaybackSource(nil, for: [item])
        #expect(await wait { player.playbackSource(for: item) == nil })
        #expect(prefs.playbackSource(for: url) == nil)
    }

    @Test @MainActor func loadAppliesRememberedSourceOnlyToThatSong() async throws {
        let music = try tempDir()
        let first = try song("first.mid", in: music)
        let second = try song("second.mid", in: music, basePitch: 72)
        let prefs = SongPreferencesStore.inMemory()
        try prefs.setPlaybackSource("ymf262", for: first)
        let (player, engine, settings) = try makePlayer(
            songPreferences: prefs, root: try tempDir())
        let pump = startPump(engine)
        defer { pump.cancel() }

        await player.load(url: first)
        try #require(player.hasSong, "載歌失敗：\(player.toasts.toasts.map(\.text))")
        #expect(await engine.liveBackendID() == .ymf262)
        #expect(player.transport.songPlaybackSource == "ymf262")
        #expect(player.backendSelection == .automatic)
        #expect(settings.backendSelection == .automatic)

        await player.load(url: second)
        try #require(player.hasSong, "載歌失敗：\(player.toasts.toasts.map(\.text))")
        #expect(player.transport.songPlaybackSource == nil)
        #expect(await engine.liveBackendID() != .ymf262)
        #expect(player.backendSelection == .automatic)
        #expect(settings.backendSelection == .automatic)
    }

    @Test @MainActor func invalidRememberedSourceFallsBackPromptsAndIsRetained() async throws {
        let music = try tempDir()
        let url = try song("a.mid", in: music)
        let prefs = SongPreferencesStore.inMemory()
        try prefs.setPlaybackSource("mt32:no_such_machine_9z", for: url)
        let (player, engine, _) = try makePlayer(songPreferences: prefs, root: try tempDir())
        let pump = startPump(engine)
        defer { pump.cancel() }

        await player.load(url: url)
        try #require(player.hasSong, "載歌失敗：\(player.toasts.toasts.map(\.text))")
        #expect(await engine.liveBackendID() != .mt32)
        // The specified source is passed to the engine verbatim: the
        // engine reports the fallback, so the specified source stays
        // reported alongside the fell-back flag (status JSON keeps
        // both), the prompt fires once, and the stored setting is
        // retained untouched.
        #expect(player.transport.songPlaybackSource == "mt32:no_such_machine_9z")
        #expect(player.transport.songPlaybackSourceFellBack)
        #expect(player.toasts.toasts.contains { $0.text.contains("已無法使用") })
        #expect(prefs.playbackSource(for: url) == "mt32:no_such_machine_9z")
    }

    @Test @MainActor func instantSwitchWhilePausedPreservesState() async throws {
        let music = try tempDir()
        let url = try song("a.mid", in: music)
        let prefs = SongPreferencesStore.inMemory()
        try prefs.setStandardOverride(.gs, for: url)
        let (player, engine, settings) = try makePlayer(
            songPreferences: prefs, root: try tempDir())
        let pump = startPump(engine)
        defer { pump.cancel() }
        let item = player.playlistStore.makeItem(for: url)

        await player.load(url: url)
        try #require(player.hasSong, "載歌失敗：\(player.toasts.toasts.map(\.text))")
        await player.transport.play()
        #expect(await wait { player.transport.playbackState == .playing })
        await player.transport.seek(to: 1.0)
        await player.transport.pause()
        #expect(await wait { player.transport.playbackState == .paused })
        // Let the seek target reach the mirror the reload will capture.
        #expect(await wait { abs(player.displaySeconds - 1.0) < 0.3 })

        player.setPlaybackSource("ymf262", for: [item])
        // The source flips at reload start and the live backend at its
        // commit, both before position restoration: wait for the full
        // restored state (metadata reinstalled + position back), not
        // an intermediate signal.
        #expect(await wait {
            player.hasSong && player.transport.songPlaybackSource == "ymf262"
                && abs(player.displaySeconds - 1.0) < 0.6
        })
        #expect(await waitLive(engine, equals: .ymf262))
        #expect(await wait { abs(player.displaySeconds - 1.0) < 0.6 })
        #expect(player.transport.playbackState != .playing)
        #expect(abs(player.displaySeconds - 1.0) < 0.6)
        // Routing is mutually exclusive now: selecting a source
        // replaces the remembered standard wholesale, so the reload
        // applies no song standard at all (not the old .gs).
        #expect(player.transport.songStandardOverride == nil)
        #expect(settings.standardRaw == "auto")
        #expect(player.backendSelection == .automatic)
        #expect(settings.backendSelection == .automatic)
        #expect(prefs.playbackSource(for: url) == "ymf262")

        // Selecting a standard again likewise replaces the source:
        // the stored source is cleared and the item reports the
        // standard (and no source) through the view model.
        player.setStandardOverride(.gs, for: [item])
        #expect(await wait {
            prefs.standardOverride(for: url) == .gs && prefs.playbackSource(for: url) == nil
        })
        #expect(await wait {
            player.standardOverride(for: item) == .gs && player.playbackSource(for: item) == nil
        })
    }

    @Test @MainActor func instantSwitchWhilePlayingResumesPlaying() async throws {
        let music = try tempDir()
        let url = try song("a.mid", in: music)
        let prefs = SongPreferencesStore.inMemory()
        let (player, engine, settings) = try makePlayer(
            songPreferences: prefs, root: try tempDir())
        let pump = startPump(engine)
        defer { pump.cancel() }
        let item = player.playlistStore.makeItem(for: url)

        await player.load(url: url)
        try #require(player.hasSong, "載歌失敗：\(player.toasts.toasts.map(\.text))")
        await player.transport.play()
        #expect(await wait { player.transport.playbackState == .playing })
        await player.transport.seek(to: 1.0)
        #expect(await wait { abs(player.displaySeconds - 1.0) < 0.3 })

        player.setPlaybackSource("ymf262", for: [item])
        #expect(await waitLive(engine, equals: .ymf262))
        // .playing/.displaySeconds still hold pre-reload values until
        // the reload commits and replays: hasSong (cleared mid-load)
        // plus the source flip bracket the stale window shut.
        #expect(await wait {
            player.hasSong && player.transport.songPlaybackSource == "ymf262"
                && player.transport.playbackState == .playing && player.displaySeconds > 0.7
        })
        try? await Task.sleep(for: .milliseconds(300))
        #expect(player.transport.playbackState == .playing)
        #expect(player.transport.songPlaybackSource == "ymf262")
        #expect(player.displaySeconds > 0.7)
        #expect(player.backendSelection == .automatic)
        #expect(settings.backendSelection == .automatic)
    }
}
