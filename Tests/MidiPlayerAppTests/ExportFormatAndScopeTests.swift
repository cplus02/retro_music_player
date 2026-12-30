// SPDX-License-Identifier: GPL-3.0-or-later
// Export formats (metadata + real exports through the view model) and the
// scope rules behind the toolbar / right-click / sheet.

import AVFoundation
import Foundation
import MidiAudio
import MidiEngineKit
@_spi(Testing) import MidiEngineKit
import Testing
import UniformTypeIdentifiers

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
private final class Harness {
    let player: PlayerViewModel
    let root: URL
    private let suite: String
    private let pump: Task<Void, Never>

    init() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        suite = "midi-export-format-\(UUID().uuidString)"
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

    func song(_ name: String) throws -> URL {
        let url = root.appendingPathComponent(name)
        try minimalMIDI().write(to: url)
        return url
    }

    func item(_ url: URL) -> PlaylistItem {
        PlaylistItem(
            title: url.deletingPathExtension().lastPathComponent,
            bookmark: Data(), fallbackPath: url.path)
    }

    func waitForExportIdle(timeout: TimeInterval = 180) async {
        let deadline = Date().addingTimeInterval(timeout)
        while player.exports.exportProgress != nil && Date() < deadline {
            try? await Task.sleep(for: .milliseconds(20))
        }
        if let progress = player.exports.exportProgress {
            Issue.record("export did not finish within \(Int(timeout))s (progress=\(progress))")
        }
    }

    func tearDown() {
        pump.cancel()
        try? FileManager.default.removeItem(at: root)
        UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
    }
}

@Suite(TraditionalChinese()) struct ExportFormatMetadataTests {
    @Test func fiveAudioFormatsPlusMP4WithExpectedExtensionsAndTypes() {
        #expect(ExportMediaFormat.allCases == [.wav, .flac, .m4aAAC, .alac, .aiff, .mp4Video])
        #expect(
            ExportMediaFormat.allCases.map(\.fileExtension) == [
                "wav", "flac", "m4a", "m4a", "aiff", "mp4",
            ])
        #expect(ExportMediaFormat.mp4Video.contentType == .mpeg4Movie)
        #expect(ExportMediaFormat.mp4Video.isVideo)
        #expect(ExportMediaFormat.allCases.filter(\.isVideo) == [.mp4Video])
        #expect(ExportMediaFormat.mp4Video.displayName == "MP4 影片（H.264 + AAC）")
        #expect(ExportMediaFormat.wav.contentType == .wav)
        #expect(ExportMediaFormat.m4aAAC.contentType == .mpeg4Audio)
        #expect(ExportMediaFormat.alac.contentType == .mpeg4Audio)
        #expect(ExportMediaFormat.aiff.contentType == .aiff)
        #expect(ExportMediaFormat.flac.contentType.conforms(to: .audio))
        #expect(ExportMediaFormat.flac.displayName == "FLAC（無損壓縮）")
        #expect(ExportMediaFormat.m4aAAC.displayName == "M4A / AAC（高相容壓縮）")
        #expect(
            ExportMediaFormat.allCases.map(\.shortName) == [
                "WAV", "FLAC", "M4A", "ALAC", "AIFF", "MP4",
            ])
        #expect(ExportMediaFormat.flac.fileName(base: "Song") == "Song.flac")
    }

    @Test func qualityOptionsPerFormat() {
        #expect(ExportMediaFormat.wav.supportedBitDepths == [.bits16, .bits24, .float32])
        #expect(ExportMediaFormat.flac.supportedBitDepths == [.bits16, .bits24])
        #expect(ExportMediaFormat.alac.supportedBitDepths == [.bits16, .bits24])
        #expect(ExportMediaFormat.aiff.supportedBitDepths == [.bits16, .bits24])
        #expect(ExportMediaFormat.m4aAAC.supportedBitDepths.isEmpty)
        #expect(ExportMediaFormat.m4aAAC.supportedBitrates == [192, 256, 320])
        #expect(ExportMediaFormat.m4aAAC.defaultBitrateKbps == 256)
        #expect(ExportMediaFormat.wav.supportedBitrates.isEmpty)
        #expect(ExportMediaFormat.mp4Video.supportedBitDepths.isEmpty)
        #expect(ExportMediaFormat.mp4Video.supportedBitrates == [192, 256, 320])
        #expect(ExportMediaFormat.mp4Video.defaultBitrateKbps == 256)
        #expect(!ExportMediaFormat.mp4Video.isLossless)
        #expect(ExportMediaFormat.allCases.filter(\.needsTranscode).count == 5)
        #expect(!ExportMediaFormat.wav.needsTranscode)
        #expect(!ExportMediaFormat.m4aAAC.isLossless)
    }

    @Test func normalizingReplacesUnsupportedValues() {
        let float = ExportQuality(bitDepth: .float32, aacBitrateKbps: 128)
        #expect(float.normalized(for: .flac).bitDepth == .bits24)
        #expect(float.normalized(for: .wav).bitDepth == .float32)
        #expect(float.normalized(for: .m4aAAC).aacBitrateKbps == 256)
        #expect(ExportBitDepth(wav: .pcm16).wavFormat == .pcm16)
        #expect(ExportBitDepth.bits24.wavFormat == .pcm24)
    }
}

