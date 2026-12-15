// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import Observation
import os

/// Shared record of persistence failures from the app's stores (library
/// index, playlists, per-song preferences). Stores report here instead of
/// swallowing write errors; `PlayerViewModel` observes it and surfaces
/// failures as toasts. Every failure is also written to the unified log.
@MainActor
@Observable
public final class PersistenceHealth {
    public enum Source: String, Sendable {
        case library
        case playlists
        case songPreferences
    }

    private static let logger = Logger(subsystem: "MIDIPlayer", category: "persistence")
    /// How long a shown failure stays suppressed for toast purposes.
    private static let notifyWindow: TimeInterval = 60

    /// Most recent failure message per source (nil = last write succeeded).
    public private(set) var lastErrorBySource: [Source: String] = [:]
    /// Total recorded failures this launch (diagnostics).
    public private(set) var failureCount = 0
    public private(set) var lastFailureAt: Date?
    private var lastNotifiedAt: [String: Date] = [:]

    public init() {}

    public func record(_ source: Source, _ error: Error, now: Date = Date()) {
        recordMessage(source, error.localizedDescription, now: now)
    }

    /// Records a failure already rendered as a message (for callers that
    /// received the error across an async boundary as a plain string).
    public func recordMessage(_ source: Source, _ message: String, now: Date = Date()) {
        lastErrorBySource[source] = message
        failureCount += 1
        lastFailureAt = now
        Self.logger.error(
            "persistence failed (\(source.rawValue, privacy: .public)): \(message, privacy: .public)"
        )
    }

    public func recordSuccess(_ source: Source) {
        lastErrorBySource[source] = nil
    }

    /// Toast throttle: true the first time a (source, message) pair is
    /// shown, and again after `notifyWindow` seconds.
    public func consumeNotification(_ source: Source, now: Date = Date()) -> Bool {
        let key = "\(source.rawValue)|\(lastErrorBySource[source] ?? "")"
        if let last = lastNotifiedAt[key], now.timeIntervalSince(last) < Self.notifyWindow {
            return false
        }
        lastNotifiedAt[key] = now
        return true
    }
}
