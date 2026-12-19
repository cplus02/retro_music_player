// SPDX-License-Identifier: GPL-3.0-or-later
// Third-batch stage-1 micro-benchmarks for main-thread synchronous I/O.
// Gated by RMP_BENCH: without the env var every test returns immediately,
// so the normal five test targets never execute the measurements.
// Run: RMP_BENCH=1 swift test --filter MainThreadIOMicroBench
// Results are printed one line per measurement (median of 5) and, when
// RMP_BENCH_OUT is set, also appended to that file for before/after diffs.
// No hard timing assertions (wide sanity bounds only): numbers, not gates.

import Foundation
import MidiEngineKit
import Testing

@testable import MidiPlayerAppKit

private func benchEnabled() -> Bool {
    ProcessInfo.processInfo.environment["RMP_BENCH"] != nil
}

private func benchPrint(_ line: String) {
    print(line)
    if let out = ProcessInfo.processInfo.environment["RMP_BENCH_OUT"] {
        let url = URL(fileURLWithPath: out)
        let data = Data((line + "\n").utf8)
        if let handle = try? FileHandle(forWritingTo: url) {
            handle.seekToEndOfFile()
            handle.write(data)
            try? handle.close()
        } else {
            try? data.write(to: url)
        }
    }
}

private func benchMedianMs(_ samplesMs: [Double]) -> Double {
    let sorted = samplesMs.sorted()
    return sorted[sorted.count / 2]
}

private func benchMeasureMs(_ body: () -> Void) -> Double {
    let start = ContinuousClock.now
    body()
    let elapsed = start.duration(to: ContinuousClock.now)
    return Double(elapsed.components.seconds) * 1000
        + Double(elapsed.components.attoseconds) / 1e15
}

