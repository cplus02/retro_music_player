// SPDX-License-Identifier: GPL-3.0-or-later
// MT-32 pacing gate (§6.3 + §7.4 await). MIDIPlayerEngine waits on this after posting
// a pacing seek; the transport monitor waits on it for loop folds. Drain
// math is finite (bounded messages × bounded wire frames, no live sends
// while frozen), so the wait always terminates while renders flow — no
// timeout, only generation-safe polling. When no render callback runs
// (ready/no-callback, headless tests), MIDIPlayerEngine supplies the pump and the gate
// drives renders itself, bounded (budget overrun throws MT32DriveError and
// the caller unfreezes ungated — pathological only, never silent-hangs).

import Foundation
import MidiBackends
import MidiCompat

/// Pacing gate for MT-32 songs (polls backend drain state; pumps when the
/// render callback is down).
public final class MT32PacingGate: PacingGate, Sendable {
    private let backends: [any AudioSynthBackend]
    private let isCallbackRunning: @Sendable () -> Bool
    private let pump: (@Sendable () -> Void)?
    private let maxPumpFrames: Int64
    /// - Parameter pump: one 4096-frame render (MIDIPlayerEngine's test pump; the
    ///   provider serializes concurrent pumps). Required when the callback
    ///   may be down; nil sleeps instead (defensive).
    public init(
        backends: [any AudioSynthBackend],
        isCallbackRunning: @escaping @Sendable () -> Bool,
        pump: (@Sendable () -> Void)? = nil,
        maxPumpFrames: Int64 = MT32Backend.maxSilentDriveFrames
    ) {
        self.backends = backends
        self.isCallbackRunning = isCallbackRunning
        self.pump = pump
        self.maxPumpFrames = maxPumpFrames
    }

    public func waitForDrain() async throws {
        var pumped: Int64 = 0
        // Pump mode applies queued seeks itself: drive once before the first
        // check, or a not-yet-applied seek reads back "drained" spuriously.
        // No await sits between the running-check and the pump, so the
        // callback cannot start mid-pump (actor-serialized starts).
        if !isCallbackRunning(), let pump {
            pump()
            pumped += Int64(MT32SilentDrive.blockFrames)
        }
        while true {
            try Task.checkCancellation()
            if Self.drained(backends) { return }
            if isCallbackRunning() {
                try await Task.sleep(nanoseconds: 5_000_000)
            } else if let pump {
                guard pumped < maxPumpFrames else { throw MT32DriveError.budgetSpent }
                pump()
                pumped += Int64(MT32SilentDrive.blockFrames)
            } else {
                try await Task.sleep(nanoseconds: 5_000_000)
            }
        }
    }

    /// Every MT-32 backend idle (diff done AND wire empty); non-MT32 skipped.
    public static func drained(_ backends: [any AudioSynthBackend]) -> Bool {
        MT32SilentDrive.drained(backends)
    }
}

/// Silent-drive budget overrun (internal: callers unfreeze ungated).
enum MT32DriveError: Error {
    case budgetSpent
}
