// SPDX-License-Identifier: GPL-3.0-or-later
// Coordinates phase-1 update reminders: 24h automatic gating, request
// coalescing, exponential failure backoff, playback/export idle deferral,
// menu indicator, and persistent skip / remind-tomorrow state.

import AppKit
import Foundation
import Observation

public enum ManualUpdateCheckState: Equatable, Sendable {
    case idle
    case checking
    case updateAvailable(GitHubReleaseCandidate)
    case upToDate(currentVersion: String)
    case failed(UpdateCheckError)
}

@MainActor
@Observable
public final class UpdateCoordinator {
    public static let checkInterval: TimeInterval = 24 * 60 * 60
    public static let snoozeInterval: TimeInterval = 24 * 60 * 60
    public static let baseBackoffInterval: TimeInterval = 15 * 60
    public static let maxBackoffInterval: TimeInterval = 24 * 60 * 60

    public private(set) var isChecking = false
    public private(set) var latestAvailableRelease: GitHubReleaseCandidate?
    public private(set) var menuAvailableVersion: String?
    public private(set) var activeBannerRelease: GitHubReleaseCandidate?
    public private(set) var manualCheckState: ManualUpdateCheckState = .idle
    public private(set) var lastManualDiscoveryWasSkipped = false

    private let settings: SettingsStore
    private let client: GitHubReleaseClient
    private let currentVersionProvider: @Sendable () -> String?
    private let nowProvider: @Sendable () -> Date
    private let openURLAction: @MainActor (URL) -> Bool
    private let idleSettleDelay: Duration

    var isBusyProvider: () -> Bool = { false }
    var canPresentBannerProvider: () -> Bool = { true }

    private var inFlightTask: Task<UpdateCheckOutcome, Never>?
    private var inFlightIncludesManual = false
    private var pendingIdlePromptRelease: GitHubReleaseCandidate?
    private var promptedVersionsThisLaunch: Set<String> = []
    private var idleSettleTask: Task<Void, Never>?

    public init(
        settings: SettingsStore,
        client: GitHubReleaseClient = GitHubReleaseClient(),
        currentVersionProvider: @escaping @Sendable () -> String? = {
            GitHubReleaseClient.currentAppVersionString()
        },
        nowProvider: @escaping @Sendable () -> Date = { Date() },
        openURLAction: @escaping @MainActor (URL) -> Bool = { url in
            guard GitHubReleaseClient.isAllowedReleasePageURL(url) else { return false }
            return NSWorkspace.shared.open(url)
        },
        idleSettleDelay: Duration = .milliseconds(250)
    ) {
        self.settings = settings
        self.client = client
        self.currentVersionProvider = currentVersionProvider
        self.nowProvider = nowProvider
        self.openURLAction = openURLAction
        self.idleSettleDelay = idleSettleDelay
    }

    public var currentVersionString: String? {
        currentVersionProvider()
    }

    public var hasPendingIdlePrompt: Bool {
        pendingIdlePromptRelease != nil
    }

    public static func nextRetryDate(
        for error: UpdateCheckError,
        consecutiveFailures: Int,
        now: Date
    ) -> Date {
        let step = max(0, consecutiveFailures - 1)
        let shift = min(step, 10)
        let exponential = min(maxBackoffInterval, baseBackoffInterval * Double(1 << shift))
        var retryAt = now.addingTimeInterval(exponential)
        if case .rateLimited(let retryAfter?) = error {
            let capped = min(retryAfter, now.addingTimeInterval(maxBackoffInterval))
            if capped > retryAt {
                retryAt = capped
            }
        }
        return retryAt
    }

    /// Runs an automatic background check when enabled, past the 24h interval,
    /// not snoozed, and outside failure backoff. Coalesces concurrent callers.
    @discardableResult
    public func checkInBackgroundIfNeeded() async -> UpdateCheckOutcome? {
        guard settings.automaticallyChecksForUpdates else { return nil }
        guard let versionString = currentVersionProvider(),
            AppVersion(parsing: versionString, allowPrereleaseSuffix: true) != nil
        else { return nil }

        let now = nowProvider()
        if let lastSuccess = settings.lastSuccessfulUpdateCheckAt,
            now.timeIntervalSince(lastSuccess) < Self.checkInterval
        {
            return nil
        }
        if let snoozedUntil = settings.updateSnoozedUntil, now < snoozedUntil {
            return nil
        }
        if let nextRetryAt = settings.updateNextRetryAt, now < nextRetryAt {
            return nil
        }

        return await runOrCoalesceCheck(manual: false)
    }

