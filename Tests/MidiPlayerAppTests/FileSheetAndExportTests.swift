// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import MidiAudio
import MidiEngineKit
@_spi(Testing) import MidiEngineKit
import MidiPlayerAppKit
import Testing

private actor FontSwapGate {
    private var continuation: CheckedContinuation<Void, Never>?
    private(set) var entered = false
    func wait() async {
        entered = true
        await withCheckedContinuation { continuation = $0 }
    }
    func release() {
        continuation?.resume()
        continuation = nil
    }
}

@Suite(TraditionalChinese()) struct FileSheetAndExportTests {
    @Test @MainActor func fontEditRetriesAfterSongChange() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let suite = "font-retry-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = SettingsStore(defaults: defaults)
        let engine = MIDIPlayerEngine(
            soundFontProfile: settings.soundFontProfile(), startAudio: false)
        let pump = Task.detached {
            while !Task.isCancelled {
                engine.testHooks.pump(frames: 4096)
                try? await Task.sleep(for: .milliseconds(2))
            }
        }
        defer { pump.cancel() }
        let player = PlayerViewModel(
            engine: engine, settings: settings,
            playlistStore: PlaylistStore(baseDirectory: root.appendingPathComponent("lists")),
            romLibrary: MT32ROMLibrary(directory: root.appendingPathComponent("roms")))
        let track: [UInt8] = [0, 0x90, 60, 96, 0x83, 0x60, 0x80, 60, 0, 0, 0xff, 0x2f, 0]
        let data = Data(
            [
                0x4d, 0x54, 0x68, 0x64, 0, 0, 0, 6, 0, 0, 0, 1, 1, 0xe0,
                0x4d, 0x54, 0x72, 0x6b, 0, 0, 0, UInt8(track.count),
            ] + track)
        let first = root.appendingPathComponent("a.mid")
        let second = root.appendingPathComponent("b.mid")
        try data.write(to: first)
        try data.write(to: second)
        await player.load(url: first)
        try #require(player.hasSong)
        let project = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let alternate = project.appendingPathComponent(
            "Vendor/src/fluidsynth/sf2/VintageDreamsWaves-v2.sf2")
        let gate = FontSwapGate()
        await engine.testHooks.setSoundFontSwapGate { await gate.wait() }
        player.soundFontEditor.editSoundFonts(defaultStack: [SoundFontEntry(url: alternate)], overrides: [:])
        let deadline = Date().addingTimeInterval(15)
        while !(await gate.entered) && Date() < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        guard await gate.entered else {
            await engine.testHooks.setSoundFontSwapGate(nil)
            Issue.record("音色庫候選未抵達測試閘門")
            return
        }
        await player.load(url: second)
        await engine.testHooks.setSoundFontSwapGate(nil)
        await gate.release()
        let completed = Date().addingTimeInterval(20)
        while player.soundFontEditor.soundFontApplying && Date() < completed {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(!player.soundFontEditor.soundFontApplying)
        let report = await engine.activeSoundFontReport()
        #expect(
            report?.perPort.first?.loadedPaths.map { URL(fileURLWithPath: $0).lastPathComponent }
                == [alternate.lastPathComponent])
    }
    @Test @MainActor func importedSoundFontsAreNotEnabled() async throws {
        // 手動匯入的音色庫不自動啟用；原有（預設那組）條目維持原狀。
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let suite = "font-import-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = SettingsStore(defaults: defaults)
        let engine = MIDIPlayerEngine(
            soundFontProfile: settings.soundFontProfile(), startAudio: false)
        let player = PlayerViewModel(
            engine: engine, settings: settings,
            playlistStore: PlaylistStore(baseDirectory: root.appendingPathComponent("lists")),
            romLibrary: MT32ROMLibrary(directory: root.appendingPathComponent("roms")))
        let project = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let imported = project.appendingPathComponent(
            "Vendor/src/fluidsynth/sf2/VintageDreamsWaves-v2.sf2")
        let original = player.soundFontEditor.soundFontDefault
        await player.soundFontEditor.importSoundFonts([imported], target: "gs")
        let standard = try #require(player.soundFontEditor.soundFontOverrides["gs"])
        try #require(standard.count == original.count + 1)
        #expect(standard.last?.fallbackPath == imported.path)
        #expect(standard.last?.isEnabled == false)
        #expect(Array(standard.dropLast()) == original)
        await player.soundFontEditor.importSoundFonts([imported], target: "default")
        try #require(player.soundFontEditor.soundFontDefault.count == original.count + 1)
        let added = try #require(player.soundFontEditor.soundFontDefault.last)
        #expect(added.fallbackPath == imported.path)
        #expect(!added.isEnabled)
        #expect(Array(player.soundFontEditor.soundFontDefault.dropLast()) == original)
        // 等套用流程（300ms 防抖 → setSoundFontProfile）回報完成，確認未啟用狀態有被保存。
        let deadline = Date().addingTimeInterval(10)
        let applied = { player.toasts.toasts.contains { $0.text == "音色庫設定已更新" } }
        while !applied(), Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
        #expect(applied())
        #expect(player.soundFontEditor.soundFontDefault.last?.isEnabled == false)
        #expect(settings.soundFontEntries.last?.isEnabled == false)
        #expect(settings.perStandardEntries["gs"]?.last?.isEnabled == false)
    }
    @Test @MainActor func encodingWarningsAndExport() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let suite = "file-sheet-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = SettingsStore(defaults: defaults)
        settings.encodingRegion = "Big5"
        let engine = MIDIPlayerEngine(
            soundFontProfile: settings.soundFontProfile(), startAudio: false)
        let pump = Task.detached {
            while !Task.isCancelled {
                engine.testHooks.pump(frames: 4096)
                try? await Task.sleep(for: .milliseconds(2))
            }
        }
        defer { pump.cancel() }
        let player = PlayerViewModel(
            engine: engine, settings: settings,
            playlistStore: PlaylistStore(baseDirectory: root.appendingPathComponent("lists")),
            romLibrary: MT32ROMLibrary(directory: root.appendingPathComponent("roms")))
        await player.load(url: root.appendingPathComponent("missing.mid"))
        #expect(player.fileWarningCount > 0)
        let track: [UInt8] = [
            0, 0xff, 5, 2, 0xa4, 0x40, 0, 0x90, 60, 96,
            0x83, 0x60, 0x80, 60, 0, 0, 0xff, 0x2f, 0,
        ]
        let data = Data(
            [
                0x4d, 0x54, 0x68, 0x64, 0, 0, 0, 6, 0, 0, 0, 1, 1, 0xe0,
                0x4d, 0x54, 0x72, 0x6b, 0, 0, 0, UInt8(track.count),
            ] + track)
        let song = root.appendingPathComponent("song.mid")
        try data.write(to: song)
        await player.load(url: song)
        try #require(player.hasSong)
        #expect(player.songMetadata?.encodingName == "Big5")
        #expect(player.lyricTimeline.lines.first?.text == "一")
        for (format, name, tag, bits): (WAVFormat, String, UInt8, UInt8) in [
            (.pcm16, "16.wav", 1, 16), (.pcm24, "24.wav", 1, 24), (.float32, "float.wav", 3, 32),
        ] {
            let output = root.appendingPathComponent(name)
            player.exports.exportWAV(to: output, format: format, rounds: 1, fade: 0, limit: 1)
            #expect(player.exports.exportProgress != nil)
            let deadline = Date().addingTimeInterval(20)
            while player.exports.exportProgress != nil && Date() < deadline {
                try await Task.sleep(for: .milliseconds(20))
            }
            #expect(player.exports.exportProgress == nil)
            let bytes = try Data(contentsOf: output)
            #expect(bytes.count > 44)
            #expect(bytes[20] == tag)
            #expect(bytes[34] == bits)
            #expect(player.toasts.toasts.contains { $0.text == "WAV 匯出完成" })
        }
        let original = player.soundFontEditor.soundFontDefault
        let invalid = root.appendingPathComponent("invalid.sf2")
        try Data("not a soundfont".utf8).write(to: invalid)
        await player.soundFontEditor.importSoundFonts([invalid], target: "default")
        #expect(player.soundFontEditor.soundFontDefault == original)
        #expect(player.toasts.toasts.contains { $0.text.contains("音色庫無效") })
        player.soundFontEditor.editSoundFonts(
            defaultStack: [SoundFontEntry(url: root.appendingPathComponent("missing.sf2"))],
            overrides: [:])
        let rollbackDeadline = Date().addingTimeInterval(10)
        while player.soundFontEditor.soundFontDefault != original && Date() < rollbackDeadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(player.soundFontEditor.soundFontDefault == original)
        #expect(settings.soundFontEntries == original)
        let cancelled = root.appendingPathComponent("cancelled.wav")
        player.exports.exportWAV(to: cancelled, format: .float32, rounds: 99, fade: 0, limit: 120)
        player.exports.cancelExport()
        let cancelDeadline = Date().addingTimeInterval(20)
        while player.exports.exportProgress != nil && Date() < cancelDeadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(player.exports.exportProgress == nil)
        #expect(!FileManager.default.fileExists(atPath: cancelled.path))
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: root.path)
        #expect(!leftovers.contains { $0.contains("cancelled") })
    }
}
