// SPDX-License-Identifier: GPL-3.0-or-later
// 音源可用清單：純建構器只列已驗證項目（MU-2000 不再固定列出）、全部 Roland
// 可用機型掃描入列、PlayerViewModel 非同步驗證快取（啟動刷新／設定變更後
// 刷新／指紋未變不重掃），以及清單未就緒時載入不誤判逐曲指定失效。

import Foundation
import MidiEngineKit
@_spi(Testing) import MidiEngineKit
import Testing

@testable import MidiPlayerAppKit

/// 可變 stub 狀態：測試翻轉它來模擬設定變更。只在 @MainActor 上讀寫。
private final class ProbeState: @unchecked Sendable {
    var fluidSynth = true
    var ymf262 = true
    var audioUnit = true
    var mu2000 = false
    var rolandModels: [String] = []
    var inputKey: String?
    /// fluid 探針被呼叫次數（每次刷新探一次，用來驗證指紋跳過）。
    var fluidProbeCalls = 0
}

@Suite(TraditionalChinese()) struct PlaybackSourceCatalogTests {
    private func stubProbe(_ state: ProbeState) -> PlaybackSourceProbe {
        PlaybackSourceProbe(
            fluidSynthAvailable: {
                state.fluidProbeCalls += 1
                return state.fluidSynth
            },
            ymf262Available: { state.ymf262 },
            audioUnitAvailable: { state.audioUnit },
            mu2000Available: { state.mu2000 },
            rolandAvailableModels: { state.rolandModels },
            inputKey: { state.inputKey })
    }

    private func tempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func mt32Set(
        _ machineID: String, _ controlDescription: String, family: MT32ROMFamily = .mt32New
    ) -> MT32ROMSetInfo {
        MT32ROMSetInfo(
            machineID: machineID, family: family,
            controlDescription: controlDescription, pcmDescription: "PCM",
            controlSHA1: String(repeating: "0", count: 40),
            pcmSHA1: String(repeating: "1", count: 40))
    }

    @MainActor private func makePlayer(
        probe: PlaybackSourceProbe, romLibrary: MT32ROMLibrary, root: URL,
        songPreferences: SongPreferencesStore = SongPreferencesStore.inMemory()
    ) throws -> (PlayerViewModel, MIDIPlayerEngine) {
        let suite = "playback-sources-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        let settings = SettingsStore(defaults: defaults)
        let engine = MIDIPlayerEngine(
            soundFontProfile: settings.soundFontProfile(), startAudio: false)
        let player = PlayerViewModel(
            engine: engine, settings: settings,
            playlistStore: PlaylistStore(baseDirectory: root.appendingPathComponent("lists")),
            romLibrary: romLibrary, songPreferences: songPreferences,
            playbackSourceProbe: probe)
        return (player, engine)
    }

    /// Eight quarter notes at 480 ppq / default tempo: about 4 seconds.
    private func song(_ name: String, in dir: URL) throws -> URL {
        var track: [UInt8] = []
        for i in 0..<8 {
            track += [0, 0x90, UInt8(60 + i), 90, 0x83, 0x60, 0x80, UInt8(60 + i), 0]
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

    @MainActor private func waitUntil(
        _ timeout: TimeInterval = 10, _ condition: @MainActor () -> Bool
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(30))
        }
        return condition()
    }

    // MARK: - Pure builder

    @Test func nothingVerifiedListsNothing() {
        #expect(PlaybackSourceCatalog.build().isEmpty)
        #expect(PlaybackSourceCatalog.build(
            fluidSynthAvailable: false, ymf262Available: false,
            mu2000Available: false, audioUnitAvailable: false).isEmpty)
    }

    @Test func genericBackendsUseRawValuesAndExistingNames() {
        let sources = PlaybackSourceCatalog.build(
            fluidSynthAvailable: true, ymf262Available: true,
            mu2000Available: true, audioUnitAvailable: true)
        #expect(sources.map(\.id) == ["fluidsynth", "ymf262", "mu2000", "audiounit"])
        #expect(sources.map(\.name) == [
            displayName(for: .fluidsynth),
            displayName(for: .ymf262),
            displayName(for: .mu2000),
            BackendID.audiounit.descriptor.menuTitle ?? displayName(for: .audiounit),
        ])
        #expect(sources.first { $0.id == "fluidsynth" }?.name == "GM/GS 音源")
        #expect(sources.first { $0.id == "audiounit" }?.name == "系統內建音源（備援）")
        #expect(sources.first { $0.id == "mu2000" }?.name == "XG 音源（MU-2000）")
    }

    /// MU-2000 未經非同步驗證（旗標 false）就不能固定列出。
    @Test func unverifiedMU2000IsNotListed() {
        let sources = PlaybackSourceCatalog.build(
            fluidSynthAvailable: true, ymf262Available: true, audioUnitAvailable: true)
        #expect(sources.map(\.id) == ["fluidsynth", "ymf262", "audiounit"])
    }

    @Test func excludesOPNAAndCoreMIDIAndBareModelBackends() {
        let sources = PlaybackSourceCatalog.build(
            fluidSynthAvailable: true,
            emu88Models: [("sc8850", "Roland Sound Canvas SC-8850")],
            ymf262Available: true,
            mt32CompleteSets: [mt32Set("mt32_2_04", "MT-32 Control v2.04")],
            mu2000Available: true, audioUnitAvailable: true)
        let ids = sources.map(\.id)
        for excluded in ["opna", "coremidi", "emu88", "mt32", "auto"] {
            #expect(!ids.contains(excluded))
        }
    }

    @Test func emu88ModelsExpandToVerifiedSpecificOptions() {
        let sources = PlaybackSourceCatalog.build(
            fluidSynthAvailable: true,
            emu88Models: [
                ("sc8850", "Roland Sound Canvas SC-8850"),
                ("sc8850", "duplicate name must not replace the first"),
                ("", "blank model id is skipped"),
                ("sc55", ""),
            ],
            ymf262Available: true)
        let emu88 = sources.filter { $0.id.hasPrefix("emu88:") }
        #expect(emu88 == [
            PlaybackSourceOption(id: "emu88:sc8850", name: "Roland Sound Canvas SC-8850"),
            PlaybackSourceOption(id: "emu88:sc55", name: "sc55"),
        ])
        // 機型列依 BackendID 行序夾在 fluidsynth 與 ymf262 之間。
        let ids = sources.map(\.id)
        #expect(
            ids.firstIndex(of: "emu88:sc8850") == ids.firstIndex(of: "fluidsynth").map { $0 + 1 })
        #expect(
            ids.firstIndex(of: "ymf262") == ids.firstIndex(of: "emu88:sc55").map { $0 + 1 })
    }

    @Test func mt32CompleteSetsExpandToVerifiedSpecificOptions() {
        let sources = PlaybackSourceCatalog.build(
            ymf262Available: true,
            mt32CompleteSets: [
                mt32Set("cm32l_1_02", "CM-32L/LAPC-I Control v1.02", family: .cm32l),
                mt32Set("mt32_2_04", "MT-32 Control v2.04"),
                mt32Set("mt32_2_04", "duplicate machine must be dropped"),
                mt32Set("", "blank machine id is skipped"),
            ],
            mu2000Available: true)
        let mt32 = sources.filter { $0.id.hasPrefix("mt32:") }
        #expect(mt32 == [
            PlaybackSourceOption(id: "mt32:cm32l_1_02", name: "CM-32L/LAPC-I Control v1.02"),
            PlaybackSourceOption(id: "mt32:mt32_2_04", name: "MT-32 Control v2.04"),
        ])
        // 機型列依 BackendID 行序夾在 ymf262 與 mu2000 之間。
        let ids = sources.map(\.id)
        #expect(
            ids.firstIndex(of: "mt32:cm32l_1_02") == ids.firstIndex(of: "ymf262").map { $0 + 1 })
        #expect(
            ids.firstIndex(of: "mu2000") == ids.firstIndex(of: "mt32:mt32_2_04").map { $0 + 1 })
    }

    // MARK: - ViewModel async refresh

    /// 驗證快照＋MT-32 掃描快取整合：未驗證的 MU-2000／YMF262 不入列，
    /// Roland 列出掃描到的全部可用機型（未知與重複機型鍵被濾掉），
    /// MT-32 只列完整組。
    @Test @MainActor func viewModelListsOnlyVerifiedSources() async throws {
        let complete = mt32Set("mt32_2_04", "MT-32 Control v2.04")
        let incomplete = MT32IncompleteROMInfo(
            machineID: "mt32_1_04", family: .mt32Old, hasControl: true, hasPCM: false)
        let root = try tempDir()
        let state = ProbeState()
        state.ymf262 = false
        state.mu2000 = false
        state.rolandModels = ["sc8850", "sc88pro", "no_such_model", "sc8850"]
        let library = MT32ROMLibrary(
            directory: root.appendingPathComponent("roms"),
            scanner: { _ in
                MT32ROMInspection(complete: [complete], incomplete: [incomplete])
            })
        let (player, _) = try makePlayer(probe: stubProbe(state), romLibrary: library, root: root)
        await player.ensureROMLibraryReady()
        await library.refresh()
        await player.refreshPlaybackSources()

        let sources = player.playbackSources
        #expect(sources.map(\.id) == [
            "fluidsynth", "emu88:sc8850", "emu88:sc88pro", "mt32:mt32_2_04", "audiounit",
        ])
        #expect(sources.first { $0.id == "emu88:sc8850" }?.name == RolandROM.name("sc8850"))
        #expect(sources.first { $0.id == "emu88:sc88pro" }?.name == RolandROM.name("sc88pro"))
        let ids = sources.map(\.id)
        for absent in ["mu2000", "ymf262", "mt32:mt32_1_04", "opna", "coremidi", "emu88", "mt32"] {
            #expect(!ids.contains(absent))
        }
    }

    /// 啟動即非同步刷新：不呼叫任何刷新 API，清單也會在驗證完成後就緒；
    /// 驗證完成前 ROM 音源（MU-2000／Roland）絕不搶先入列。
    @Test @MainActor func startupRefreshPopulatesCatalogAsync() async throws {
        let root = try tempDir()
        let state = ProbeState()
        state.mu2000 = true
        state.rolandModels = ["sc55"]
        let library = MT32ROMLibrary(directory: root.appendingPathComponent("roms"))
        let (player, _) = try makePlayer(probe: stubProbe(state), romLibrary: library, root: root)

        #expect(!player.playbackSources.contains { $0.id == "mu2000" })
        #expect(!player.playbackSources.contains { $0.id.hasPrefix("emu88:") })
        #expect(await waitUntil {
            player.playbackSources.contains { $0.id == "mu2000" }
                && player.playbackSources.contains { $0.id == "emu88:sc55" }
        })
    }

    /// 設定變更後刷新（UserDefaults 通知去抖動後呼叫的同一顆方法）：
    /// 新驗證通過的 MU-2000 與 Roland 機型隨即入列。
    @Test @MainActor func refreshAfterSettingsChangePicksUpNewSources() async throws {
        let root = try tempDir()
        let state = ProbeState()
        state.mu2000 = false
        state.rolandModels = []
        let library = MT32ROMLibrary(directory: root.appendingPathComponent("roms"))
        let (player, _) = try makePlayer(probe: stubProbe(state), romLibrary: library, root: root)
        await player.refreshPlaybackSources()
        #expect(!player.playbackSources.contains { $0.id == "mu2000" })

        state.mu2000 = true
        state.rolandModels = ["sc55", "sc880"]
        await player.refreshPlaybackSources()

        let ids = player.playbackSources.map(\.id)
        #expect(ids.contains("mu2000"))
        #expect(ids.contains("emu88:sc55"))
        #expect(ids.contains("emu88:sc880"))
    }

    /// 指紋未變（無關設定寫入）不重掃：探針只跑一次；指紋改變才重驗。
    @Test @MainActor func unchangedInputKeySkipsReprobe() async throws {
        let root = try tempDir()
        let state = ProbeState()
        state.inputKey = "v1"
        let library = MT32ROMLibrary(directory: root.appendingPathComponent("roms"))
        let (player, _) = try makePlayer(probe: stubProbe(state), romLibrary: library, root: root)
        await player.refreshPlaybackSources()
        // 等啟動刷新落定，避免與下一次計數競爭。
        #expect(await waitUntil {
            let calls = state.fluidProbeCalls
            return calls > 0
        })
        var settled = state.fluidProbeCalls
        for _ in 0..<20 {
            try? await Task.sleep(for: .milliseconds(50))
            if state.fluidProbeCalls == settled { break }
            settled = state.fluidProbeCalls
        }

        await player.refreshPlaybackSources()
        #expect(state.fluidProbeCalls == settled)

        state.inputKey = "v2"
        state.mu2000 = true
        await player.refreshPlaybackSources()
        #expect(state.fluidProbeCalls > settled)
        #expect(player.playbackSources.contains { $0.id == "mu2000" })
    }

    /// 清單尚未就緒（探針全 false、清單全空）不可誤判逐曲指定失效：
    /// 指定原樣交給引擎，引擎套用後 fellBack 為 false。
    @Test @MainActor func unreadyCatalogDoesNotInvalidateRememberedSource() async throws {
        let music = try tempDir()
        let url = try song("a.mid", in: music)
        let prefs = SongPreferencesStore.inMemory()
        try prefs.setPlaybackSource("ymf262", for: url)
        let state = ProbeState()
        state.fluidSynth = false
        state.ymf262 = false
        state.audioUnit = false
        state.mu2000 = false
        let root = try tempDir()
        let library = MT32ROMLibrary(directory: root.appendingPathComponent("roms"))
        let (player, engine) = try makePlayer(
            probe: stubProbe(state), romLibrary: library, root: root, songPreferences: prefs)
        await player.refreshPlaybackSources()
        // The explicit refresh can be superseded by the init-time startup
        // refresh (or a debounced settings refresh): a superseded call
        // returns without publishing, leaving the init seeds visible
        // until the newest refresh lands. Wait for that newest snapshot
        // instead of assuming this call settled the catalog; with every
        // probe false the settled state is stably empty.
        #expect(await waitUntil { player.playbackSources.isEmpty })
        let pump = Task.detached {
            while !Task.isCancelled {
                engine.testHooks.pump(frames: 4096)
                try? await Task.sleep(for: .milliseconds(2))
            }
        }
        defer { pump.cancel() }

        await player.load(url: url)
        try #require(player.hasSong, "載歌失敗：\(player.toasts.toasts.map(\.text))")
        #expect(await engine.liveBackendID() == .ymf262)
        #expect(player.transport.songPlaybackSource == "ymf262")
        #expect(!player.transport.songPlaybackSourceFellBack)
        #expect(!player.toasts.toasts.contains { $0.text.contains("已無法使用") })
        #expect(prefs.playbackSource(for: url) == "ymf262")
    }
}
