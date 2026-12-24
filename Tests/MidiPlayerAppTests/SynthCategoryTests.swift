// SPDX-License-Identifier: GPL-3.0-or-later
// 合成器種類: category parsing, playlist + queue aggregation, and the
// library scan hooks it depends on (reinspect / scan-generation upgrade).

import AppKit
import Foundation
import MidiEngineCore
import MidiEngineKit
import SwiftUI
import Testing

@testable import MidiPlayerAppKit

private func item(
    _ title: String, path: String, standard: String? = nil, duration: Double? = nil
) -> PlaylistItem {
    PlaylistItem(
        title: title, bookmark: Data(), fallbackPath: path,
        durationSec: duration, standard: standard)
}

private func scanned(
    _ item: PlaylistItem, standards: [String], inspected: Bool = true, duration: Double? = nil
) -> LibraryEntry {
    LibraryEntry(
        item: item, folderName: "x", durationSeconds: duration, standards: standards,
        inspected: inspected)
}

@Suite(TraditionalChinese()) struct SynthCategoryTests {
    @Test func parseAcceptsRawValuesAndDisplayNames() {
        #expect(SynthCategory.parse("mt32") == .mt32)
        #expect(SynthCategory.parse("gs") == .gs)
        #expect(SynthCategory.parse("xg") == .xg)
        #expect(SynthCategory.parse("gm2") == .gm2)
        #expect(SynthCategory.parse("gm1") == .gm)
        #expect(SynthCategory.parse("MT-32") == .mt32)
        #expect(SynthCategory.parse("GS") == .gs)
        #expect(SynthCategory.parse("XG") == .xg)
        #expect(SynthCategory.parse("GM2") == .gm2)
        #expect(SynthCategory.parse("GM") == .gm)
        #expect(SynthCategory.parse("Mt-32") == .mt32)
        #expect(SynthCategory.parse(" xG ") == .xg)
        // Every engine standard maps to a primary category.
        for standard in MIDIStandard.allCases {
            #expect(SynthCategory.parse(standard.rawValue) != .unidentified)
        }
    }

    @Test func parseFallsBackToUnidentified() {
        #expect(SynthCategory.parse(nil) == .unidentified)
        #expect(SynthCategory.parse("") == .unidentified)
        #expect(SynthCategory.parse("待辨識") == .unidentified)
        #expect(SynthCategory.parse("roland") == .unidentified)
    }

    @Test func categoryMetadata() {
        #expect(SynthCategory.primaryCategories == [.mt32, .gs, .xg, .gm2, .gm, .play5])
        #expect(SynthCategory.mt32.title == "MT-32")
        #expect(SynthCategory.mt32.symbolName == "cpu")
        #expect(SynthCategory.gs.symbolName == "dial.medium")
        #expect(SynthCategory.xg.symbolName == "waveform")
        #expect(SynthCategory.gm2.symbolName == "pianokeys.inverse")
        #expect(SynthCategory.gm.symbolName == "pianokeys")
        #expect(SynthCategory.unidentified.title == "待辨識")
        #expect(SynthCategory.unidentified.symbolName == "questionmark.circle")
        #expect(Set(SynthCategory.allCases.map(\.symbolName)).count == SynthCategory.allCases.count)
    }

    @Test func play5FormatWinsOverFallbackGM() {
        let track = item("PLAY5", path: "/m/entry_21.M", standard: "GM")
        let entry = LibraryEntry(
            item: track, folderName: "m", formatDescription: "PLAY5/Type 1", container: .play5,
            standards: ["gm1"], inspected: true)
        #expect(SynthTrackCatalog.category(for: track, inspected: entry) == .play5)
        #expect(entry.primaryStandardLabel == "PLAY5")
        #expect(SynthCategory.parse("PLAY5") == .play5)
    }

    // MARK: Catalog

    @Test func mergesPlaylistsAndQueueDedupingByNormalizedPath() {
        let a = item("Alpha", path: "/music/a/alpha.mid", standard: "GS")
        let aInQueue = item("Alpha", path: "/music//a/./alpha.mid", standard: "GS")  // same file
        let b = item("Beta", path: "/music/b/beta.mid", standard: "XG")
        let c = item("Gamma", path: "/music/c/gamma.mid", standard: "GM")
        let listOne = PlaylistDocument(name: "清單一", items: [a, b])
        let listTwo = PlaylistDocument(name: "清單二", items: [b, a])
        let entries = SynthTrackCatalog.build(
            playlists: [listOne, listTwo], queue: [aInQueue, c], inspectedByPath: [:])
        #expect(entries.count == 3)
        let alpha = entries.first { $0.item.title == "Alpha" }
        #expect(alpha?.sourceNames == ["清單一", "清單二", "待播清單"])
        #expect(alpha?.id == a.id)  // playlist reference wins over the queue copy
        #expect(alpha?.normalizedPath == "/music/a/alpha.mid")
        #expect(alpha?.folderName == "a")
        let beta = entries.first { $0.item.title == "Beta" }
        #expect(beta?.sourceNames == ["清單一", "清單二"])
        #expect(entries.first { $0.item.title == "Gamma" }?.sourceNames == ["待播清單"])
    }

    @Test func sourceNamesNeverRepeat() {
        let a = item("A", path: "/m/a.mid")
        let twice = PlaylistDocument(name: "同一張", items: [a, a])
        let entries = SynthTrackCatalog.build(
            playlists: [twice], queue: [a, a], inspectedByPath: [:])
        #expect(entries.count == 1)
        #expect(entries[0].sourceNames == ["同一張", "待播清單"])
    }

    @Test func scanResultWinsThenItemStandardThenUnidentified() {
        let scannedItem = item("Scanned", path: "/m/s.mid", standard: "MT-32")  // stale label
        let pendingItem = item("Pending", path: "/m/p.mid", standard: "XG")
        let emptyScan = item("EmptyScan", path: "/m/e.mid", standard: "GM2")
        let nothing = item("Nothing", path: "/m/n.mid")
        let unknownLabel = item("Weird", path: "/m/w.mid", standard: "待辨識")
        let inspected: [String: LibraryEntry] = [
            "/m/s.mid": scanned(scannedItem, standards: ["gs", "gm1"]),
            "/m/p.mid": scanned(pendingItem, standards: ["gs"], inspected: false),
            "/m/e.mid": scanned(emptyScan, standards: []),
        ]
        let entries = SynthTrackCatalog.build(
            playlists: [], queue: [scannedItem, pendingItem, emptyScan, nothing, unknownLabel],
            inspectedByPath: inspected)
        func category(_ title: String) -> SynthCategory? {
            entries.first { $0.item.title == title }?.category
        }
        #expect(category("Scanned") == .gs)  // newest scan beats the stored label
        #expect(category("Pending") == .xg)  // not scanned yet → item.standard
        #expect(category("EmptyScan") == .gm2)
        #expect(category("Nothing") == .unidentified)
        #expect(category("Weird") == .unidentified)
    }

    @Test func durationPrefersScanThenItem() {
        let withBoth = item("Both", path: "/m/b.mid", duration: 10)
        let onlyItem = item("OnlyItem", path: "/m/i.mid", duration: 20)
        let none = item("None", path: "/m/n.mid")
        let entries = SynthTrackCatalog.build(
            playlists: [], queue: [withBoth, onlyItem, none],
            inspectedByPath: ["/m/b.mid": scanned(withBoth, standards: ["gs"], duration: 99)])
        func duration(_ title: String) -> Double? {
            entries.first { $0.item.title == title }?.durationSeconds
        }
        #expect(duration("Both") == 99)
        #expect(duration("OnlyItem") == 20)
        #expect(duration("None") == nil)
    }

    @Test func sortsNaturallyByTitle() {
        let titles = ["Track 10", "track 2", "Boss", "Ärger", "Track 1"]
        let queue = titles.enumerated().map { item($1, path: "/m/\($0).mid") }
        let entries = SynthTrackCatalog.build(playlists: [], queue: queue, inspectedByPath: [:])
        #expect(entries.map(\.item.title) == ["Ärger", "Boss", "Track 1", "track 2", "Track 10"])
    }

    @Test func emptyInputsGiveEmptyCatalog() {
        #expect(SynthTrackCatalog.build(playlists: [], queue: [], inspectedByPath: [:]).isEmpty)
        let blank = PlaylistDocument(name: "空")
        #expect(
            SynthTrackCatalog.build(playlists: [blank], queue: [], inspectedByPath: [:]).isEmpty)
    }

    @Test func manualOverrideBeatsScanAndStoredLabel() {
        let a = item("A", path: "/m/a.mid", standard: "GM")  // stale label
        let inspected = scanned(a, standards: ["gs"])  // newest detector says GS
        let entries = SynthTrackCatalog.build(
            playlists: [], queue: [a],
            inspectedByPath: ["/m/a.mid": inspected],
            overridesByPath: ["/m/a.mid": .mt32])
        #expect(entries.first?.category == .mt32)
        #expect(
            SynthTrackCatalog.category(
                for: a, inspected: inspected, standardOverride: .mt32) == .mt32)
    }

    // MARK: Row layout

    /// 長曲名在 270pt 的待播清單欄（扣列表邊距後約 230pt）不得折行或超出欄寬。
    @Test(arguments: ["zh-Hant", "ja", "en"])
    @MainActor func queueRowFitsLongTitleWithoutWrapping(language: String) throws {
        let long = item(
            "A Much Longer Song Title Than The Queue Column Can Hold In One Piece (Extended Mix)",
            path: "/m/long.mid", duration: 240)
        let column: CGFloat = 230  // 270pt 欄寬扣掉列表左右邊距
        // (自動辨識, 手動指定) 兩種徽章狀態
        let states: [(SynthCategory, MIDIStandard?)] = [(.unidentified, nil), (.mt32, .mt32)]
        let resources = try #require(Bundle.module.resourceURL)
        let bundle = try #require(Bundle(url: resources.appendingPathComponent(language + ".lproj")))
        L10n.$bundle.withValue(bundle) {
            for (category, override) in states {
                let host = NSHostingController(
                    rootView: QueueRow(
                        item: long, index: 0, isCurrent: false, category: category,
                        standardOverride: override))
                let narrow = host.sizeThatFits(in: CGSize(width: column, height: 400))
                let wide = host.sizeThatFits(in: CGSize(width: 1200, height: 400))
                #expect(narrow.width <= column, "\(category): 超出欄寬 \(narrow.width)")
                #expect(abs(narrow.height - wide.height) < 0.5, "\(category): 折行")
            }
        }
    }

    /// 徽章只比右端時間左側的一小段：同一首短曲、同樣時間與寬度下，GM／GS 與
    /// 自動／手動 GS 必須渲染不同；把徽章移除時兩兩相同，測試就會失敗。
    @Test @MainActor func queueRowBadgeTracksStandardAndOverride() throws {
        func render(_ category: SynthCategory, _ standard: MIDIStandard?) throws -> Data {
            let width: CGFloat = 240, scale: CGFloat = 2, band: CGFloat = 64
            let renderer = ImageRenderer(
                content: QueueRow(
                    item: item("Tiny", path: "/m/t.mid", duration: 3), index: 0,
                    isCurrent: false, category: category, standardOverride: standard
                )
                .frame(width: width)
                .environment(\.colorScheme, .light))
            renderer.scale = scale
            renderer.proposedSize = ProposedViewSize(width: width, height: nil)
            let full = try #require(renderer.cgImage, "ImageRenderer 沒有輸出 CGImage")
            // 從右端往左：列尾內距 space4、時間欄 44、間距 space8，左邊就是徽章帶。
            let box = CGRect(
                x: (width - 4 - 44 - 8 - band) * scale, y: 0, width: band * scale,
                height: CGFloat(full.height))
            let crop = try #require(full.cropping(to: box.integral), "徽章帶裁切失敗")
            let bitmap = NSBitmapImageRep(cgImage: crop)
            return try #require(
                bitmap.representation(using: .png, properties: [:]), "PNG 編碼失敗")
        }
        let gm = try render(.gm, nil)
        let gs = try render(.gs, nil)
        let manualGS = try render(.gs, .gs)
        let again = try render(.gs, nil)
        try #require(again == gs, "ImageRenderer 不穩定，比較不可靠")
        #expect(gm != gs, "GM 與 GS 的徽章帶相同")
        #expect(gs != manualGS, "自動與手動 GS 的徽章帶相同")
    }
}

