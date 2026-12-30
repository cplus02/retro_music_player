// SPDX-License-Identifier: GPL-3.0-or-later
// Batch export: single non-playing target, filename cleanup + numbering,
// mid-batch cancel, and missing-file skip.

import Foundation
import MidiAudio
import MidiEngineKit
@_spi(Testing) import MidiEngineKit
import Testing

@testable import MidiPlayerAppKit

private func minimalMIDI() -> Data {
    let track: [UInt8] = [0, 0x90, 60, 90, 0x83, 0x60, 0x80, 60, 0, 0, 0xff, 0x2f, 0]
    return Data(
        [
            0x4d, 0x54, 0x68, 0x64, 0, 0, 0, 6, 0, 0, 0, 1, 1, 0xe0,
            0x4d, 0x54, 0x72, 0x6b, 0, 0, 0, UInt8(track.count),
        ] + track)
}

@MainActor
private final class ExportHarness {
    let player: PlayerViewModel
    let root: URL
    private let suite: String
    private let pump: Task<Void, Never>

    init() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        suite = "midi-batch-export-\(UUID().uuidString)"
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
            romLibrary: MT32ROMLibrary(directory: root.appendingPathComponent("roms")))
    }

    func song(_ name: String, in dir: URL? = nil) throws -> URL {
        let url = (dir ?? root).appendingPathComponent(name)
        try minimalMIDI().write(to: url)
        return url
    }

    func waitForExportIdle(timeout: TimeInterval = 30) async {
        let deadline = Date().addingTimeInterval(timeout)
        while player.exports.exportProgress != nil && Date() < deadline {
            try? await Task.sleep(for: .milliseconds(20))
        }
    }

    func stopLivePump() async {
        pump.cancel()
        await pump.value
    }

    func tearDown() {
        pump.cancel()
        try? FileManager.default.removeItem(at: root)
        UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
    }
}