    /// Runs a user-triggered check regardless of 24h interval, snooze, backoff,
    /// or skipped version. Coalesces onto any in-flight request.
    @discardableResult
    public func checkManually() async -> UpdateCheckOutcome {
        await runOrCoalesceCheck(manual: true)
    }

    public func viewUpdate(_ release: GitHubReleaseCandidate) {
        guard GitHubReleaseClient.isAllowedReleasePageURL(release.releasePageURL) else { return }
        _ = openURLAction(release.releasePageURL)
        let version = release.version.canonicalString
        if settings.skippedUpdateVersion == version {
            settings.skippedUpdateVersion = nil
        }
        settings.updateSnoozedUntil = nil
        if latestAvailableRelease?.version.canonicalString == version {
            menuAvailableVersion = version
        }
        promptedVersionsThisLaunch.insert(version)
        pendingIdlePromptRelease = nil
        activeBannerRelease = nil
        idleSettleTask?.cancel()
        idleSettleTask = nil
        lastManualDiscoveryWasSkipped = false
    }

    public func remindMeTomorrow(_ release: GitHubReleaseCandidate) {
        let now = nowProvider()
        let version = release.version.canonicalString
        settings.updateSnoozedUntil = now.addingTimeInterval(Self.snoozeInterval)
        if settings.skippedUpdateVersion == version {
            settings.skippedUpdateVersion = nil
        }
        promptedVersionsThisLaunch.insert(version)
        pendingIdlePromptRelease = nil
        activeBannerRelease = nil
        idleSettleTask?.cancel()
        idleSettleTask = nil
        lastManualDiscoveryWasSkipped = false
        if latestAvailableRelease?.version.canonicalString == version {
            menuAvailableVersion = version
        }
    }

    public func skipVersion(_ release: GitHubReleaseCandidate) {
        let version = release.version.canonicalString
        settings.skippedUpdateVersion = version
        settings.updateSnoozedUntil = nil
        promptedVersionsThisLaunch.insert(version)
        pendingIdlePromptRelease = nil
        activeBannerRelease = nil
        idleSettleTask?.cancel()
        idleSettleTask = nil
        if menuAvailableVersion == version {
            menuAvailableVersion = nil
        }
        if case .updateAvailable(let manualRelease) = manualCheckState,
            manualRelease.version.canonicalString == version
        {
            lastManualDiscoveryWasSkipped = true
        }
    }

    public func dismissBanner() {
        if let release = activeBannerRelease {
            promptedVersionsThisLaunch.insert(release.version.canonicalString)
        }
        activeBannerRelease = nil
        pendingIdlePromptRelease = nil
        idleSettleTask?.cancel()
        idleSettleTask = nil
    }

    /// Re-evaluates whether a deferred idle prompt may now appear once
    /// playback and export are idle and the main window is visible.
    public func handleActivityChanged() {
        if isBusyProvider() {
            idleSettleTask?.cancel()
            idleSettleTask = nil
            return
        }
        presentPendingIdlePromptIfEligible()
    }

    // MARK: - Private coordination

    private func runOrCoalesceCheck(manual: Bool) async -> UpdateCheckOutcome {
        if let existing = inFlightTask {
            if manual {
                inFlightIncludesManual = true
                manualCheckState = .checking
            }
            return await existing.value
        }

        inFlightIncludesManual = manual
        isChecking = true
        if manual {
            manualCheckState = .checking
            lastManualDiscoveryWasSkipped = false
        }

        let versionString = currentVersionProvider()
        let checkTime = nowProvider()
        let client = self.client
        let task = Task<UpdateCheckOutcome, Never> {
            await client.checkLatestRelease(localVersionString: versionString, now: checkTime)
        }
        inFlightTask = task
        let outcome = await task.value
        let triggeredManual = inFlightIncludesManual
        inFlightTask = nil
        inFlightIncludesManual = false
        isChecking = false

        applyOutcome(outcome, manual: triggeredManual, checkedAt: nowProvider())
        return outcome
    }