// MARK: - Library scan hooks

private final class Detected: @unchecked Sendable {
    private let lock = NSLock()
    private var standard: MIDIStandard
    private var count = 0
    init(_ standard: MIDIStandard) { self.standard = standard }
    func set(_ s: MIDIStandard) { lock.withLock { standard = s } }
    var calls: Int { lock.withLock { count } }
    func inspect(_ url: URL) -> SongMetadata {
        lock.withLock {
            count += 1
            return SongMetadata(
                title: url.lastPathComponent, url: url, formatDescription: "SMF Type 1",
                container: .smf, durationSeconds: 5, segmentCount: 1, trackCount: 1,
                standards: [standard])
        }
    }
}

@Suite(TraditionalChinese()) @MainActor struct SynthLibraryHookTests {
    private func midi() -> Data {
        let track: [UInt8] = [0, 0x90, 60, 90, 0x83, 0x60, 0x80, 60, 0, 0, 0xff, 0x2f, 0]
        return Data(
            [
                0x4d, 0x54, 0x68, 0x64, 0, 0, 0, 6, 0, 0, 0, 1, 1, 0xe0,
                0x4d, 0x54, 0x72, 0x6b, 0, 0, 0, UInt8(track.count),
            ] + track)
    }

    private func tempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func song(_ name: String, in dir: URL) throws -> URL {
        let url = dir.appendingPathComponent(name)
        try midi().write(to: url)
        return url
    }

    private func wait(_ timeout: TimeInterval = 10, _ condition: @MainActor () -> Bool) async
        -> Bool
    {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(30))
        }
        return condition()
    }

    @Test func entriesByNormalizedPathKeysTheLibrary() throws {
        let music = try tempDir()
        let one = try song("one.mid", in: music)
        let store = LibraryStore(directory: try tempDir(), inspector: { Detected(.gs).inspect($0) })
        store.add(urls: [one])
        let map = store.entriesByNormalizedPath()
        #expect(map.count == 1)
        #expect(map[SynthTrackCatalog.normalizedPath(one.path)]?.item.title == "one")
    }

    @Test func reinspectResetsAndRescansKnownFile() async throws {
        let music = try tempDir()
        let one = try song("one.mid", in: music)
        let detected = Detected(.gm1)
        let store = LibraryStore(directory: try tempDir(), inspector: { detected.inspect($0) })
        store.add(urls: [one])
        #expect(await store.waitForInspection())
        #expect(store.entries.first?.standards == ["gm1"])
        let callsBefore = detected.calls

        detected.set(.gs)  // the detector got smarter
        store.reinspect(urls: [one])
        #expect(store.entries.first?.inspected == false)  // reset right away
        #expect(await store.waitForInspection())
        #expect(store.entries.first?.standards == ["gs"])
        #expect(detected.calls > callsBefore)
        #expect(store.entries.count == 1)  // no duplicate row
    }

    @Test func reinspectAddsUnknownFilesAndIgnoresMissingOnes() async throws {
        let music = try tempDir()
        let known = try song("known.mid", in: music)
        let fresh = try song("fresh.mid", in: music)
        let ghost = music.appendingPathComponent("ghost.mid")  // never created
        let detected = Detected(.xg)
        let store = LibraryStore(directory: try tempDir(), inspector: { detected.inspect($0) })
        store.add(urls: [known])
        #expect(await store.waitForInspection())
        store.reinspect(urls: [fresh, ghost])
        #expect(store.entries.count == 2)  // fresh added, ghost has no file
        #expect(await store.waitForInspection())
        #expect(store.entries.allSatisfy { $0.standards == ["xg"] })
    }

    @Test func revisionBumpsOnChanges() async throws {
        let music = try tempDir()
        let one = try song("one.mid", in: music)
        let store = LibraryStore(directory: try tempDir(), inspector: { Detected(.gs).inspect($0) })
        let r0 = store.revision
        store.add(urls: [one])
        #expect(store.revision > r0)
        let r1 = store.revision
        #expect(await store.waitForInspection())
        #expect(store.revision > r1)
    }

    @Test func libraryFromOlderDetectorGenerationIsScannedAgain() async throws {
        let music = try tempDir()
        let one = try song("one.mid", in: music)
        let dir = try tempDir()
        let old = LibraryStore(directory: dir, inspector: { Detected(.mt32).inspect($0) })
        old.add(urls: [one])
        #expect(await old.waitForInspection())
        #expect(old.entries.first?.standards == ["mt32"])

        // Make the file look like it was written by a previous app version.
        let fileURL = dir.appendingPathComponent("library.json")
        var json = try #require(
            JSONSerialization.jsonObject(with: Data(contentsOf: fileURL)) as? [String: Any])
        json.removeValue(forKey: "inspectorVersion")
        try JSONSerialization.data(withJSONObject: json).write(to: fileURL)

        let reloaded = LibraryStore(directory: dir, inspector: { Detected(.gs).inspect($0) })
        #expect(reloaded.entries.first?.inspected == false)  // loaded as "needs scan"
        #expect(await reloaded.waitForInspection())  // …and finishes by itself
        #expect(reloaded.entries.first?.standards == ["gs"])
    }

    @Test func currentGenerationLibraryIsNotScannedAgain() async throws {
        let music = try tempDir()
        let one = try song("one.mid", in: music)
        let dir = try tempDir()
        let first = LibraryStore(directory: dir, inspector: { Detected(.gs).inspect($0) })
        first.add(urls: [one])
        #expect(await first.waitForInspection())
        let detected = Detected(.xg)
        let reloaded = LibraryStore(directory: dir, inspector: { detected.inspect($0) })
        #expect(reloaded.entries.first?.inspected == true)
        try? await Task.sleep(for: .milliseconds(200))
        #expect(detected.calls == 0)
        #expect(reloaded.entries.first?.standards == ["gs"])
    }

    // MARK: View-model glue

    private func makePlayer(
        library: LibraryStore, root: URL,
        songPreferences: SongPreferencesStore? = nil
    ) throws -> PlayerViewModel {
        let suite = "midi-synth-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        let settings = SettingsStore(defaults: defaults)
        let engine = MIDIPlayerEngine(
            soundFontProfile: settings.soundFontProfile(), startAudio: false)
        return PlayerViewModel(
            engine: engine, settings: settings,
            playlistStore: PlaylistStore(baseDirectory: root.appendingPathComponent("lists")),
            romLibrary: MT32ROMLibrary(directory: root.appendingPathComponent("roms")),
            library: library, songPreferences: songPreferences)
    }

    @Test func playlistAndQueueSongsAreDetectedInTheBackground() async throws {
        let music = try tempDir()
        let listed = try song("listed.mid", in: music)
        let queued = try song("queued.mid", in: music)
        let root = try tempDir()
        let detected = Detected(.gs)
        let library = LibraryStore(directory: root, inspector: { detected.inspect($0) })
        let player = try makePlayer(library: library, root: root)

        player.playlistStore.createPlaylist(
            named: "我的清單", items: [player.playlistStore.makeItem(for: listed)])
        player.queueCoordinator.queue.appendItems([player.playlistStore.makeItem(for: queued)])
        #expect(library.entries.isEmpty)  // nothing indexed yet

        player.syncPlaylistStandardsToInspector()
        #expect(await wait { library.entries.count == 2 })
        #expect(await library.waitForInspection())

        player.refreshSynthCatalog()
        #expect(player.synthEntries.count == 2)
        #expect(player.synthCount(for: .gs) == 2)
        #expect(player.synthCount(for: .unidentified) == 0)
        #expect(player.synthEntries(for: .gs).map(\.item.title) == ["listed", "queued"])
        let listedEntry = try #require(player.synthEntries.first { $0.item.title == "listed" })
        #expect(listedEntry.sourceNames == ["我的清單"])
        #expect(listedEntry.durationSeconds == 5)
        #expect(player.synthCategory(for: listedEntry.item) == .gs)

        // The scan never loaded anything into the player.
        #expect(player.songMetadata == nil)
        #expect(player.transport.playbackState == .idle)
    }

    @Test func unscannedSongsShowAsUnidentifiedUntilTheScanFinishes() async throws {
        let music = try tempDir()
        let one = try song("one.mid", in: music)
        let root = try tempDir()
        let library = LibraryStore(directory: root, inspector: { _ in throw CancellationError() })
        let player = try makePlayer(library: library, root: root)
        player.queueCoordinator.queue.appendItems([player.playlistStore.makeItem(for: one)])
        player.refreshSynthCatalog()
        #expect(player.synthCount(for: .unidentified) == 1)
        #expect(player.synthEntries(for: .unidentified).first?.item.title == "one")
    }

    @Test func reinspectSynthTracksRescansThroughTheLibrary() async throws {
        let music = try tempDir()
        let one = try song("one.mid", in: music)
        let root = try tempDir()
        let detected = Detected(.gm1)
        let library = LibraryStore(directory: root, inspector: { detected.inspect($0) })
        let player = try makePlayer(library: library, root: root)
        player.queueCoordinator.queue.appendItems([player.playlistStore.makeItem(for: one)])
        player.syncPlaylistStandardsToInspector()
        #expect(await wait { library.entries.count == 1 })
        #expect(await library.waitForInspection())
        player.refreshSynthCatalog()
        #expect(player.synthCount(for: .gm) == 1)

        detected.set(.xg)
        player.reinspectSynthTracks(player.synthEntries)
        #expect(await library.waitForInspection())
        player.refreshSynthCatalog()
        #expect(player.synthCount(for: .xg) == 1)
        #expect(player.synthCount(for: .gm) == 0)
    }

    @Test func manualOverrideSurvivesReinspect() async throws {
        let music = try tempDir()
        let one = try song("one.mid", in: music)
        let root = try tempDir()
        let detected = Detected(.gm1)
        let library = LibraryStore(directory: root, inspector: { detected.inspect($0) })
        let prefs = try SongPreferencesStore(url: nil)
        let player = try makePlayer(
            library: library, root: root, songPreferences: prefs)
        player.queueCoordinator.queue.appendItems([player.playlistStore.makeItem(for: one)])
        player.syncPlaylistStandardsToInspector()
        #expect(await wait { library.entries.count == 1 })
        #expect(await library.waitForInspection())
        player.refreshSynthCatalog()
        #expect(player.synthCount(for: .gm) == 1)

        try prefs.setStandardOverride(.mt32, for: one)
        player.refreshSynthCatalog()
        #expect(player.synthCount(for: .mt32) == 1)
        #expect(player.synthCount(for: .gm) == 0)

        // 重新偵測 only updates the detector's answer; the manual value stays.
        detected.set(.xg)
        player.reinspectSynthTracks(player.synthEntries)
        #expect(await library.waitForInspection())
        player.refreshSynthCatalog()
        #expect(player.synthCount(for: .mt32) == 1)
        #expect(player.synthCount(for: .xg) == 0)

        try prefs.setStandardOverride(nil, for: one)
        player.refreshSynthCatalog()
        #expect(player.synthCount(for: .xg) == 1)
    }

    @Test func appendSynthEntriesSkipsSongsAlreadyQueued() async throws {
        let music = try tempDir()
        let a = try song("a.mid", in: music)
        let b = try song("b.mid", in: music)
        let root = try tempDir()
        let library = LibraryStore(directory: root, inspector: { Detected(.gs).inspect($0) })
        let player = try makePlayer(library: library, root: root)
        player.queueCoordinator.queue.appendItems([player.playlistStore.makeItem(for: a)])
        player.playlistStore.createPlaylist(
            named: "L",
            items: [player.playlistStore.makeItem(for: a), player.playlistStore.makeItem(for: b)])
        player.refreshSynthCatalog()
        #expect(player.synthEntries.count == 2)
        player.appendSynthEntriesToQueue(player.synthEntries)
        #expect(player.queueCoordinator.queue.queue.count == 2)  // a was already queued
        let paths = Set(
            player.queueCoordinator.queue.queue.map { SynthTrackCatalog.normalizedPath($0.fallbackPath) })
        #expect(paths == Set([a, b].map { SynthTrackCatalog.normalizedPath($0.path) }))
    }
}