private func benchTempDir(_ tag: String) throws -> URL {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("rmp-bench-\(tag)-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
}

private func benchWriteTinyMIDI(_ url: URL) throws {
    try Data([
        0x4d, 0x54, 0x68, 0x64, 0, 0, 0, 6, 0, 1, 0, 1, 0x01, 0xe0,
        0x4d, 0x54, 0x72, 0x6b, 0, 0, 0, 4, 0x00, 0xff, 0x2f, 0x00,
    ]).write(to: url)
}

// MARK: - C1 LibraryStore metadata tables

private struct BenchLibraryFile: Codable {
    var schemaVersion = 1
    var inspectorVersion = 4
    var entries: [LibraryEntry]
}

/// N indexed rows with real bookmarks (files on disk), optionally pre-inspected.
@MainActor
private func makeLibraryBenchStore(count: Int, inspected: Bool) throws -> LibraryStore {
    let root = try benchTempDir("c1")
    let music = root.appendingPathComponent("music", isDirectory: true)
    try FileManager.default.createDirectory(at: music, withIntermediateDirectories: true)
    var entries: [LibraryEntry] = []
    entries.reserveCapacity(count)
    for i in 0..<count {
        let url = music.appendingPathComponent("f\(i).mid")
        try benchWriteTinyMIDI(url)
        let bookmark = try BookmarkResolver.makeBookmark(for: url)
        let item = PlaylistItem(
            title: "f\(i).mid", bookmark: bookmark, fallbackPath: url.path)
        entries.append(
            LibraryEntry(
                item: item, folderName: "music",
                durationSeconds: inspected ? 12.5 : nil,
                segmentCount: inspected ? 1 : nil,
                inspected: inspected))
    }
    let storeDir = root.appendingPathComponent("lib", isDirectory: true)
    try FileManager.default.createDirectory(at: storeDir, withIntermediateDirectories: true)
    let data = try JSONEncoder().encode(BenchLibraryFile(entries: entries))
    try data.write(to: storeDir.appendingPathComponent("library.json"))
    return LibraryStore(
        directory: storeDir,
        inspector: { url in
            // Simulate a real (slow-ish) static preflight so the background
            // scan paces like production and the view-side polls between
            // revisions instead of coalescing the whole scan.
            try? await Task.sleep(for: .milliseconds(1))
            return SongMetadata(
                title: url.lastPathComponent, url: url,
                formatDescription: "SMF Type 1", container: .smf,
                durationSeconds: 12.5, segmentCount: 1, trackCount: 1, standards: [.gm1])
        },
        persists: true)
}

@MainActor
private func benchC1RebuildMs(count: Int) throws -> Double {
    // One fresh store per rep so the metadata cache is cold each time;
    // the first durationLookup() call rebuilds both tables.
    var samples: [Double] = []
    for _ in 0..<5 {
        let store = try makeLibraryBenchStore(count: count, inspected: true)
        samples.append(benchMeasureMs { _ = store.durationLookup() })
    }
    return benchMedianMs(samples)
}

@MainActor
private func benchC1ScanSimulationMs(count: Int) async throws -> (
    totalMs: Double, rebuilds: Int, resolvesEstimate: Int, wallMs: Double
) {
    let store = try makeLibraryBenchStore(count: count, inspected: false)
    let wallStart = ContinuousClock.now
    var totalMs = 0.0
    var rebuilds = 0
    var resolvesEstimate = 0
    var lastRevision = store.revision
    let deadline = Date().addingTimeInterval(300)
    while !store.entries.allSatisfy(\.inspected) {
        if store.revision != lastRevision {
            lastRevision = store.revision
            totalMs += benchMeasureMs { _ = store.durationLookup() }
            rebuilds += 1
            // Each rebuild resolves bookmarks for every inspected entry
            // that carries a duration/segment value (all of them here).
            resolvesEstimate += store.entries.count(where: \.inspected)
        }
        if Date() > deadline { break }
        try? await Task.sleep(for: .milliseconds(1))
    }
    let wall = wallStart.duration(to: ContinuousClock.now)
    let wallMs = Double(wall.components.seconds) * 1000 + Double(wall.components.attoseconds) / 1e15
    return (totalMs, rebuilds, resolvesEstimate, wallMs)
}

@Suite(.serialized) struct MainThreadIOMicroBenchTests {
    @Test @MainActor func benchC1LibraryMetadataTables() async throws {
        guard benchEnabled() else { return }
        benchPrint("BENCH C1 LibraryStore metadata tables (median of 5 unless noted)")
        var rebuildByCount: [Int: Double] = [:]
        for count in [1000, 5000, 20000] {
            let ms = try benchC1RebuildMs(count: count)
            rebuildByCount[count] = ms
            benchPrint(
                "BENCH C1a N=\(count) durationLookupRebuildMs=\(String(format: "%.3f", ms)) median5 resolvesPerRebuild=\(count)"
            )
        }
        let full = try await benchC1ScanSimulationMs(count: 1000)
        benchPrint(
            "BENCH C1b N=1000 scanTotalLookupMs=\(String(format: "%.3f", full.totalMs)) rebuilds=\(full.rebuilds) resolvesEst=\(full.resolvesEstimate) wallMs=\(String(format: "%.3f", full.wallMs))"
        )
        // Larger scans are projected from the measured linear rebuild cost
        // (average inspected rows during a scan ≈ N/2): running the literal
        // O(N^2) simulation at 20000 would take minutes of wall time.
        for count in [5000, 20000] {
            let perRebuild = rebuildByCount[count] ?? 0
            let projected = perRebuild * Double(count) / 2
            let resolves = count * (count + 1) / 2
            benchPrint(
                "BENCH C1b N=\(count) extrapolatedScanLookupMs=\(String(format: "%.3f", projected)) resolvesEst=\(resolves) (from C1a linearity; not run literally)"
            )
        }
        #expect((rebuildByCount[20000] ?? .infinity) < 60_000)
    }

    @Test @MainActor func benchC2PlaylistStoreSyncIO() async throws {
        guard benchEnabled() else { return }
        benchPrint("BENCH C2 PlaylistStore synchronous IO (median of 5)")
        // Shared song files + one item set reused by every playlist.
        let root = try benchTempDir("c2")
        let music = root.appendingPathComponent("music", isDirectory: true)
        try FileManager.default.createDirectory(at: music, withIntermediateDirectories: true)
        let maxN = 2000
        var sharedItems: [PlaylistItem] = []
        sharedItems.reserveCapacity(maxN)
        for i in 0..<maxN {
            let url = music.appendingPathComponent("s\(i).mid")
            try benchWriteTinyMIDI(url)
            let bookmark = try BookmarkResolver.makeBookmark(for: url)
            sharedItems.append(
                PlaylistItem(
                    title: "s\(i).mid", bookmark: bookmark, fallbackPath: url.path,
                    durationSec: 12.5))
        }

        func makeStore(playlists p: Int, items n: Int) throws -> (PlaylistStore, [UUID]) {
            let dir = root.appendingPathComponent(
                "lists-\(p)-\(n)-\(UUID().uuidString)", isDirectory: true)
            let store = PlaylistStore(baseDirectory: dir, metadataProvider: nil)
            var ids: [UUID] = []
            let slice = Array(sharedItems.prefix(n))
            for k in 0..<p {
                let doc = store.createPlaylist(named: "L\(k)", items: slice)
                ids.append(doc.id)
            }
            return (store, ids)
        }

        func medianOp(_ runs: [() -> Void]) -> Double {
            benchMedianMs(runs.map { benchMeasureMs($0) })
        }

        for (p, n) in [(10, 500), (10, 2000), (50, 500), (50, 2000)] {
            let (store, ids) = try makeStore(playlists: p, items: n)
            let target = ids[0]
            // rename: alternate between two names so every rep really saves.
            var renameFlip = false
            let renameMs = medianOp(
                (0..<5).map { _ in
                    {
                        renameFlip.toggle()
                        store.rename(id: target, to: renameFlip ? "RenamedA" : "RenamedB")
                    }
                })
            benchPrint(
                "BENCH C2 P=\(p) N=\(n) op=rename ms=\(String(format: "%.3f", renameMs)) median5")
            // removeItems: remove one fresh tail item per rep.
            var removeCursor = n - 1
            let removeMs = medianOp(
                (0..<5).map { _ in
                    {
                        // Re-read ids cheaply from the loaded document each rep.
                        if let doc = store.loadDocument(id: target),
                            doc.items.indices.contains(removeCursor)
                        {
                            store.removeItems(ids: [doc.items[removeCursor].id], from: target)
                        }
                        removeCursor -= 1
                    }
                })
            benchPrint(
                "BENCH C2 P=\(p) N=\(n) op=removeItems1 ms=\(String(format: "%.3f", removeMs)) median5"
            )
            var moveFlip = false
            let moveMs = medianOp(
                (0..<5).map { _ in
                    {
                        moveFlip.toggle()
                        if moveFlip {
                            store.moveItems(from: IndexSet(integer: 0), to: 1, in: target)
                        } else {
                            store.moveItems(from: IndexSet(integer: 1), to: 0, in: target)
                        }
                    }
                })
            benchPrint(
                "BENCH C2 P=\(p) N=\(n) op=moveItems ms=\(String(format: "%.3f", moveMs)) median5")
            var skipFlip = false
            let skipMs = medianOp(
                (0..<5).map { _ in
                    {
                        skipFlip.toggle()
                        store.updateShortTrackSkip(
                            skipFlip
                                ? ShortTrackSkipPreference(enabled: true, thresholdSeconds: 10)
                                : nil,
                            for: target)
                    }
                })
            benchPrint(
                "BENCH C2 P=\(p) N=\(n) op=updateShortTrackSkip ms=\(String(format: "%.3f", skipMs)) median5"
            )
            let refreshMs = medianOp((0..<5).map { _ in { store.refreshLibrary() } })
            benchPrint(
                "BENCH C2 P=\(p) N=\(n) op=refreshLibraryOnly ms=\(String(format: "%.3f", refreshMs)) median5"
            )
        }
    }

    @Test func benchC3SongPreferencesFingerprint() throws {
        guard benchEnabled() else { return }
        benchPrint("BENCH C3 SongPreferencesStore fingerprint (median of 5)")
        let root = try benchTempDir("c3")
        for sizeMB in [1, 10, 100] {
            let file = root.appendingPathComponent("song\(sizeMB).mid")
            let data = Data(repeating: 0x5a, count: sizeMB * 1024 * 1024)
            try data.write(to: file)
            var missSamples: [Double] = []
            var hitSamples: [Double] = []
            for rep in 0..<5 {
                let dbURL = root.appendingPathComponent("prefs-\(sizeMB)-\(rep).sqlite")
                let store = try SongPreferencesStore(url: dbURL)
                missSamples.append(benchMeasureMs { _ = try? store.fingerprint(of: file) })
                hitSamples.append(benchMeasureMs { _ = try? store.fingerprint(of: file) })
            }
            benchPrint(
                "BENCH C3 sizeMB=\(sizeMB) fingerprintMissMs=\(String(format: "%.3f", benchMedianMs(missSamples))) median5 fingerprintHitMs=\(String(format: "%.3f", benchMedianMs(hitSamples))) median5"
            )
        }
    }
}