@Suite(TraditionalChinese()) struct ExportScopeTests {
    @Test @MainActor func choicesForQueueSelectionAndList() throws {
        let h = try Harness()
        defer { h.tearDown() }
        let a = h.item(try h.song("a.mid"))
        let b = h.item(try h.song("b.mid"))
        let c = h.item(try h.song("c.mid"))
        let cur = try h.song("cur.mid")

        let full = ExportScopePlanner.choices(
            currentTitle: "Cur", currentURL: cur, queue: [a, b],
            selected: [b], listItems: [a, b, c])
        #expect(full.map(\.scope) == [.currentSong, .allQueued, .selected, .wholeList])
        #expect(full[0].targets.map(\.title) == ["Cur"])
        #expect(full[1].targets.count == 2)
        #expect(full[1].title == "全部待播曲目（共 2 首）")
        #expect(full[2].title == "已選曲目（共 1 首）")
        #expect(full[3].title == "此清單全部曲目（共 3 首）")

        // No selection, not a list page: only the two always-present scopes.
        let basic = ExportScopePlanner.choices(
            currentTitle: nil, currentURL: nil, queue: [], selected: [], listItems: nil)
        #expect(basic.map(\.scope) == [.currentSong, .allQueued])
        #expect(basic.allSatisfy { !$0.isAvailable })
        #expect(!ExportScopePlanner.canExport(basic))
        #expect(ExportScopePlanner.canExport(full))

        // Empty list page adds no whole-list scope.
        let emptyList = ExportScopePlanner.choices(
            currentTitle: nil, currentURL: nil, queue: [a], selected: [], listItems: [])
        #expect(emptyList.map(\.scope) == [.currentSong, .allQueued])
        #expect(ExportScopePlanner.canExport(emptyList))
    }

    /// The current-song scope carries the governing queue row by
    /// identity (`activeRoutingItemID`), not the first row whose path
    /// matches the loaded file: duplicate rows for one file export
    /// with the sounding row's routing. Nil / stale / different-file
    /// ids leave the target row-less (legacy by-URL preferences).
    @Test @MainActor func currentSongScopeUsesActiveRoutingRowNotFirstPathMatch() throws {
        let h = try Harness()
        defer { h.tearDown() }
        let cur = try h.song("cur.mid")
        let other = try h.song("other.mid")
        var first = h.item(cur)
        first.title = "First"
        first.routing = .source("fluidsynth")
        var second = h.item(cur)
        second.title = "Second"
        second.routing = .standard(.xg)
        let otherRow = h.item(other)

        let active = ExportScopePlanner.choices(
            currentTitle: "Cur", currentURL: cur, queue: [first, second],
            selected: [], listItems: nil, activeRoutingItemID: second.id)
        let current = try #require(active.first { $0.scope == .currentSong })
        #expect(current.targets.count == 1)
        #expect(current.targets.first?.title == "Cur")
        #expect(current.targets.first?.item?.id == second.id)
        #expect(current.targets.first?.item?.routing == .standard(.xg))

        func currentItem(_ id: UUID?) throws -> PlaylistItem? {
            let choices = ExportScopePlanner.choices(
                currentTitle: "Cur", currentURL: cur, queue: [first, second, otherRow],
                selected: [], listItems: nil, activeRoutingItemID: id)
            return try #require(choices.first { $0.scope == .currentSong })
                .targets.first?.item
        }
        // No governing row (direct file load): legacy row-less target.
        #expect(try currentItem(nil) == nil)
        // Stale id not in the queue: never a path-based substitute.
        #expect(try currentItem(UUID()) == nil)
        // Id of a row for a different file: not attached to this song.
        #expect(try currentItem(otherRow.id) == nil)
        // The first row is used only when it is the active one.
        #expect(try currentItem(first.id)?.id == first.id)
    }

    @Test @MainActor func missingFilesAreCountedAsSkipped() throws {
        let h = try Harness()
        defer { h.tearDown() }
        let ok = h.item(try h.song("ok.mid"))
        let gone = PlaylistItem(
            title: "gone", bookmark: Data(),
            fallbackPath: h.root.appendingPathComponent("gone.mid").path)
        let choices = ExportScopePlanner.choices(
            currentTitle: nil, currentURL: nil, queue: [ok, gone], selected: [], listItems: nil)
        let queue = try #require(choices.first { $0.scope == .allQueued })
        #expect(queue.targets.count == 1)
        #expect(queue.skipped == 1)
        #expect(queue.title == "全部待播曲目（共 2 首）")
    }

    @Test @MainActor func wholeListTitleNamesTheExportedPlaylist() throws {
        let h = try Harness()
        defer { h.tearDown() }
        let a = h.item(try h.song("a.mid"))
        let b = h.item(try h.song("b.mid"))

        let named = ExportScopePlanner.choices(
            currentTitle: nil, currentURL: nil, queue: [], selected: [],
            listItems: [a, b], listName: "Boss 戰曲")
        let list = try #require(named.first { $0.scope == .wholeList })
        #expect(list.title == "「Boss 戰曲」全部曲目（共 2 首）")
        #expect(list.labelOverride == "Boss 戰曲")

        // Without a name (page-list export) the wording is unchanged.
        let plain = ExportScopePlanner.choices(
            currentTitle: nil, currentURL: nil, queue: [], selected: [], listItems: [a, b])
        #expect(try #require(plain.first { $0.scope == .wholeList }).title == "此清單全部曲目（共 2 首）")
        #expect(ExportScopeChoice(scope: .wholeList, targets: []).labelOverride == nil)
        // An empty name falls back to the generic wording.
        let blank = ExportScopeChoice(scope: .wholeList, targets: [], labelOverride: "")
        #expect(blank.title == "此清單全部曲目（共 0 首）")
    }

    @Test @MainActor func otherPlaylistWholeListResolvesItsOwnFilesAndSkips() throws {
        let h = try Harness()
        defer { h.tearDown() }
        let q = h.item(try h.song("queued.mid"))
        let a = h.item(try h.song("a.mid"))
        let b = h.item(try h.song("b.mid"))
        let gone = PlaylistItem(
            title: "gone", bookmark: Data(),
            fallbackPath: h.root.appendingPathComponent("gone.mid").path)

        // The queue (what the page shows) differs from the exported playlist.
        let choices = ExportScopePlanner.choices(
            currentTitle: nil, currentURL: nil, queue: [q], selected: [],
            listItems: [a, gone, b], listName: "Town Themes")
        let list = try #require(choices.first { $0.scope == .wholeList })
        #expect(list.targets.map(\.title) == ["a", "b"])
        #expect(list.skipped == 1)
        #expect(list.title == "「Town Themes」全部曲目（共 3 首）")
        #expect(list.isAvailable)
        #expect(ExportScopePlanner.canExport(choices))

        // All files missing: choice is present but not exportable (UI toasts instead of a sheet).
        let allGone = ExportScopePlanner.choices(
            currentTitle: nil, currentURL: nil, queue: [], selected: [],
            listItems: [gone], listName: "Lost")
        let lost = try #require(allGone.first { $0.scope == .wholeList })
        #expect(!lost.isAvailable)
        #expect(lost.skipped == 1)
    }

    @Test func uniqueBatchNamesUseTheFormatExtension() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try Data().write(to: dir.appendingPathComponent("Song.flac"))
        var taken: Set<String> = ["song (2).flac"]
        let url = ExportCoordinator.uniqueBatchURL(
            in: dir, base: "Song", fileExtension: "flac", taken: &taken)
        #expect(url.lastPathComponent == "Song (3).flac")
        // A same-named .wav does not collide with the .flac namespace.
        try Data().write(to: dir.appendingPathComponent("Other.wav"))
        var none = Set<String>()
        #expect(
            ExportCoordinator.uniqueBatchURL(
                in: dir, base: "Other", fileExtension: "m4a", taken: &none
            )
            .lastPathComponent == "Other.m4a")
    }
}

