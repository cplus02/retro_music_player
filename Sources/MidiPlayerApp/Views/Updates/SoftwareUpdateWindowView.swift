// SPDX-License-Identifier: GPL-3.0-or-later
// Non-modal Software Update window opened by "Check for Updates…" under About
// in the App menu. Shows checking progress, available release (including
// previously skipped versions), up-to-date status, or clear error guidance.

import SwiftUI

public struct SoftwareUpdateWindowView: View {
    public static let windowID = "software-update"

    @Environment(PlayerViewModel.self) private var player
    @Environment(\.dismiss) private var dismiss

    public init() {}

    private var currentVersionLabel: String {
        player.updates.currentVersionString ?? "—"
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: DesignTokens.space16) {
            switch player.updates.manualCheckState {
            case .idle, .checking:
                checkingView
            case .updateAvailable(let release):
                updateAvailableView(release)
            case .upToDate(let current):
                upToDateView(current)
            case .failed(let error):
                failedView(error)
            }
        }
        .padding(DesignTokens.space24)
        .frame(width: 440, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
    }

    private var checkingView: some View {
        HStack(spacing: DesignTokens.space12) {
            ProgressView()
                .controlSize(.regular)
            VStack(alignment: .leading, spacing: 2) {
                Text(L10n.tr("update.settings.checking"))
                    .font(DesignTokens.songTitleFont)
                Text(L10n.tr("update.banner.currentVersion", "\(currentVersionLabel)"))
                    .font(DesignTokens.auxFont)
                    .foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func updateAvailableView(_ release: GitHubReleaseCandidate) -> some View {
        VStack(alignment: .leading, spacing: DesignTokens.space12) {
            HStack(alignment: .top, spacing: DesignTokens.space12) {
                Image(systemName: "arrow.down.circle.fill")
                    .font(.system(size: 28))
                    .foregroundStyle(DesignTokens.accentAmber)
                VStack(alignment: .leading, spacing: DesignTokens.space4) {
                    Text(L10n.tr("update.banner.title", "\(release.version.canonicalString)"))
                        .font(DesignTokens.songTitleFont)
                    Text(L10n.tr("update.banner.currentVersion", "\(currentVersionLabel)"))
                        .font(DesignTokens.bodyFont)
                        .foregroundStyle(.secondary)
                    if player.updates.lastManualDiscoveryWasSkipped {
                        Text(L10n.tr("update.status.skippedNote"))
                            .font(DesignTokens.auxFont)
                            .foregroundStyle(DesignTokens.accentAmber)
                    }
                }
            }
            HStack(spacing: DesignTokens.space8) {
                Button(L10n.tr("update.action.skipVersion")) {
                    player.updates.skipVersion(release)
                    dismiss()
                }
                Button(L10n.tr("update.action.remindTomorrow")) {
                    player.updates.remindMeTomorrow(release)
                    dismiss()
                }
                Spacer()
                Button(L10n.tr("update.action.close")) {
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)
                Button(L10n.tr("update.action.viewUpdate")) {
                    player.updates.viewUpdate(release)
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
            }
        }
    }

    private func upToDateView(_ current: String) -> some View {
        VStack(alignment: .leading, spacing: DesignTokens.space12) {
            HStack(alignment: .top, spacing: DesignTokens.space12) {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 28))
                    .foregroundStyle(.green)
                VStack(alignment: .leading, spacing: DesignTokens.space4) {
                    Text(L10n.tr("update.status.upToDate", "\(current)"))
                        .font(DesignTokens.songTitleFont)
                }
            }
            HStack {
                Spacer()
                Button(L10n.tr("update.action.ok")) {
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
            }
        }
    }

    private func failedView(_ error: UpdateCheckError) -> some View {
        VStack(alignment: .leading, spacing: DesignTokens.space12) {
            HStack(alignment: .top, spacing: DesignTokens.space12) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 28))
                    .foregroundStyle(DesignTokens.accentAmber)
                VStack(alignment: .leading, spacing: DesignTokens.space4) {
                    Text(L10n.tr("update.error.title"))
                        .font(DesignTokens.songTitleFont)
                    Text(Self.errorMessage(for: error))
                        .font(DesignTokens.bodyFont)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            HStack {
                Button(L10n.tr("update.action.close")) {
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)
                Spacer()
                if !Self.isInvalidLocalVersion(error) {
                    Button(L10n.tr("update.action.retry")) {
                        Task { await player.updates.checkManually() }
                    }
                    .buttonStyle(.borderedProminent)
                }
            }
        }
    }

    private static func isInvalidLocalVersion(_ error: UpdateCheckError) -> Bool {
        if case .invalidLocalVersion = error { return true }
        return false
    }

    nonisolated public static func errorMessage(for error: UpdateCheckError) -> String {
        switch error {
        case .offline:
            L10n.tr("update.error.offline")
        case .invalidLocalVersion:
            L10n.tr("update.error.invalidLocalVersion")
        case .rateLimited:
            L10n.tr("update.error.rateLimited")
        case .prereleaseOrDraft, .missingExpectedAsset,
            .httpError, .malformedResponse:
            L10n.tr("update.error.unavailable")
        }
    }
}
