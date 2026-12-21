// SPDX-License-Identifier: GPL-3.0-or-later
// Sanity suite for phase-1 GitHub Releases update reminders.

import Foundation
import MidiEngineKit
import Synchronization
import Testing

@testable import MidiPlayerAppKit

private struct IsolatedDefaults {
    let name = "rmp-update-sanity-\(UUID().uuidString)"
    var defaults: UserDefaults { UserDefaults(suiteName: name)! }
    func scrub() { UserDefaults.standard.removePersistentDomain(forName: name) }
}

private final class MutableClock: Sendable {
    private let current: Mutex<Date>

    init(_ initial: Date = Date(timeIntervalSince1970: 1_750_000_000)) {
        self.current = Mutex(initial)
    }

    var now: Date {
        current.withLock { $0 }
    }

    func advance(by seconds: TimeInterval) {
        current.withLock { $0 = $0.addingTimeInterval(seconds) }
    }
}

private final class MockFeedTransport: UpdateFeedTransport {
    typealias Handler = @Sendable (URLRequest, Int) async throws -> (Data, URLResponse)

    private struct State: @unchecked Sendable {
        var requests: [URLRequest] = []
        var handler: Handler
    }

    private let state: Mutex<State>

    init(handler: @escaping Handler) {
        self.state = Mutex(State(handler: handler))
    }

    func setHandler(_ newHandler: @escaping Handler) {
        state.withLock { $0.handler = newHandler }
    }

    var recordedRequests: [URLRequest] {
        state.withLock { $0.requests }
    }

    var requestCount: Int { recordedRequests.count }

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        let (index, currentHandler) = state.withLock { s in
            s.requests.append(request)
            return (s.requests.count, s.handler)
        }
        return try await currentHandler(request, index)
    }
}

private func makeReleaseJSON(
    tag: String,
    draft: Bool = false,
    prerelease: Bool = false,
    htmlURL: String? = nil,
    assetName: String? = "Retro.Music.Player.dmg",
    assetURL: String? = nil,
    assetSize: Int = 39_288_480,
    assetState: String = "uploaded"
) -> Data {
    let resolvedHTML =
        htmlURL ?? "https://github.com/cplus02/retro_music_player/releases/tag/\(tag)"
    var assets: [[String: Any]] = []
    if let assetName {
        let dl =
            assetURL
            ?? "https://github.com/cplus02/retro_music_player/releases/download/\(tag)/\(assetName.replacingOccurrences(of: " ", with: "."))"
        assets.append([
            "name": assetName,
            "browser_download_url": dl,
            "size": assetSize,
            "state": assetState,
        ])
    }
    let payload: [String: Any] = [
        "tag_name": tag,
        "name": "Retro Music Player \(tag)",
        "draft": draft,
        "prerelease": prerelease,
        "html_url": resolvedHTML,
        "published_at": "2026-12-18T08:00:00Z",
        "assets": assets,
    ]
    return try! JSONSerialization.data(withJSONObject: payload)
}

private func httpResponse(
    url: URL = GitHubReleaseClient.latestReleaseAPIEndpoint,
    statusCode: Int,
    headers: [String: String] = [:]
) -> HTTPURLResponse {
    HTTPURLResponse(
        url: url,
        statusCode: statusCode,
        httpVersion: "HTTP/1.1",
        headerFields: headers
    )!
}

@Suite struct UpdateReminderSanityTests {

    // MARK: - 1. Version segmentation & release validation

    @Test func numericSegmentComparisonPrefers1_1_10Over1_1_9() {
        let v1_1_9 = AppVersion(parsing: "1.1.9")
        let v1_1_10 = AppVersion(parsing: "v1.1.10")
        let v1_1 = AppVersion(parsing: "v1.1")
        let v1_1_0 = AppVersion(parsing: "1.1.0")
        let v1_2_0 = AppVersion(parsing: "v1.2.0")
        let v1_1_99 = AppVersion(parsing: "1.1.99")

        #expect(v1_1_9 != nil)
        #expect(v1_1_10 != nil)
        #expect(v1_1_10! > v1_1_9!)
        #expect(v1_1 == v1_1_0)
        #expect(v1_2_0! > v1_1_99!)

        #expect(AppVersion(parsing: "v1.2.0-beta.1") == nil)
        #expect(AppVersion(parsing: "v1.2.0-rc1") == nil)
        #expect(AppVersion(parsing: "1.2.0+build5") == nil)
        #expect(AppVersion(parsing: "nightly") == nil)
        #expect(AppVersion(parsing: "v1") == nil)
        #expect(AppVersion(parsing: "v1.02.0") == nil)
    }

