// SPDX-License-Identifier: GPL-3.0-or-later
// Observation contract for the view-model subcontrollers: a write to a
// tracked stored property must invalidate readers (the computed-property
// trap in SettingsStoreTests.everySettingInvalidatesOnWrite).

import Foundation
import MidiEngineKit
import Testing

@testable import MidiPlayerAppKit

private final class FlagBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    func set() {
        lock.lock()
        value = true
        lock.unlock()
    }
    func get() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
}

@MainActor
private func makePlayer() throws -> PlayerViewModel {
    let suite = "midi-subctl-\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    let settings = SettingsStore(defaults: defaults)
    let engine = MIDIPlayerEngine(soundFontProfile: settings.soundFontProfile(), startAudio: false)
    return PlayerViewModel(engine: engine, settings: settings)
}

@Suite struct SubcontrollerInvalidationTests {
    @Test @MainActor func lcdTracksNoteCountNotMeterPeaks() throws {
        let player = try makePlayer()
        var a = makeSnap()
        a.activeMaskLo = 3
        a.activeMaskHi = 1 << 63
        let b = makeSnap(channel: 1)
        player.channels = [a.key: a, b.key: b]
        let box = FlagBox()
        let count = withObservationTracking {
            player.retroLCDInput.voices
        } onChange: { box.set() }
        #expect(count == 3)
        player.channels[b.key]?.peakL = 0.5
        #expect(!box.get())
        player.channels[b.key]?.activeMaskLo = 1
        #expect(box.get())
        #expect(player.retroLCDInput.voices == 4)
        player.channels = [:]
        #expect(player.retroLCDInput.voices == 0)
    }

    @Test @MainActor func exportProgressInvalidatesOnWrite() throws {
        let player = try makePlayer()
        let box = FlagBox()
        withObservationTracking {
            _ = player.exports.exportProgress
        } onChange: {
            box.set()
        }
        player.exports.exportProgress = 0.5
        #expect(box.get(), "exportProgress did not invalidate observers on write")
        #expect(player.exports.exportProgress == 0.5)
    }

    @Test @MainActor func soundFontDefaultInvalidatesOnWrite() throws {
        let player = try makePlayer()
        let box = FlagBox()
        withObservationTracking {
            _ = player.soundFontEditor.soundFontDefault
        } onChange: {
            box.set()
        }
        player.soundFontEditor.soundFontDefault = []
        #expect(box.get(), "soundFontDefault did not invalidate observers on write")
    }

    @Test @MainActor func transportTempoScaleInvalidatesOnWrite() throws {
        let player = try makePlayer()
        let box = FlagBox()
        withObservationTracking {
            _ = player.transport.tempoScale
        } onChange: {
            box.set()
        }
        player.transport.tempoScale = 1.5
        #expect(box.get(), "tempoScale did not invalidate observers on write")
        // The computed mirror reads the tracked stored property.
        player.transport.tempoScale = 1.0
        #expect(!player.transport.tempoIsCustom)
        player.transport.tempoScale = 1.25
        #expect(player.transport.tempoIsCustom)
    }

    @Test @MainActor func queueCountInvalidatesOnWrite() throws {
        let player = try makePlayer()
        let box = FlagBox()
        withObservationTracking {
            _ = player.queueCoordinator.queueCount
        } onChange: {
            box.set()
        }
        player.queueCoordinator.queueCount = 3
        #expect(box.get(), "queueCount did not invalidate observers on write")
        #expect(player.canStep)
    }
}