@Suite(TraditionalChinese()) struct ExportMediaIntegrationTests {
    @Test @MainActor func listeningMixExportModes() async throws {
        let h = try Harness()
        defer { h.tearDown() }
        let song = try h.song("mix.mid")
        let (targets, _) = ExportTarget.resolve(items: [h.item(song)])
        func export(_ mix: ExportCoordinator.Mix) async throws -> Data {
            let out = h.root.appendingPathComponent(UUID().uuidString + ".wav")
            h.player.exports.exportMedia(
                targets: targets, to: out, mediaFormat: .wav,
                quality: ExportQuality(bitDepth: .float32), rounds: 1, fade: 0, limit: 0.4,
                mix: mix)
            await h.waitForExportIdle()
            return try Data(contentsOf: out)
        }
        let source = try await export(.raw)
        h.player.updateMixerSettings { $0.reverbMix = 0.5 }
        let standard = try await export(.standard)
        h.player.updateMixerSettings { $0.crossfeed = true }
        let standardWithHeadphones = try await export(.standard)
        let headphones = try await export(.headphones)
        let raw = try await export(.raw)
        #expect(source.count > 44 && source == raw)
        #expect(standard == standardWithHeadphones)
        #expect(standard != source && headphones != standard)
    }

    @Test @MainActor func singleExportWritesEachFormat() async throws {
        let h = try Harness()
        defer { h.tearDown() }
        let p = h.player
        // Transcoded formats render into this test's own workspace, so a
        // parallel suite's in-flight exports never look like our leftovers.
        let workspace = h.root.appendingPathComponent("export-workspace", isDirectory: true)
        p.exports.temporaryWorkspaceRoot = workspace
        let song = try h.song("tune.mid")
        let (targets, _) = ExportTarget.resolve(items: [h.item(song)])
        for format in ExportMediaFormat.allCases where !format.isVideo {
            let out = h.root.appendingPathComponent(
                "single-\(format.rawValue).\(format.fileExtension)")
            p.exports.exportMedia(
                targets: targets, to: out, mediaFormat: format,
                quality: .default(for: format), rounds: 1, fade: 0, limit: 1)
            #expect(p.exports.exportFormatLabel == format.shortName)
            await h.waitForExportIdle()
            #expect(p.exports.exportFormatLabel == nil)
            let file = try AVAudioFile(forReading: out)
            #expect(file.fileFormat.channelCount == 2, "\(format)")
            #expect(file.length > 0, "\(format)")
            #expect(p.toasts.toasts.contains { $0.text == "\(format.shortName) 匯出完成" }, "\(format)")
        }
        // Temp render directories from this run are gone (the transcoded
        // formats created the workspace; only this test writes into it).
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: workspace.path)
        #expect(leftovers.isEmpty)
    }

    @Test @MainActor func batchExportUsesFormatExtensionAndNumbering() async throws {
        let h = try Harness()
        defer { h.tearDown() }
        let p = h.player
        let one = try h.song("one.mid")
        let two = try h.song("two.mid")
        let (targets, _) = ExportTarget.resolve(items: [h.item(one), h.item(two), h.item(one)])
        let outDir = h.root.appendingPathComponent("out", isDirectory: true)
        try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
        p.exports.exportMedia(
            targets: targets, to: outDir, mediaFormat: .flac,
            quality: .default(for: .flac), rounds: 1, fade: 0, limit: 1)
        await h.waitForExportIdle()
        let names = Set(try FileManager.default.contentsOfDirectory(atPath: outDir.path))
        #expect(names == ["one.flac", "one (2).flac", "two.flac"])
        for name in names {
            #expect(try AVAudioFile(forReading: outDir.appendingPathComponent(name)).length > 0)
        }
        #expect(p.toasts.toasts.contains { $0.text.contains("批次匯出完成（3 首）") })
    }

    @Test @MainActor func cancelledTranscodeExportLeavesNoPartialFile() async throws {
        let h = try Harness()
        defer { h.tearDown() }
        let p = h.player
        let (targets, _) = ExportTarget.resolve(items: [h.item(try h.song("slow.mid"))])
        let out = h.root.appendingPathComponent("slow.m4a")
        p.exports.exportMedia(
            targets: targets, to: out, mediaFormat: .m4aAAC,
            quality: .default(for: .m4aAAC), rounds: 99, fade: 0, limit: 120)
        p.exports.cancelExport()
        await h.waitForExportIdle()
        #expect(p.exports.exportProgress == nil)
        #expect(!FileManager.default.fileExists(atPath: out.path))
        let hidden = try FileManager.default.contentsOfDirectory(atPath: h.root.path)
            .filter { $0.hasPrefix(".") }
        #expect(hidden.isEmpty)
    }

    @Test @MainActor func mp4ExportThroughViewModelSingleAndBatch() async throws {
        let h = try Harness()
        defer { h.tearDown() }
        let p = h.player
        var video = VideoExportSettings()
        video.resolution = .hd720
        video.showTitle = true  // subtitle only draws with the title on
        video.customSubtitle = "Test"
        // Single file.
        let one = try h.song("one.mid")
        let two = try h.song("two.mid")
        let (single, _) = ExportTarget.resolve(items: [h.item(one)])
        let out = h.root.appendingPathComponent("single.mp4")
        p.exports.exportMedia(
            targets: single, to: out, mediaFormat: .mp4Video,
            quality: .default(for: .mp4Video), rounds: 1, fade: 0, limit: 1,
            videoSettings: video)
        #expect(p.exports.exportFormatLabel == "MP4")
        await h.waitForExportIdle()
        let asset = AVURLAsset(url: out)
        #expect(try await asset.loadTracks(withMediaType: .video).count == 1)
        #expect(try await asset.loadTracks(withMediaType: .audio).count == 1)
        #expect(p.toasts.toasts.contains { $0.text == "MP4 匯出完成" })
        // Batch.
        let (targets, _) = ExportTarget.resolve(items: [h.item(one), h.item(two)])
        let outDir = h.root.appendingPathComponent("mp4s", isDirectory: true)
        try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
        p.exports.exportMedia(
            targets: targets, to: outDir, mediaFormat: .mp4Video,
            quality: .default(for: .mp4Video), rounds: 1, fade: 0, limit: 1,
            videoSettings: video)
        await h.waitForExportIdle()
        #expect(
            Set(try FileManager.default.contentsOfDirectory(atPath: outDir.path)) == [
                "one.mp4", "two.mp4",
            ])
        // No hidden temp mp4 left behind next to the results.
        #expect(
            try FileManager.default.contentsOfDirectory(atPath: outDir.path).allSatisfy {
                !$0.hasPrefix(".")
            })
    }

    @Test @MainActor func legacyWAVEntryPointStillWorks() async throws {
        let h = try Harness()
        defer { h.tearDown() }
        let p = h.player
        let (targets, _) = ExportTarget.resolve(items: [h.item(try h.song("legacy.mid"))])
        let out = h.root.appendingPathComponent("legacy.wav")
        p.exports.exportWAV(targets: targets, to: out, format: .pcm16, rounds: 1, fade: 0, limit: 1)
        await h.waitForExportIdle()
        #expect(try Data(contentsOf: out).count > 44)
        #expect(p.toasts.toasts.contains { $0.text == "WAV 匯出完成" })
    }
}