@Suite(TraditionalChinese()) struct BatchExportTests {
    /// Same audible notes on every call; only the track-name meta differs,
    /// so the content hash (and thus the per-song preference row) differs
    /// while the rendered performance stays identical unless the source
    /// changes. Lets a test attribute an audio difference to the source.
    private func namedSong(_ name: String, in dir: URL) throws -> URL {
        var track: [UInt8] = [0xff, 0x03, UInt8(name.utf8.count)] + Array(name.utf8)
        track += [0, 0x90, 60, 90, 0x83, 0x60, 0x80, 60, 0, 0xff, 0x2f, 0]
        let midi = Data(
            [
                0x4d, 0x54, 0x68, 0x64, 0, 0, 0, 6, 0, 0, 0, 1, 1, 0xe0,
                0x4d, 0x54, 0x72, 0x6b, 0, 0, 0, UInt8(track.count),
            ] + track)
        let url = dir.appendingPathComponent(name + ".mid")
        try midi.write(to: url)
        return url
    }

    /// A fresh playlist row for url (new UUID every call) carrying the
    /// given per-item routing, as the playlist / queue would hold it.
    @MainActor
    private func routingRow(
        for url: URL, title: String, routing: ItemRouting?, player: PlayerViewModel
    ) -> PlaylistItem {
        var item = player.playlistStore.makeItem(for: url)
        item.title = title
        item.routing = routing
        return item
    }

    @Test @MainActor func singleNonPlayingTargetExportsWithoutSwitchingSong() async throws {
        let h = try ExportHarness()
        defer { h.tearDown() }
        let p = h.player
        let a = try h.song("aaa_playing.mid")
        let b = try h.song("bbb_other.mid")
        p.queueCoordinator.appendToQueue(urls: [a, b])
        await p.queueCoordinator.playQueueItem(at: 0)
        try #require(p.hasSong)
        // The accelerated 0.5 s fixture must not auto-advance during offline export.
        await h.stopLivePump()
        let playingURL = try #require(p.songMetadata?.url)
        #expect(playingURL.standardizedFileURL == a.standardizedFileURL)

        let items = [p.queueCoordinator.queue.queue[1]]
        let (targets, skipped) = ExportTarget.resolve(items: items)
        #expect(skipped == 0)
        #expect(targets.count == 1)
        let out = h.root.appendingPathComponent("single.wav")
        p.exports.exportWAV(targets: targets, to: out, format: .pcm16, rounds: 1, fade: 0, limit: 1)
        await h.waitForExportIdle()
        #expect(FileManager.default.fileExists(atPath: out.path))
        let bytes = try Data(contentsOf: out)
        #expect(bytes.count > 44)
        #expect(p.songMetadata?.url == playingURL)
        #expect(p.toasts.toasts.contains { $0.text == "WAV 匯出完成" })
    }

    @Test @MainActor func batchExportSanitizesAndNumbersDuplicates() async throws {
        let h = try ExportHarness()
        defer { h.tearDown() }
        let p = h.player
        let d1 = h.root.appendingPathComponent("d1", isDirectory: true)
        let d2 = h.root.appendingPathComponent("d2", isDirectory: true)
        try FileManager.default.createDirectory(at: d1, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: d2, withIntermediateDirectories: true)
        let s1 = try h.song("same.mid", in: d1)
        let s2 = try h.song("same.mid", in: d2)
        let other = try h.song("ok.mid")

        // Existing file must not be silently overwritten.
        let outDir = h.root.appendingPathComponent("out", isDirectory: true)
        try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
        let preoccupied = outDir.appendingPathComponent("same.wav")
        try Data("original".utf8).write(to: preoccupied)

        let weird = ExportTarget(title: "a/b:c*?", url: other)
        let (dupes, skipped) = ExportTarget.resolve(items: [
            p.playlistStore.makeItem(for: s1), p.playlistStore.makeItem(for: s2),
        ])
        #expect(skipped == 0)
        #expect(dupes.count == 2)
        #expect(dupes[0].title == dupes[1].title)
        let all = dupes + [weird]
        p.exports.exportWAV(targets: all, to: outDir, format: .pcm16, rounds: 1, fade: 0, limit: 1)
        await h.waitForExportIdle()
        #expect(p.exports.exportProgress == nil)
        #expect(p.exports.exportBatchStatus == nil)
        // Pre-existing file untouched; batch siblings auto-numbered.
        #expect(try Data(contentsOf: preoccupied) == Data("original".utf8))
        #expect(
            FileManager.default.fileExists(
                atPath: outDir.appendingPathComponent("same (2).wav").path))
        #expect(
            FileManager.default.fileExists(
                atPath: outDir.appendingPathComponent("same (3).wav").path))
        #expect(
            FileManager.default.fileExists(
                atPath: outDir.appendingPathComponent("a_b_c__.wav").path))
        #expect(p.toasts.toasts.contains { $0.text.contains("批次匯出完成") })
    }

    @Test @MainActor func batchCancelStopsBeforeAllFiles() async throws {
        let h = try ExportHarness()
        defer { h.tearDown() }
        let p = h.player
        var urls: [URL] = []
        for i in 0..<4 {
            urls.append(try h.song("long\(i).mid"))
        }
        p.queueCoordinator.appendToQueue(urls: urls)
        let (targets, _) = ExportTarget.resolve(items: p.queueCoordinator.queue.queue)
        #expect(targets.count == 4)
        let outDir = h.root.appendingPathComponent("cancelOut", isDirectory: true)
        try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
        p.exports.exportWAV(
            targets: targets, to: outDir, format: .float32, rounds: 99, fade: 0, limit: 120)
        p.exports.cancelExport()
        await h.waitForExportIdle()
        #expect(p.exports.exportProgress == nil)
        let produced = try FileManager.default.contentsOfDirectory(atPath: outDir.path)
            .filter { $0.hasSuffix(".wav") }
        #expect(produced.count < targets.count)
        #expect(p.toasts.toasts.contains { $0.text == "已取消匯出" })
    }

    @Test @MainActor func missingItemsAreSkipped() async throws {
        let h = try ExportHarness()
        defer { h.tearDown() }
        let p = h.player
        let good1 = try h.song("good1.mid")
        let good2 = try h.song("good2.mid")
        let gone = h.root.appendingPathComponent("gone.mid")
        let items = [
            p.playlistStore.makeItem(for: good1),
            p.playlistStore.makeItem(for: gone),
            p.playlistStore.makeItem(for: good2),
        ]
        let (targets, skipped) = ExportTarget.resolve(items: items)
        #expect(skipped == 1)
        #expect(targets.count == 2)
        let outDir = h.root.appendingPathComponent("skipOut", isDirectory: true)
        try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
        p.exports.exportWAV(
            targets: targets, to: outDir, format: .pcm16, rounds: 1, fade: 0, limit: 1)
        await h.waitForExportIdle()
        #expect(
            FileManager.default.fileExists(atPath: outDir.appendingPathComponent("good1.wav").path))
        #expect(
            FileManager.default.fileExists(atPath: outDir.appendingPathComponent("good2.wav").path))
        #expect(p.toasts.toasts.contains { $0.text.contains("批次匯出完成") })
    }

    @Test @MainActor func exportFollowsPerSongPlaybackSource() async throws {
        let h = try ExportHarness()
        defer { h.tearDown() }
        let p = h.player
        let fmSong = try namedSong("fm-source", in: h.root)
        let gmSong = try namedSong("gm-source", in: h.root)
        try p.songPreferences.setPlaybackSource("ymf262", for: fmSong)
        try p.songPreferences.setPlaybackSource("fluidsynth", for: gmSong)
        let outDir = h.root.appendingPathComponent("srcOut", isDirectory: true)
        try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
        let targets = [
            ExportTarget(title: "fm-source", url: fmSong),
            ExportTarget(title: "gm-source", url: gmSong),
        ]
        p.exports.exportWAV(
            targets: targets, to: outDir, format: .pcm16, rounds: 1, fade: 0, limit: 2)
        await h.waitForExportIdle()
        let fmData = try Data(contentsOf: outDir.appendingPathComponent("fm-source.wav"))
        let gmData = try Data(contentsOf: outDir.appendingPathComponent("gm-source.wav"))
        #expect(fmData.count > 44 && gmData.count > 44)
        // Same notes, different remembered sources: the renders must differ
        // (and both must actually sound, not be silent placeholders).
        #expect(fmData != gmData)
        #expect(fmData.dropFirst(44).contains { $0 != 0 })
        #expect(gmData.dropFirst(44).contains { $0 != 0 })
        #expect(
            p.toasts.toasts.contains {
                $0.text.contains("批次匯出完成") && !$0.text.contains("失敗")
            })
        // Export must not disturb the remembered per-song settings or the
        // global selection.
        #expect(p.songPreferences.playbackSource(for: fmSong) == "ymf262")
        #expect(p.songPreferences.playbackSource(for: gmSong) == "fluidsynth")
        #expect(p.backendSelection == .automatic)
    }

    /// Four rows (four distinct playlist items) point at ONE file with
    /// different routings. The batch must render each row with its own
    /// routing, in row order, byte-identical to rendering that row
    /// alone — duplicate rows neither overwrite each other nor inherit
    /// the file's remembered setting. The legacy row (routing nil) is
    /// the only one that falls back to the file preferences, and the
    /// automatic row must not return the old file value.
    @Test @MainActor func duplicateRowsOfOneFileExportWithTheirOwnRoutingInOrder() async throws {
        let h = try ExportHarness()
        defer { h.tearDown() }
        let p = h.player
        let song = try namedSong("routing-dupes", in: h.root)
        // File-level remembered settings: only the legacy row may fall
        // back to these; explicit and automatic rows must not.
        try p.songPreferences.setStandardOverride(.gs, for: song)
        try p.songPreferences.setPlaybackSource("ymf262", for: song)

        let rows: [ItemRouting?] = [.source("fluidsynth"), .source("ymf262"), .automatic, nil]
        let items = rows.map { routingRow(for: song, title: "same-song", routing: $0, player: p) }
        let (targets, skipped) = ExportTarget.resolve(items: items)
        #expect(skipped == 0)
        #expect(targets.count == 4)
        #expect(Set(targets.map(\.id)).count == 4)
        #expect(targets.map { $0.item?.routing } == rows)
        #expect(targets.allSatisfy { $0.url.lastPathComponent == song.lastPathComponent })

        // Reference renders, one row at a time.
        let refDir = h.root.appendingPathComponent("routingRefs", isDirectory: true)
        try FileManager.default.createDirectory(at: refDir, withIntermediateDirectories: true)
        var references: [Data] = []
        for (index, target) in targets.enumerated() {
            let out = refDir.appendingPathComponent("ref-\(index).wav")
            p.exports.exportWAV(
                targets: [target], to: out, format: .pcm16, rounds: 1, fade: 0, limit: 2)
            await h.waitForExportIdle()
            references.append(try Data(contentsOf: out))
        }

        // Batch: the pre-existing same-song.wav must survive, and the
        // rows land in order as (2)...(5).
        let outDir = h.root.appendingPathComponent("routingOut", isDirectory: true)
        try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
        let preoccupied = outDir.appendingPathComponent("same-song.wav")
        try Data("original".utf8).write(to: preoccupied)
        p.exports.exportWAV(
            targets: targets, to: outDir, format: .pcm16, rounds: 1, fade: 0, limit: 2)
        await h.waitForExportIdle()
        #expect(try Data(contentsOf: preoccupied) == Data("original".utf8))
        let batch = try (0..<4).map {
            try Data(contentsOf: outDir.appendingPathComponent("same-song (\($0 + 2)).wav"))
        }
        #expect(batch == references)
        // The explicit-GM row and the automatic row render the global GM
        // path; the FM-pinned row and the legacy row (file fallback)
        // render FM. Equality within each pair and inequality across
        // them proves per-row isolation: leaking the file value into
        // the explicit or automatic rows would collapse all four to FM.
        #expect(batch[0] == batch[2])
        #expect(batch[1] == batch[3])
        #expect(batch[0] != batch[1])
        for data in batch {
            #expect(data.count > 44)
            #expect(data.dropFirst(44).contains { $0 != 0 })
        }
        #expect(p.toasts.toasts.contains { $0.text.contains("批次匯出完成（4 首）") })
        // Export must not rewrite the remembered file settings.
        #expect(p.songPreferences.playbackSource(for: song) == "ymf262")
        #expect(p.songPreferences.standardOverride(for: song) == .gs)
    }

    /// Row-level resolution without rendering: explicit routing wins,
    /// automatic returns neither old value, a legacy row reads the
    /// file's preferences with source priority, and a direct-URL target
    /// (no row) keeps the legacy by-URL fallback with both preferences.
    /// The video card follows the row for the same reasons.
    @Test @MainActor func perRowRoutingResolutionAndVideoInfoFollowTheRow() async throws {
        let h = try ExportHarness()
        defer { h.tearDown() }
        let p = h.player
        let song = try namedSong("routing-info", in: h.root)
        try p.songPreferences.setStandardOverride(.gs, for: song)
        try p.songPreferences.setPlaybackSource("ymf262", for: song)
        let rows: [ItemRouting?] = [.source("fluidsynth"), .standard(.xg), .automatic, nil]
        let items = rows.map { routingRow(for: song, title: "same-song", routing: $0, player: p) }
        let (targets, skipped) = ExportTarget.resolve(items: items)
        #expect(skipped == 0 && targets.count == 4)

        #expect(p.exports.resolvedRowRouting(for: targets[0]).source == "fluidsynth")
        #expect(p.exports.resolvedRowRouting(for: targets[0]).standard == nil)
        #expect(p.exports.resolvedRowRouting(for: targets[1]).standard == .xg)
        #expect(p.exports.resolvedRowRouting(for: targets[1]).source == nil)
        let automatic = p.exports.resolvedRowRouting(for: targets[2])
        #expect(automatic.standard == nil && automatic.source == nil)
        let legacy = p.exports.resolvedRowRouting(for: targets[3])
        #expect(legacy.source == "ymf262" && legacy.standard == nil)
        let direct = ExportTarget(title: "same-song", url: song)
        let directRouting = p.exports.resolvedRowRouting(for: direct)
        #expect(directRouting.standard == .gs && directRouting.source == "ymf262")

        // Video card follows each row, not the shared file.
        #expect(p.exports.videoSongInfo(for: targets[0]).synthSource == "GM/GS 音源")
        #expect(p.exports.videoSongInfo(for: targets[1]).standardBadge == "XG")
        #expect(p.exports.videoSongInfo(for: targets[1]).synthSource == "GM/GS 音源")
        #expect(p.exports.videoSongInfo(for: targets[2]).synthSource == "GM/GS 音源")
        #expect(p.exports.videoSongInfo(for: targets[3]).synthSource == "FM 音源")

        // Repeating one row resolves in order with unique target ids.
        let repeated = items[1]
        let (twice, skippedTwice) = ExportTarget.resolve(items: [repeated, repeated])
        #expect(skippedTwice == 0 && twice.count == 2)
        #expect(Set(twice.map(\.id)).count == 2)
        #expect(twice.allSatisfy { $0.item == repeated })
    }

    /// Current-song shortcut (`exportWAV(to:)`): the injected export
    /// context carries the active queue row by identity, so exporting
    /// the loaded song renders that row's routing — not the file's
    /// remembered source and not the first duplicate row for the file.
    @Test @MainActor func currentSongExportUsesActiveRowRouting() async throws {
        let h = try ExportHarness()
        defer { h.tearDown() }
        let p = h.player
        p.queueCoordinator.setQueueAutoSort(.off)
        let song = try namedSong("current-row", in: h.root)
        // File-level remembered source: only a row-less export may use it.
        try p.songPreferences.setPlaybackSource("fluidsynth", for: song)
        let first = routingRow(
            for: song, title: "same-song", routing: .source("fluidsynth"), player: p)
        let second = routingRow(
            for: song, title: "same-song", routing: .source("ymf262"), player: p)
        p.queueCoordinator.queue.appendItems([first, second])
        p.queueCoordinator.syncQueueState()
        let rows = p.queueCoordinator.queue.queue
        #expect(rows.count == 2)

        await p.queueCoordinator.playQueueItem(at: 1)
        try #require(p.hasSong)
        #expect(p.activeRoutingItemID == rows[1].id)
        await h.stopLivePump()

        // The export context injection resolves the active row by id.
        let contextItem = p.exports.context.currentItem
        #expect(contextItem?.id == rows[1].id)
        #expect(contextItem?.routing == .source("ymf262"))
        let currentTarget = ExportTarget(title: "same-song", url: song, item: contextItem)
        #expect(p.exports.resolvedRowRouting(for: currentTarget).source == "ymf262")

        // Reference: a row-less target renders the file preference (GM).
        let refOut = h.root.appendingPathComponent("current-ref.wav")
        p.exports.exportWAV(
            targets: [ExportTarget(title: "same-song", url: song)],
            to: refOut, format: .pcm16, rounds: 1, fade: 0, limit: 2)
        await h.waitForExportIdle()

        // The current-song shortcut must render the active row (FM).
        let out = h.root.appendingPathComponent("current-out.wav")
        p.exports.exportWAV(to: out, format: .pcm16, rounds: 1, fade: 0, limit: 2)
        await h.waitForExportIdle()
        #expect(FileManager.default.fileExists(atPath: out.path))
        let current = try Data(contentsOf: out)
        let reference = try Data(contentsOf: refOut)
        #expect(current.count > 44 && reference.count > 44)
        #expect(current != reference)
        #expect(current.dropFirst(44).contains { $0 != 0 })
        #expect(p.songPreferences.playbackSource(for: song) == "fluidsynth")
    }

    @Test @MainActor func nonRenderablePerSongSourcePromptsAndSkipsOnlyThatSong() async throws {
        let h = try ExportHarness()
        defer { h.tearDown() }
        let p = h.player
        let bad = try h.song("bad-coremidi.mid")
        let good = try namedSong("good-song", in: h.root)
        try p.songPreferences.setPlaybackSource("coremidi", for: bad)
        let outDir = h.root.appendingPathComponent("promptOut", isDirectory: true)
        try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
        let targets = [
            ExportTarget(title: "bad-coremidi", url: bad),
            ExportTarget(title: "good-song", url: good),
        ]
        p.exports.exportWAV(
            targets: targets, to: outDir, format: .pcm16, rounds: 1, fade: 0, limit: 2)
        await h.waitForExportIdle()
        #expect(p.exports.exportProgress == nil)
        // The good song still exports; the coremidi song is not silently
        // rendered with a different source.
        #expect(
            FileManager.default.fileExists(
                atPath: outDir.appendingPathComponent("good-song.wav").path))
        #expect(
            !FileManager.default.fileExists(
                atPath: outDir.appendingPathComponent("bad-coremidi.wav").path))
        // Prompted in plain language, and the batch summary counts the failure.
        #expect(
            p.toasts.toasts.contains {
                $0.text.contains("無法匯出") && $0.text.contains("外部 MIDI 裝置")
            })
        #expect(
            p.toasts.toasts.contains {
                $0.text.contains("批次匯出完成") && $0.text.contains("失敗")
            })
        // The remembered per-song setting is retained, not cleared on failure.
        #expect(p.songPreferences.playbackSource(for: bad) == "coremidi")
    }

    @Test @MainActor func exactModelThatEngineCannotBuildFailsSongWithoutSubstituting() async throws {
        let h = try ExportHarness()
        defer { h.tearDown() }
        let p = h.player
        let bad = try h.song("bad-emu88-model.mid")
        let good = try namedSong("good-song", in: h.root)
        // Passes the static pre-check (a well-formed emu88 request), but
        // no such emu88 model exists, so the engine can only fall back —
        // offline export must fail this song instead of silently writing
        // the fallback routing's audio.
        try p.songPreferences.setPlaybackSource("emu88:no-such-model", for: bad)
        let outDir = h.root.appendingPathComponent("modelOut", isDirectory: true)
        try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
        let targets = [
            ExportTarget(title: "bad-emu88-model", url: bad),
            ExportTarget(title: "good-song", url: good),
        ]
        p.exports.exportWAV(
            targets: targets, to: outDir, format: .pcm16, rounds: 1, fade: 0, limit: 2)
        await h.waitForExportIdle()
        #expect(
            FileManager.default.fileExists(
                atPath: outDir.appendingPathComponent("good-song.wav").path))
        #expect(
            !FileManager.default.fileExists(
                atPath: outDir.appendingPathComponent("bad-emu88-model.wav").path))
        #expect(
            p.toasts.toasts.contains {
                $0.text.contains("無法匯出") && $0.text.contains("GM/GS 音源")
            })
        #expect(
            p.toasts.toasts.contains {
                $0.text.contains("批次匯出完成") && $0.text.contains("失敗")
            })
        #expect(p.songPreferences.playbackSource(for: bad) == "emu88:no-such-model")
    }

    @Test func playbackSourceOfflineRenderability() {
        #expect(ExportCoordinator.canRenderOffline(playbackSource: nil, mt32ROMsAvailable: false))
        for id in [
            "fluidsynth", "emu88", "EMU88", "ymf262", "mu2000", "opna", "audiounit",
            "emu88:sc55mkii", " emu88:sc55mkii ",
        ] {
            #expect(
                ExportCoordinator.canRenderOffline(playbackSource: id, mt32ROMsAvailable: false),
                "\(id) should render offline")
        }
        #expect(ExportCoordinator.canRenderOffline(playbackSource: "mt32", mt32ROMsAvailable: true))
        #expect(
            ExportCoordinator.canRenderOffline(
                playbackSource: "mt32:cm32l_1_02", mt32ROMsAvailable: true))
        #expect(
            !ExportCoordinator.canRenderOffline(playbackSource: "mt32", mt32ROMsAvailable: false))
        #expect(
            !ExportCoordinator.canRenderOffline(
                playbackSource: "mt32:cm32l_1_02", mt32ROMsAvailable: false))
        #expect(
            !ExportCoordinator.canRenderOffline(
                playbackSource: "coremidi", mt32ROMsAvailable: true))
        #expect(
            !ExportCoordinator.canRenderOffline(
                playbackSource: "coremidi", mt32ROMsAvailable: false))
        for bad in [
            "", "  ", "bogus", "fluidsynth:sc55", "emu88:", "mt32:", "emu88:a:b", ":sc88",
            "mt32:a b", "coremidi:foo",
        ] {
            #expect(
                !ExportCoordinator.canRenderOffline(playbackSource: bad, mt32ROMsAvailable: true),
                "\(bad) must not render offline")
        }
        // Prompt label: known backends read plainly, unknown IDs verbatim.
        #expect(
            ExportCoordinator.playbackSourcePromptLabel(for: "coremidi", mt32Title: "MT-32 音源")
                == "外部 MIDI 裝置")
        #expect(
            ExportCoordinator.playbackSourcePromptLabel(for: "mt32:nope", mt32Title: "MT-32 音源")
                == "MT-32 音源")
        #expect(
            ExportCoordinator.playbackSourcePromptLabel(for: "bogus", mt32Title: "MT-32 音源")
                == "bogus")
        #expect(
            ExportCoordinator.ExportPlaybackSourceError(
                sourceID: "coremidi", sourceLabel: "外部 MIDI 裝置"
            )
            .localizedDescription == "無法匯出：外部 MIDI 裝置")
    }

    /// Batch-5 app-export gate: driven by Scripts/fuzz-run.py via env
    /// (RMP_FUZZ_EXPORT=1, RMP_FUZZ_EXPORT_LIST=<listfile>). Returns immediately
    /// without the env vars. Walks the full ExportCoordinator.exportMedia
    /// pipeline (all formats incl. mp4Video, periodic cancelExport) per file;
    /// handled export errors surface as toasts and are only printed here —
    /// a crash in this process is the finding.
    @Test @MainActor func fuzzAppExportGate() async throws {
        guard ProcessInfo.processInfo.environment["RMP_FUZZ_EXPORT"] != nil,
            let listPath = ProcessInfo.processInfo.environment["RMP_FUZZ_EXPORT_LIST"]
        else { return }
        let paths = try String(contentsOfFile: listPath, encoding: .utf8)
            .split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        let h = try ExportHarness()
        defer { h.tearDown() }
        let p = h.player
        let outDir = h.root.appendingPathComponent("fuzz-out", isDirectory: true)
        try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
        let formats: [ExportMediaFormat] = [.wav, .flac, .m4aAAC, .alac, .aiff, .mp4Video]
        for (i, path) in paths.enumerated() {
            let url = URL(fileURLWithPath: path)
            let target = ExportTarget(title: url.lastPathComponent, url: url)
            let fmt = formats[i % formats.count]
            let dest = outDir.appendingPathComponent("f\(i).\(fmt.fileExtension)")
            if i % 4 == 3 {
                p.exports.exportMedia(
                    targets: [target], to: dest, mediaFormat: fmt,
                    quality: ExportQuality(), rounds: 99, fade: 0, limit: 600)
                try? await Task.sleep(for: .milliseconds(30))
                p.exports.cancelExport()
                await h.waitForExportIdle(timeout: 120)
                print(
                    "APPEXPORT-CANCEL \(i) \(fmt.rawValue) progressNil=\(p.exports.exportProgress == nil)"
                )
                continue
            }
            p.exports.exportMedia(
                targets: [target], to: dest, mediaFormat: fmt,
                quality: ExportQuality(), rounds: 1, fade: 0, limit: 30)
            await h.waitForExportIdle(timeout: 120)
            let exists = FileManager.default.fileExists(atPath: dest.path)
            print("APPEXPORT \(i) \(fmt.rawValue) exists=\(exists)")
        }
    }
}
