// SPDX-License-Identifier: GPL-3.0-or-later
// Non-blocking floating glass reminder card shown once after playback/export
// becomes idle when an automatic check discovers a newer stable release.

import SwiftUI

public struct UpdateReminderBanner: View {
    @Environment(PlayerViewModel.self) private var player
    let release: GitHubReleaseCandidate

    public init(release: GitHubReleaseCandidate) {
        self.release = release
    }

    private var currentVersionLabel: String {
        player.updates.currentVersionString ?? "—"
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: DesignTokens.space8) {
            HStack(alignment: .top, spacing: DesignTokens.space8) {
                Image(systemName: "arrow.down.circle.fill")
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(DesignTokens.accentAmber)
                    .padding(.top, 1)
                VStack(alignment: .leading, spacing: 2) {
                    Text(L10n.tr("update.banner.title", "\(release.version.canonicalString)"))
                        .font(DesignTokens.bodyFont.weight(.semibold))
                        .foregroundStyle(Color.primary)
                    Text(L10n.tr("update.banner.currentVersion", "\(currentVersionLabel)"))
                        .font(DesignTokens.auxFont)
                        .foregroundStyle(Color.secondary)
                }
                Spacer(minLength: DesignTokens.space8)
                Button {
                    player.updates.dismissBanner()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(Color.secondary)
                        .frame(width: 22, height: 22)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(L10n.tr("update.action.dismiss"))
                .accessibilityLabel(L10n.tr("update.action.dismiss"))
            }
            HStack(spacing: DesignTokens.space8) {
                Button(L10n.tr("update.action.viewUpdate")) {
                    player.updates.viewUpdate(release)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)

                Button(L10n.tr("update.action.remindTomorrow")) {
                    player.updates.remindMeTomorrow(release)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                Button(L10n.tr("update.action.skipVersion")) {
                    player.updates.skipVersion(release)
                }
                .buttonStyle(.borderless)
                .controlSize(.small)
                .foregroundStyle(Color.secondary)
            }
        }
        .padding(DesignTokens.space12)
        .frame(maxWidth: 400, alignment: .leading)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: DesignTokens.radiusPanel))
        .overlay(
            RoundedRectangle(cornerRadius: DesignTokens.radiusPanel)
                .strokeBorder(Color.primary.opacity(0.14), lineWidth: 0.75)
        )
        .shadow(
            color: Color.black.opacity(DesignTokens.l1ShadowOpacity),
            radius: DesignTokens.l1ShadowRadius,
            y: DesignTokens.l1ShadowYOffset
        )
        .transition(.opacity.combined(with: .move(edge: .top)))
    }
}