    private func applyOutcome(
        _ outcome: UpdateCheckOutcome,
        manual: Bool,
        checkedAt now: Date
    ) {
        switch outcome {
        case .updateAvailable(let release):
            settings.lastSuccessfulUpdateCheckAt = now
            settings.updateConsecutiveFailures = 0
            settings.updateNextRetryAt = nil
            latestAvailableRelease = release

            let version = release.version.canonicalString
            let isSkipped = settings.skippedUpdateVersion == version
            menuAvailableVersion = isSkipped ? nil : version

            if manual {
                lastManualDiscoveryWasSkipped = isSkipped
                manualCheckState = .updateAvailable(release)
                // Manual review supersedes any pending/active automatic banner for this version.
                promptedVersionsThisLaunch.insert(version)
                pendingIdlePromptRelease = nil
                if activeBannerRelease?.version.canonicalString == version {
                    activeBannerRelease = nil
                }
                idleSettleTask?.cancel()
                idleSettleTask = nil
                return
            }

            guard !isSkipped else {
                pendingIdlePromptRelease = nil
                return
            }
            if let snoozed = settings.updateSnoozedUntil, now < snoozed {
                pendingIdlePromptRelease = nil
                return
            }
            guard !promptedVersionsThisLaunch.contains(version) else {
                return
            }

            if isBusyProvider() || !canPresentBannerProvider() {
                pendingIdlePromptRelease = release
            } else {
                pendingIdlePromptRelease = release
                presentPendingIdlePromptIfEligible()
            }

        case .upToDate(let current):
            settings.lastSuccessfulUpdateCheckAt = now
            settings.updateConsecutiveFailures = 0
            settings.updateNextRetryAt = nil
            latestAvailableRelease = nil
            menuAvailableVersion = nil
            pendingIdlePromptRelease = nil
            activeBannerRelease = nil
            lastManualDiscoveryWasSkipped = false
            idleSettleTask?.cancel()
            idleSettleTask = nil
            if manual {
                manualCheckState = .upToDate(currentVersion: current.canonicalString)
            }

        case .failed(let error):
            // Never overwrite lastSuccessfulUpdateCheckAt on failure and never report up to date.
            let failures = settings.updateConsecutiveFailures + 1
            settings.updateConsecutiveFailures = failures
            settings.updateNextRetryAt = Self.nextRetryDate(
                for: error, consecutiveFailures: failures, now: now)
            if manual {
                manualCheckState = .failed(error)
            }
        }
    }

    private func presentPendingIdlePromptIfEligible() {
        guard let release = pendingIdlePromptRelease else { return }
        let now = nowProvider()
        let version = release.version.canonicalString

        if settings.skippedUpdateVersion == version {
            pendingIdlePromptRelease = nil
            menuAvailableVersion = nil
            return
        }
        if let snoozed = settings.updateSnoozedUntil, now < snoozed {
            pendingIdlePromptRelease = nil
            return
        }
        guard !promptedVersionsThisLaunch.contains(version) else {
            pendingIdlePromptRelease = nil
            return
        }
        guard !isBusyProvider(), canPresentBannerProvider() else { return }

        if idleSettleDelay <= .zero {
            commitBannerPresentation(release)
            return
        }

        idleSettleTask?.cancel()
        let delay = idleSettleDelay
        idleSettleTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled, let self else { return }
            self.commitBannerPresentation(release)
        }
    }

    private func commitBannerPresentation(_ release: GitHubReleaseCandidate) {
        let now = nowProvider()
        let version = release.version.canonicalString
        guard pendingIdlePromptRelease?.version.canonicalString == version else { return }
        guard settings.skippedUpdateVersion != version else {
            pendingIdlePromptRelease = nil
            return
        }
        if let snoozed = settings.updateSnoozedUntil, now < snoozed {
            pendingIdlePromptRelease = nil
            return
        }
        guard !promptedVersionsThisLaunch.contains(version) else {
            pendingIdlePromptRelease = nil
            return
        }
        guard !isBusyProvider(), canPresentBannerProvider() else { return }

        pendingIdlePromptRelease = nil
        promptedVersionsThisLaunch.insert(version)
        activeBannerRelease = release
        idleSettleTask = nil
    }
}
