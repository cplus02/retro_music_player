// SPDX-License-Identifier: GPL-3.0-or-later
// Master-volume keyboard steps, mute toggle, queue-column visibility and the
// compact transport capsule's layout budget: exercises the view-model logic
// against a silent (no-audio) engine plus one hosted SwiftUI measurement.

import Foundation
import MidiEngineKit
import SwiftUI
import Testing

@testable import MidiPlayerAppKit

@MainActor
private final class Harness {
    let player: PlayerViewModel
    let root: URL
    let suite: String
    let defaults: UserDefaults

    init() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        suite = "midi-shortcut-actions-\(UUID().uuidString)"
        defaults = try #require(UserDefaults(suiteName: suite))
        let settings = SettingsStore(defaults: defaults)
        let engine = MIDIPlayerEngine(
            soundFontProfile: settings.soundFontProfile(), startAudio: false)
        player = PlayerViewModel(
            engine: engine, settings: settings,
            playlistStore: PlaylistStore(baseDirectory: root.appendingPathComponent("lists")),
            romLibrary: MT32ROMLibrary(directory: root.appendingPathComponent("roms")))
    }

    func tearDown() {
        try? FileManager.default.removeItem(at: root)
        defaults.removePersistentDomain(forName: suite)
    }
}

@Suite struct PlayerViewModelShortcutActionsTests {
    @Test @MainActor func stepMasterGainClampsToRange() async throws {
        let h = try Harness()
        defer { h.tearDown() }
        let p = h.player

        p.settings.masterGainDB = 0
        await p.stepMasterGain(by: 3)
        #expect(p.settings.masterGainDB == 3)
        await p.stepMasterGain(by: 3)
        #expect(p.settings.masterGainDB == 6)
        await p.stepMasterGain(by: 3)
        #expect(p.settings.masterGainDB == 6)  // clamped at +6

        p.settings.masterGainDB = -58
        await p.stepMasterGain(by: -3)
        #expect(p.settings.masterGainDB == -60)
        await p.stepMasterGain(by: -3)
        #expect(p.settings.masterGainDB == -60)  // clamped at −60

        await p.stepMasterGain(by: 3)
        #expect(p.settings.masterGainDB == -57)
    }

    @Test @MainActor func muteTogglePreservesPersistedGain() async throws {
        let h = try Harness()
        defer { h.tearDown() }
        let p = h.player

        p.settings.masterGainDB = -9
        #expect(p.isMasterMuted == false)
        await p.toggleMasterMute()
        #expect(p.isMasterMuted == true)
        #expect(p.settings.masterGainDB == -9)  // persisted value untouched

        await p.toggleMasterMute()
        #expect(p.isMasterMuted == false)
        #expect(p.settings.masterGainDB == -9)
    }

    @Test @MainActor func steppingUpWhileMutedUnmutes() async throws {
        let h = try Harness()
        defer { h.tearDown() }
        let p = h.player

        p.settings.masterGainDB = -12
        await p.toggleMasterMute()
        #expect(p.isMasterMuted == true)
        await p.stepMasterGain(by: 3)
        #expect(p.isMasterMuted == false)
        #expect(p.settings.masterGainDB == -9)  // pre-mute level + 3 dB
    }

    @Test @MainActor func manualGainClearsMute() async throws {
        let h = try Harness()
        defer { h.tearDown() }
        let p = h.player

        p.settings.masterGainDB = -6
        await p.toggleMasterMute()
        #expect(p.isMasterMuted == true)
        await p.setMasterGain(-3)
        #expect(p.isMasterMuted == false)
        #expect(p.settings.masterGainDB == -3)
    }

    @Test @MainActor func queueColumnVisibleDefaultsTrueAndPersists() throws {
        let suite = "midi-queue-visible-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = SettingsStore(defaults: defaults)
        #expect(store.queueColumnVisible == true)
        store.queueColumnVisible = false
        #expect(store.queueColumnVisible == false)
        // A fresh store over the same defaults reads the persisted value.
        let reread = SettingsStore(defaults: defaults)
        #expect(reread.queueColumnVisible == false)
        reread.queueColumnVisible = true
        #expect(SettingsStore(defaults: defaults).queueColumnVisible == true)
    }

    @Test @MainActor func queueColumnWidthDefaultsPersistsAndClamps() throws {
        let suite = "midi-queue-width-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = SettingsStore(defaults: defaults)
        #expect(store.queueColumnWidth == 360)
        store.queueColumnWidth = 417.5
        store.queueColumnVisible = false
        let reread = SettingsStore(defaults: defaults)
        #expect(reread.queueColumnWidth == 417.5)
        reread.queueColumnVisible = true
        #expect(reread.queueColumnWidth == 417.5)

        // 分別驗證寫進偏好的原值，以及讀到異常值的處理。
        let cases: [(Double, Double)] = [(120, 300), (900, 600), (.nan, 360), (.infinity, 360)]
        for (input, expected) in cases {
            store.queueColumnWidth = input
            #expect(defaults.double(forKey: "queueColumnWidth") == expected)
            defaults.set(input, forKey: "queueColumnWidth")
            #expect(store.queueColumnWidth == expected)
        }
    }

    @Test @MainActor func compactCapsuleFitsNarrowMainColumn() throws {
        let h = try Harness()
        defer { h.tearDown() }
        // 960pt 視窗扣掉左右欄各 300、分隔線 1 與膠囊外距 16。
        let available: CGFloat = 343
        h.player.queueCoordinator.setShortTrackSkipThreshold(600)
        for enabled in [false, true] {
            h.player.queueCoordinator.setShortTrackSkipEnabled(enabled)
            let host = NSHostingController(
                rootView: TransportCapsule(compact: true) {}.environment(h.player))
            let size = host.sizeThatFits(in: CGSize(width: available, height: 100))
            #expect(size.width > 0 && size.width <= available)
            #expect(size.height > 0 && size.height <= 54)
        }
    }
}