    @Test func sameAndLocalNewerVersionsReportUpToDate() async {
        let transport = MockFeedTransport { _, _ in
            (makeReleaseJSON(tag: "v1.1.0"), httpResponse(statusCode: 200))
        }
        let client = GitHubReleaseClient(transport: transport)

        let same = await client.checkLatestRelease(localVersionString: "1.1.0")
        #expect(same == .upToDate(currentVersion: AppVersion(parsing: "1.1.0")!))

        let newerLocal = await client.checkLatestRelease(localVersionString: "1.2.0")
        #expect(newerLocal == .upToDate(currentVersion: AppVersion(parsing: "1.2.0")!))

        // Real-world example: local 1.1.9 vs remote v1.1.10 -> updateAvailable.
        transport.setHandler { _, _ in
            (makeReleaseJSON(tag: "v1.1.10"), httpResponse(statusCode: 200))
        }
        let update = await client.checkLatestRelease(localVersionString: "1.1.9")
        guard case .updateAvailable(let candidate) = update else {
            Issue.record("Expected updateAvailable for 1.1.10 > 1.1.9, got \(update)")
            return
        }
        #expect(candidate.version.canonicalString == "1.1.10")
        #expect(
            candidate.releasePageURL
                == URL(
                    string: "https://github.com/cplus02/retro_music_player/releases/tag/v1.1.10")!)

