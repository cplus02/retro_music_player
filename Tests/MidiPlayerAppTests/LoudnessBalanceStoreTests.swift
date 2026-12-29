// SPDX-License-Identifier: GPL-3.0-or-later
// Per-song loudness record store.

import Foundation
import Testing

@testable import MidiPlayerAppKit

@Suite struct LoudnessBalanceStoreTests {
    @Test func recordsRoundTripAndKeyOnContent() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("loudness-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let song = dir.appendingPathComponent("song.mid")
        try Data([0x4D, 0x54, 0x68, 0x64]).write(to: song)
        let cacheURL = dir.appendingPathComponent("cache.json")
        let store = LoudnessBalanceStore(url: cacheURL)

        #expect(await store.record(for: song) == nil)
        await store.store(LoudnessRecord(lufs: -14.5, seconds: 74), for: song)
        #expect(await store.record(for: song)?.lufs == -14.5)

        // A second instance reads the file back.
        let reloaded = LoudnessBalanceStore(url: cacheURL)
        #expect(await reloaded.record(for: song)?.seconds == 74)

        // Editing the file changes the key, so it is measured again.
        let before = LoudnessBalanceStore.key(for: song)
        try Data([0x4D, 0x54, 0x68, 0x64, 0x00]).write(to: song)
        try FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSince1970: 1_800_000_000)], ofItemAtPath: song.path)
        let after = LoudnessBalanceStore.key(for: song)
        #expect(before != after, "key must follow content: \(before) vs \(after)")
        #expect(await reloaded.record(for: song) == nil)
    }
}
