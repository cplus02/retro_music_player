// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import Testing

@testable import MidiPlayerAppKit

private func failure(_ message: String) -> Error {
    NSError(
        domain: "PersistenceHealthTests", code: 1,
        userInfo: [NSLocalizedDescriptionKey: message])
}

@Suite @MainActor struct PersistenceHealthTests {
    @Test func recordAndClearPerSource() {
        let health = PersistenceHealth()
        let t0 = Date(timeIntervalSince1970: 100)
        health.record(.library, failure("disk full"), now: t0)
        #expect(health.lastErrorBySource[.library] == "disk full")
        #expect(health.failureCount == 1)
        #expect(health.lastFailureAt == t0)
        health.recordSuccess(.library)
        #expect(health.lastErrorBySource[.library] == nil)
        #expect(health.failureCount == 1)  // a success never decrements the count
        // A success on one source leaves another source's error intact.
        health.record(.playlists, failure("io error"), now: t0)
        health.recordSuccess(.library)
        #expect(health.lastErrorBySource[.playlists] == "io error")
    }

    @Test func notificationsAreThrottledPerMessage() {
        let health = PersistenceHealth()
        let t0 = Date(timeIntervalSince1970: 1000)
        health.record(.playlists, failure("io error"), now: t0)
        #expect(health.consumeNotification(.playlists, now: t0))
        #expect(!health.consumeNotification(.playlists, now: t0.addingTimeInterval(30)))
        #expect(health.consumeNotification(.playlists, now: t0.addingTimeInterval(61)))
        // A different message is a different notification.
        health.record(.playlists, failure("other error"), now: t0)
        #expect(health.consumeNotification(.playlists, now: t0))
    }
}
