// SPDX-License-Identifier: GPL-3.0-or-later
// Launch regression: the app restores the saved master gain before any song
// loads, while the AVAudioEngine shell has not started. That used to post a
// command no render callback would ever complete, wait out the 5 s timeout,
// and toast a false audioDeviceUnavailable. Never starts hardware (no load).

import Foundation
import Testing

@testable import MidiEngineKit

@Suite struct MasterGainBeforeStartTests {
    @Test func masterGainBeforeAudioStartIsDeferredNotFailed() async throws {
        let engine = MIDIPlayerEngine(startAudio: true)
        let clock = ContinuousClock()
        let elapsed = try await clock.measure {
            try await engine.setMasterGainDB(6)
            try await engine.setMasterGainDB(-12)
        }
        #expect(elapsed < .seconds(1))
    }
}