        // Verify privacy headers (no cookies, fixed GitHub API headers, no personal data).
        let req = try! #require(transport.recordedRequests.last)
        #expect(req.url == GitHubReleaseClient.latestReleaseAPIEndpoint)
        #expect(req.httpShouldHandleCookies == false)
        #expect(req.value(forHTTPHeaderField: "Accept") == "application/vnd.github+json")
        #expect(req.value(forHTTPHeaderField: "X-GitHub-Api-Version") == "2022-11-28")
        #expect(req.value(forHTTPHeaderField: "User-Agent") == "RetroMusicPlayer/1.1.9")
    }

    @Test @MainActor func actualAppSuffixedVersionUpdatesTo1_6_0InBackgroundAndManual() async throws
    {
        let iso = IsolatedDefaults()
        defer { iso.scrub() }
        let settings = SettingsStore(defaults: iso.defaults)
        settings.automaticallyChecksForUpdates = true
        let clock = MutableClock()
        let transport = MockFeedTransport { _, _ in
            (makeReleaseJSON(tag: "v1.6.0"), httpResponse(statusCode: 200))
        }
        // Regression: the shipped test .app carries
        // CFBundleShortVersionString "1.5.0-swift-opl3-test". Resolve the
        // local version through a real staged .app bundle (not a literal)
        // so a bundle-parsing regression in currentAppVersionString fails
        // here even if the client-side suffix handling stays correct.
        let appRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("rmp-update-app-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: appRoot) }
        let contentsDir = appRoot.appendingPathComponent("Contents", isDirectory: true)
        try FileManager.default.createDirectory(at: contentsDir, withIntermediateDirectories: true)
        let plist: [String: Any] = [
            "CFBundleShortVersionString": "1.5.0-swift-opl3-test",
            "CFBundlePackageType": "APPL",
        ]
        try (plist as NSDictionary).write(
            to: contentsDir.appendingPathComponent("Info.plist"), atomically: true)
        let stagedBundle = try #require(Bundle(url: appRoot))
        let resolvedVersion = try #require(
            GitHubReleaseClient.currentAppVersionString(bundle: stagedBundle))
        #expect(resolvedVersion == "1.5.0-swift-opl3-test")
        // Capture only the resolved String (Sendable), never the Bundle,
        // in the @Sendable provider closure.
        let coordinator = UpdateCoordinator(
            settings: settings,
            client: GitHubReleaseClient(transport: transport),
            currentVersionProvider: { resolvedVersion },
            nowProvider: { clock.now },
            idleSettleDelay: .zero
        )

        let background = await coordinator.checkInBackgroundIfNeeded()
        guard case .updateAvailable(let bgCandidate) = background else {
            Issue.record(
                "Expected background updateAvailable, got \(String(describing: background))")
            return
        }
        #expect(bgCandidate.version.canonicalString == "1.6.0")
        #expect(coordinator.menuAvailableVersion == "1.6.0")
        // No async wait needed for the banner: with idleSettleDelay == .zero
        // and neither busy nor non-presentable defaults, applyOutcome commits
        // the presentation synchronously before the check returns.
        #expect(coordinator.activeBannerRelease?.version.canonicalString == "1.6.0")

        let manual = await coordinator.checkManually()
        guard case .updateAvailable(let manualCandidate) = manual else {
            Issue.record("Expected manual updateAvailable, got \(String(describing: manual))")
            return
        }
        #expect(manualCandidate.version.canonicalString == "1.6.0")
        #expect(coordinator.manualCheckState == .updateAvailable(manualCandidate))
        #expect(transport.requestCount == 2)
    }

    @Test func suffixedLocalVersionComparesByNumericCoreAndStayNumericInUserAgent() async {
        let transport = MockFeedTransport { _, _ in
            (makeReleaseJSON(tag: "v1.6.0"), httpResponse(statusCode: 200))
        }
        let client = GitHubReleaseClient(transport: transport)

        // The actual test-build suffix must not block the 1.5.0 -> 1.6.0 update.
        let suffixed = await client.checkLatestRelease(localVersionString: "1.5.0-swift-opl3-test")
        guard case .updateAvailable(let candidate) = suffixed else {
            Issue.record(
                "Expected updateAvailable for 1.5.0-swift-opl3-test -> v1.6.0, got \(suffixed)")
            return
        }
        #expect(candidate.version.canonicalString == "1.6.0")
        // User-Agent carries the numeric core only, never the local suffix.
        let req = try! #require(transport.recordedRequests.last)
        #expect(req.value(forHTTPHeaderField: "User-Agent") == "RetroMusicPlayer/1.5.0")

        // A prerelease local build of the same numbers upgrades to the stable release.
        let beta = await client.checkLatestRelease(localVersionString: "1.6.0-beta.1")
        guard case .updateAvailable(let betaCandidate) = beta else {
            Issue.record("Expected 1.6.0-beta.1 -> v1.6.0 stable updateAvailable, got \(beta)")
            return
        }
        #expect(betaCandidate.version.canonicalString == "1.6.0")

        // A numerically newer suffixed local build must never be downgraded.
        let newerLocal = await client.checkLatestRelease(
            localVersionString: "1.7.0-swift-opl3-test")
        guard case .upToDate = newerLocal else {
            Issue.record(
                "Expected upToDate for newer local 1.7.0-swift-opl3-test vs v1.6.0, got \(newerLocal)"
            )
            return
        }
    }

    @Test func invalidLocalSuffixIsRejectedWithoutSendingRequest() async {
        let transport = MockFeedTransport { _, _ in
            (makeReleaseJSON(tag: "v1.6.0"), httpResponse(statusCode: 200))
        }
        let client = GitHubReleaseClient(transport: transport)

        for invalid in ["1.5.0-", "1.5.0-swift_opl3!"] {
            #expect(
                await client.checkLatestRelease(localVersionString: invalid)
                    == .failed(.invalidLocalVersion),
                "Expected invalidLocalVersion for \(invalid)")
        }
        #expect(transport.requestCount == 0)
    }

    @Test func remoteSuffixedTagIsStillRejected() async {
        // Only the local test-build side tolerates a suffix; a remote tag
        // carrying the same kind of suffix is not a stable release.
        let transport = MockFeedTransport { _, _ in
            (
                makeReleaseJSON(tag: "v1.6.0-swift-opl3-test", prerelease: false),
                httpResponse(statusCode: 200)
            )
        }
        let client = GitHubReleaseClient(transport: transport)
        #expect(
            await client.checkLatestRelease(localVersionString: "1.5.0-swift-opl3-test")
                == .failed(.prereleaseOrDraft))
    }

    @Test func forbiddenWithRemainingQuotaIsNotRateLimited() async {
        // 403 with quota still remaining (and a reset timestamp) is a plain
        // HTTP error, not a rate limit; remaining == 0 is covered elsewhere.
        let resetEpoch = Int(Date().addingTimeInterval(1800).timeIntervalSince1970)
        let transport = MockFeedTransport { _, _ in
            (
                Data("{\"message\":\"Forbidden\"}".utf8),
                httpResponse(
                    statusCode: 403,
                    headers: [
                        "X-RateLimit-Remaining": "42",
                        "X-RateLimit-Reset": "\(resetEpoch)",
                    ])
            )
        }
        let client = GitHubReleaseClient(transport: transport)
        #expect(
            await client.checkLatestRelease(localVersionString: "1.5.0")
                == .failed(.httpError(statusCode: 403)))
    }

    @Test func rejectsPrereleasesAndDrafts() async {
        let transport = MockFeedTransport { _, _ in
            (makeReleaseJSON(tag: "v1.2.0", prerelease: true), httpResponse(statusCode: 200))
        }
        let client = GitHubReleaseClient(transport: transport)
        #expect(
            await client.checkLatestRelease(localVersionString: "1.1.0")
                == .failed(.prereleaseOrDraft))

        transport.setHandler { _, _ in
            (makeReleaseJSON(tag: "v1.2.0", draft: true), httpResponse(statusCode: 200))
        }
        #expect(
            await client.checkLatestRelease(localVersionString: "1.1.0")
                == .failed(.prereleaseOrDraft))

        transport.setHandler { _, _ in
            (
                makeReleaseJSON(tag: "v1.2.0-beta.1", prerelease: false),
                httpResponse(statusCode: 200)
            )
        }
        #expect(
            await client.checkLatestRelease(localVersionString: "1.1.0")
                == .failed(.prereleaseOrDraft))
    }

    @Test func rejectsMissingOrInvalidDMGAsset() async {
        let transport = MockFeedTransport { _, _ in
            (makeReleaseJSON(tag: "v1.1.10", assetName: nil), httpResponse(statusCode: 200))
        }
        let client = GitHubReleaseClient(transport: transport)
        #expect(
            await client.checkLatestRelease(localVersionString: "1.1.0")
                == .failed(.missingExpectedAsset))

        transport.setHandler { _, _ in
            (
                makeReleaseJSON(tag: "v1.1.10", assetName: "unrelated.zip"),
                httpResponse(statusCode: 200)
            )
        }
        #expect(
            await client.checkLatestRelease(localVersionString: "1.1.0")
                == .failed(.missingExpectedAsset))

        transport.setHandler { _, _ in
            (makeReleaseJSON(tag: "v1.1.10", assetSize: 0), httpResponse(statusCode: 200))
        }
        #expect(
            await client.checkLatestRelease(localVersionString: "1.1.0")
                == .failed(.missingExpectedAsset))

        transport.setHandler { _, _ in
            (makeReleaseJSON(tag: "v1.1.10", assetState: "starter"), httpResponse(statusCode: 200))
        }
        #expect(
            await client.checkLatestRelease(localVersionString: "1.1.0")
                == .failed(.missingExpectedAsset))
    }

    @Test func rejectsAbnormalResponsesAndUntrustedURLs() async {
        let transport = MockFeedTransport { _, _ in
            (Data("not-json".utf8), httpResponse(statusCode: 200))
        }
        let client = GitHubReleaseClient(transport: transport)
        #expect(
            await client.checkLatestRelease(localVersionString: "1.1.0")
                == .failed(.malformedResponse))

        // Untrusted html_url redirect must be rejected.
        transport.setHandler { _, _ in
            (
                makeReleaseJSON(tag: "v1.1.10", htmlURL: "https://evil.example/releases/v1.1.10"),
                httpResponse(statusCode: 200)
            )
        }
        #expect(
            await client.checkLatestRelease(localVersionString: "1.1.0")
                == .failed(.malformedResponse))

        // Untrusted download URL must be rejected.
        transport.setHandler { _, _ in
            (
                makeReleaseJSON(
                    tag: "v1.1.10", assetURL: "https://evil.example/Retro.Music.Player.dmg"),
                httpResponse(statusCode: 200)
            )
        }
        #expect(
            await client.checkLatestRelease(localVersionString: "1.1.0")
                == .failed(.missingExpectedAsset))

        // HTTP 500 server error must not report up-to-date.
        transport.setHandler { _, _ in
            (Data(), httpResponse(statusCode: 500))
        }
        #expect(
            await client.checkLatestRelease(localVersionString: "1.1.0")
                == .failed(.httpError(statusCode: 500)))
    }

    // MARK: - 2. Offline, rate limits, 24h gating, coalescing & backoff

    @Test @MainActor func offlineAndRateLimitNeverReportUpToDateAndBackOffQuietly() async {
        let iso = IsolatedDefaults()
        defer { iso.scrub() }
        let settings = SettingsStore(defaults: iso.defaults)
        settings.automaticallyChecksForUpdates = true
        let clock = MutableClock()

        let transport = MockFeedTransport { _, _ in
            throw URLError(.notConnectedToInternet)
        }
        let coordinator = UpdateCoordinator(
            settings: settings,
            client: GitHubReleaseClient(transport: transport),
            currentVersionProvider: { "1.1.0" },
            nowProvider: { clock.now },
            idleSettleDelay: .zero
        )

        // Offline auto-check: fails quietly, never marks lastSuccess, sets 15m backoff.
        let offlineOutcome = await coordinator.checkInBackgroundIfNeeded()
        #expect(offlineOutcome == .failed(.offline))
        #expect(settings.lastSuccessfulUpdateCheckAt == nil)
        #expect(settings.updateConsecutiveFailures == 1)
        #expect(coordinator.activeBannerRelease == nil)
        #expect(coordinator.menuAvailableVersion == nil)
        #expect(coordinator.manualCheckState == .idle)

        // Immediate retry is suppressed by backoff.
        clock.advance(by: 5 * 60)
        #expect(await coordinator.checkInBackgroundIfNeeded() == nil)
        #expect(transport.requestCount == 1)

        // After 15m backoff expires, hit HTTP 429 with Retry-After: 3600 -> doubles backoff / respects 1h.
        clock.advance(by: 11 * 60)
        transport.setHandler { _, _ in
            (Data(), httpResponse(statusCode: 429, headers: ["Retry-After": "3600"]))
        }
        let rateOutcome = await coordinator.checkInBackgroundIfNeeded()
        guard case .failed(.rateLimited) = rateOutcome else {
            Issue.record("Expected rateLimited, got \(String(describing: rateOutcome))")
            return
        }
        #expect(settings.lastSuccessfulUpdateCheckAt == nil)
        #expect(settings.updateConsecutiveFailures == 2)
        #expect(coordinator.activeBannerRelease == nil)

        // Within 1h Retry-After window, auto-check stays suppressed.
        clock.advance(by: 45 * 60)
        #expect(await coordinator.checkInBackgroundIfNeeded() == nil)
        #expect(transport.requestCount == 2)

        // HTTP 403 with X-RateLimit-Remaining: 0 & X-RateLimit-Reset is also treated as rateLimited.
        clock.advance(by: 30 * 60)
        let resetEpoch = Int(clock.now.addingTimeInterval(1800).timeIntervalSince1970)
        transport.setHandler { _, _ in
            (
                Data("{\"message\":\"API rate limit exceeded\"}".utf8),
                httpResponse(
                    statusCode: 403,
                    headers: [
                        "X-RateLimit-Remaining": "0",
                        "X-RateLimit-Reset": "\(resetEpoch)",
                    ])
            )
        }
        let rate403 = await coordinator.checkInBackgroundIfNeeded()
        guard case .failed(.rateLimited(let retryDate)) = rate403 else {
            Issue.record("Expected 403 rateLimited, got \(String(describing: rate403))")
            return
        }
        #expect(retryDate != nil)

        // Manual check overrides backoff and clearly reports error (never "up to date").
        let manualRate = await coordinator.checkManually()
        guard case .failed(.rateLimited) = manualRate else {
            Issue.record("Expected manual rateLimited, got \(manualRate)")
            return
        }
        guard case .failed(.rateLimited) = coordinator.manualCheckState else {
            Issue.record("Manual state did not report rateLimited")
            return
        }
    }

    @Test @MainActor func twentyFourHourIntervalAndCoalescingWork() async {
        let iso = IsolatedDefaults()
        defer { iso.scrub() }
        let settings = SettingsStore(defaults: iso.defaults)
        // Default OFF must never query automatically.
        #expect(!settings.automaticallyChecksForUpdates)
        let clock = MutableClock()

        let transport = MockFeedTransport { _, _ in
            try? await Task.sleep(for: .milliseconds(40))
            return (makeReleaseJSON(tag: "v1.1.0"), httpResponse(statusCode: 200))
        }
        let coordinator = UpdateCoordinator(
            settings: settings,
            client: GitHubReleaseClient(transport: transport),
            currentVersionProvider: { "1.1.0" },
            nowProvider: { clock.now },
            idleSettleDelay: .zero
        )

        #expect(await coordinator.checkInBackgroundIfNeeded() == nil)
        #expect(transport.requestCount == 0)

        // Enable auto-check: fire 3 concurrent checks (2 auto + 1 manual) -> must coalesce to 1 request!
        settings.automaticallyChecksForUpdates = true
        async let c1 = coordinator.checkInBackgroundIfNeeded()
        async let c2 = coordinator.checkInBackgroundIfNeeded()
        async let c3 = coordinator.checkManually()
        let (_, _, r3) = await (c1, c2, c3)
        #expect(transport.requestCount == 1)
        #expect(r3 == .upToDate(currentVersion: AppVersion(parsing: "1.1.0")!))
        #expect(coordinator.manualCheckState == .upToDate(currentVersion: "1.1.0"))
        #expect(settings.lastSuccessfulUpdateCheckAt != nil)

        // 23h 59m later: still < 24h -> skipped.
        clock.advance(by: 24 * 60 * 60 - 60)
        #expect(await coordinator.checkInBackgroundIfNeeded() == nil)
        #expect(transport.requestCount == 1)

        // +2m (now 24h 01m after last success): eligible -> queries again.
        clock.advance(by: 120)
        let second = await coordinator.checkInBackgroundIfNeeded()
        #expect(second == .upToDate(currentVersion: AppVersion(parsing: "1.1.0")!))
        #expect(transport.requestCount == 2)
    }

    // MARK: - 3. Skip, Snooze across restarts, and Manual override

    @Test @MainActor func snoozeAndSkipPersistAcrossRestartsWithManualOverride() async {
        let iso = IsolatedDefaults()
        defer { iso.scrub() }
        let clock = MutableClock()
        let transport = MockFeedTransport { _, _ in
            (makeReleaseJSON(tag: "v1.1.10"), httpResponse(statusCode: 200))
        }

        // Launch 1: auto-check finds 1.1.10; user picks "Remind Me Tomorrow".
        let s1 = SettingsStore(defaults: iso.defaults)
        s1.automaticallyChecksForUpdates = true
        let c1 = UpdateCoordinator(
            settings: s1,
            client: GitHubReleaseClient(transport: transport),
            currentVersionProvider: { "1.1.9" },
            nowProvider: { clock.now },
            idleSettleDelay: .zero
        )
        _ = await c1.checkInBackgroundIfNeeded()
        let release1 = try! #require(c1.activeBannerRelease)
        c1.remindMeTomorrow(release1)
        #expect(c1.activeBannerRelease == nil)

        // Restart 12h later (even if lastSuccess check were forced >24h old): snooze suppresses auto prompt.
        clock.advance(by: 12 * 60 * 60)
        let s2 = SettingsStore(defaults: iso.defaults)
        let c2 = UpdateCoordinator(
            settings: s2,
            client: GitHubReleaseClient(transport: transport),
            currentVersionProvider: { "1.1.9" },
            nowProvider: { clock.now },
            idleSettleDelay: .zero
        )
        #expect(await c2.checkInBackgroundIfNeeded() == nil)
        #expect(c2.activeBannerRelease == nil)

        // Advance past 24h snooze & 24h check interval -> auto-check prompts again.
        clock.advance(by: 12 * 60 * 60 + 60)
        _ = await c2.checkInBackgroundIfNeeded()
        let release2 = try! #require(c2.activeBannerRelease)

        // User clicks "Skip This Version" (1.1.10).
        c2.skipVersion(release2)
        #expect(c2.activeBannerRelease == nil)
        #expect(c2.menuAvailableVersion == nil)

        // Restart > 24h later: auto-check runs, sees skipped 1.1.10 -> no banner, no menu badge.
        clock.advance(by: 25 * 60 * 60)
        let s3 = SettingsStore(defaults: iso.defaults)
        let c3 = UpdateCoordinator(
            settings: s3,
            client: GitHubReleaseClient(transport: transport),
            currentVersionProvider: { "1.1.9" },
            nowProvider: { clock.now },
            idleSettleDelay: .zero
        )
        _ = await c3.checkInBackgroundIfNeeded()
        #expect(c3.activeBannerRelease == nil)
        #expect(c3.menuAvailableVersion == nil)

        // Manual check MUST still find the skipped 1.1.10!
        let manual = await c3.checkManually()
        guard case .updateAvailable(let found) = manual else {
            Issue.record("Manual check should still reveal skipped version")
            return
        }
        #expect(found.version.canonicalString == "1.1.10")
        #expect(c3.lastManualDiscoveryWasSkipped)
        #expect(c3.manualCheckState == .updateAvailable(found))

        // If a newer version (1.1.11) ships later (>24h), auto-check prompts for 1.1.11.
        clock.advance(by: 25 * 60 * 60)
        transport.setHandler { _, _ in
            (makeReleaseJSON(tag: "v1.1.11"), httpResponse(statusCode: 200))
        }
        _ = await c3.checkInBackgroundIfNeeded()
        #expect(c3.menuAvailableVersion == "1.1.11")
        #expect(c3.activeBannerRelease?.version.canonicalString == "1.1.11")
    }

    // MARK: - 4. Playing & Exporting deferral (menu-only while busy, single prompt once idle)

    @Test @MainActor func playingAndExportingDeferPromptUntilIdleAndPromptOnce() async throws {
        let iso = IsolatedDefaults()
        defer { iso.scrub() }
        let clock = MutableClock()
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("rmp-update-busy-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let settings = SettingsStore(defaults: iso.defaults)
        settings.automaticallyChecksForUpdates = true
        let transport = MockFeedTransport { _, _ in
            (makeReleaseJSON(tag: "v1.1.10"), httpResponse(statusCode: 200))
        }

        let openedURLs = Mutex<[URL]>([])
        let coordinator = UpdateCoordinator(
            settings: settings,
            client: GitHubReleaseClient(transport: transport),
            currentVersionProvider: { "1.1.9" },
            nowProvider: { clock.now },
            openURLAction: { url in
                openedURLs.withLock { $0.append(url) }
                return true
            },
            idleSettleDelay: .zero
        )

        let engine = MIDIPlayerEngine(
            soundFontProfile: settings.soundFontProfile(), startAudio: false)
        let vm = PlayerViewModel(
            engine: engine,
            settings: settings,
            playlistStore: PlaylistStore(baseDirectory: root.appendingPathComponent("lists")),
            romLibrary: MT32ROMLibrary(directory: root.appendingPathComponent("roms")),
            library: LibraryStore(directory: root.appendingPathComponent("lib")),
            updates: coordinator
        )

        // Scenario A: Playing -> only menu marks 1.1.10; banner deferred until stopped/paused.
        vm.transport.noteState(.playing)
        _ = await vm.updates.checkInBackgroundIfNeeded()
        #expect(vm.updates.menuAvailableVersion == "1.1.10")
        #expect(vm.updates.activeBannerRelease == nil)
        #expect(vm.updates.hasPendingIdlePrompt)

        // Idle -> banner shows ONCE.
        vm.transport.noteState(.idle)
        #expect(vm.updates.activeBannerRelease?.version.canonicalString == "1.1.10")
        #expect(!vm.updates.hasPendingIdlePrompt)

        // Dismiss, play again, stop again -> does NOT prompt a second time this launch.
        vm.updates.dismissBanner()
        #expect(vm.updates.activeBannerRelease == nil)
        vm.transport.noteState(.playing)
        vm.transport.noteState(.idle)
        #expect(vm.updates.activeBannerRelease == nil)

        // Scenario B: Exporting -> real ExportCoordinator export keeps banner deferred until export ends!
        clock.advance(by: 25 * 60 * 60)
        settings.lastSuccessfulUpdateCheckAt = nil
        let exportCoordinator = UpdateCoordinator(
            settings: settings,
            client: GitHubReleaseClient(transport: transport),
            currentVersionProvider: { "1.1.9" },
            nowProvider: { clock.now },
            openURLAction: { url in
                openedURLs.withLock { $0.append(url) }
                return true
            },
            idleSettleDelay: .zero
        )
        let vm2 = PlayerViewModel(
            engine: engine,
            settings: settings,
            playlistStore: PlaylistStore(baseDirectory: root.appendingPathComponent("lists2")),
            romLibrary: MT32ROMLibrary(directory: root.appendingPathComponent("roms2")),
            library: LibraryStore(directory: root.appendingPathComponent("lib2")),
            updates: exportCoordinator
        )

        // Write a tiny valid 1-second MIDI file so ExportCoordinator executes a real offline WAV render.
        let midiBytes: [UInt8] = [
            0x4D, 0x54, 0x68, 0x64, 0x00, 0x00, 0x00, 0x06, 0x00, 0x00, 0x00, 0x01, 0x01, 0xE0,
            0x4D, 0x54, 0x72, 0x6B, 0x00, 0x00, 0x00, 0x0E,
            0x00, 0x90, 0x3C, 0x50,
            0x83, 0x60, 0x80, 0x3C, 0x00,
            0x00, 0xFF, 0x2F, 0x00,
        ]
        let midiURL = root.appendingPathComponent("export-test.mid")
        let wavURL = root.appendingPathComponent("export-test.wav")
        try Data(midiBytes).write(to: midiURL)

        vm2.exports.exportWAV(
            targets: [ExportTarget(title: "ExportTest", url: midiURL)],
            to: wavURL,
            format: .pcm16,
            rounds: 1,
            fade: 0,
            limit: nil)
        #expect(vm2.exports.exportProgress != nil)

        _ = await vm2.updates.checkInBackgroundIfNeeded()
        #expect(vm2.updates.menuAvailableVersion == "1.1.10")
        #expect(vm2.updates.activeBannerRelease == nil)
        #expect(vm2.updates.hasPendingIdlePrompt)

        // Wait for the real offline WAV export to finish and the deferred
        // idle prompt to present. This is condition polling (the events are
        // exportProgress clearing and the banner appearing); the 120 s bound
        // is only a failure bound for heavily loaded machines, not the
        // synchronization mechanism.
        let deadline = Date().addingTimeInterval(120)
        while Date() < deadline {
            if vm2.exports.exportProgress == nil,
                vm2.updates.activeBannerRelease != nil
            {
                break
            }
            try? await Task.sleep(for: .milliseconds(20))
        }
        #expect(
            vm2.exports.exportProgress == nil,
            "export did not finish within 120 s (real offline render still running)")
        let bannerRelease = try #require(
            vm2.updates.activeBannerRelease,
            "deferred idle prompt never presented after export finished")
        #expect(bannerRelease.version.canonicalString == "1.1.10")

        // View Update opens pinned project GitHub release page.
        vm2.updates.viewUpdate(bannerRelease)
        let opened = openedURLs.withLock { $0 }
        #expect(
            opened
                == [
                    URL(
                        string: "https://github.com/cplus02/retro_music_player/releases/tag/v1.1.10"
                    )!
                ])
    }

    // MARK: - 5. Trilingual copy sanity check

    @Test func errorMessagesLocalizeInAllThreeLanguages() throws {
        let resources = try #require(Bundle.module.resourceURL)
        let bannedImplementationTerms = [
            "GitHub", "DMG", "HTTPS", "cplus02", "prerelease", "rate limit", "rate-limit",
        ]
        for lang in ["zh-Hant", "en", "ja"] {
            let bundle = try #require(
                Bundle(url: resources.appendingPathComponent("\(lang).lproj")))
            L10n.$bundle.withValue(bundle) {
                L10n.$locale.withValue(Locale(identifier: lang)) {
                    let messages = [
                        SoftwareUpdateWindowView.errorMessage(for: .offline),
                        SoftwareUpdateWindowView.errorMessage(for: .rateLimited(retryAfter: nil)),
                        SoftwareUpdateWindowView.errorMessage(for: .prereleaseOrDraft),
                        SoftwareUpdateWindowView.errorMessage(for: .missingExpectedAsset),
                        SoftwareUpdateWindowView.errorMessage(for: .httpError(statusCode: 500)),
                        SoftwareUpdateWindowView.errorMessage(for: .malformedResponse),
                        SoftwareUpdateWindowView.errorMessage(for: .invalidLocalVersion),
                        L10n.tr("update.banner.currentVersion", "1.1.0"),
                        L10n.tr("update.status.skippedNote"),
                        L10n.tr("update.settings.lastChecked"),
                    ]
                    for msg in messages {
                        #expect(!msg.isEmpty)
                        #expect(!msg.hasPrefix("update."))
                        for term in bannedImplementationTerms {
                            #expect(
                                msg.localizedCaseInsensitiveContains(term) == false,
                                "Unexpected implementation detail '\(term)' in [\(lang)]: \(msg)")
                        }
                    }
                    // Rate-limit, invalid-local-version, offline and the generic
                    // fallback must each say something recognizably different.
                    let offlineMsg = SoftwareUpdateWindowView.errorMessage(for: .offline)
                    let rateLimitedMsg = SoftwareUpdateWindowView.errorMessage(
                        for: .rateLimited(retryAfter: nil))
                    let invalidLocalMsg = SoftwareUpdateWindowView.errorMessage(
                        for: .invalidLocalVersion)
                    let genericMsg = SoftwareUpdateWindowView.errorMessage(
                        for: .httpError(statusCode: 500))
                    #expect(
                        Set([offlineMsg, rateLimitedMsg, invalidLocalMsg, genericMsg]).count == 4)
                }
            }
        }
    }
}
