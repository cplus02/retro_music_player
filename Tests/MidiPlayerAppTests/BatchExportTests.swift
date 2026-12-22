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
