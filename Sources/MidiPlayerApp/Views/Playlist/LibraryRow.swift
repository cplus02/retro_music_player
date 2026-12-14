// SPDX-License-Identifier: GPL-3.0-or-later
// Saved-list row. A click expands a preview (never replaces the queue);
// loading is an explicit action. Unreadable lists stay visible, not loadable.

import SwiftUI

public struct LibraryRow: View {
    let summary: PlaylistSummary
    let isSelected: Bool
    let isExpanded: Bool
    let preview: PlaylistDocument?
    let onLoad: () -> Void
    let onAppend: () -> Void
    /// 曲庫背景掃描出的時長；清單文件本身沒有存時長時用它顯示。
    let durationFor: ((PlaylistItem) -> Double?)?

    public init(
        summary: PlaylistSummary, isSelected: Bool = false, isExpanded: Bool = false,
        preview: PlaylistDocument? = nil, onLoad: @escaping () -> Void = {},
        onAppend: @escaping () -> Void = {}, durationFor: ((PlaylistItem) -> Double?)? = nil
    ) {
        self.summary = summary
        self.isSelected = isSelected
        self.isExpanded = isExpanded
        self.preview = preview
        self.onLoad = onLoad
        self.onAppend = onAppend
        self.durationFor = durationFor
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: DesignTokens.space8) {
            header
            if isExpanded, let preview {
                expanded(preview)
            }
        }
        .padding(.vertical, DesignTokens.space4)
    }

    private var header: some View {
        HStack(spacing: DesignTokens.space8) {
            Image(systemName: summary.isUnreadable ? "exclamationmark.triangle" : "chevron.right")
                .font(DesignTokens.auxFont.weight(.semibold))
                .foregroundStyle(summary.isUnreadable ? Color.red : Color.secondary)
                .rotationEffect(.degrees(isExpanded ? 90 : 0))
                .frame(width: DesignTokens.space12)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(summary.isUnreadable ? DesignTokens.Copy.listUnreadable : summary.name)
                    .font(DesignTokens.bodyFont)
                    .fontWeight(isSelected ? .semibold : .regular)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Text(summary.isUnreadable ? "檔案已損毀（已保留 .corrupt）" : subtitle)
                    .font(DesignTokens.auxFont)
                    .foregroundStyle(Color.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
            if summary.needsUpdate {
                Text("需更新")
                    .font(DesignTokens.auxFont)
                    .foregroundStyle(Color.orange)
            }
            if isSelected {
                Circle()
                    .fill(DesignTokens.accentAmber)
                    .frame(width: DesignTokens.space8, height: DesignTokens.space8)
                    .help("目前佇列來自這份清單")
            }
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityLabel(
            summary.isUnreadable
                ? "無法讀取的清單"
                : "\(summary.name)，\(summary.count) 首\(isSelected ? "，目前佇列來源" : "")")
        .accessibilityHint(isExpanded ? "收合" : "展開預覽")
    }

    private var subtitle: String {
        DesignTokens.Copy.trackCount(summary.count) + DesignTokens.Copy.listSeparator
            + summary.modifiedAt.formatted(.dateTime.month(.defaultDigits).day())
    }

    private func expanded(_ doc: PlaylistDocument) -> some View {
        VStack(alignment: .leading, spacing: DesignTokens.space4) {
            ForEach(Array(doc.items.prefix(DesignTokens.libraryPreviewCount).enumerated()), id: \.element.id) { i, item in
                HStack(spacing: DesignTokens.space8) {
                    Text("\(i + 1)")
                        .monospacedDigit()
                        .frame(width: DesignTokens.space16, alignment: .trailing)
                    Text(item.title).lineLimit(1).truncationMode(.tail)
                    Spacer(minLength: 0)
                    Text((item.durationSec ?? durationFor?(item)).flatMap { $0 > 0 ? DesignTokens.Copy.formatClock($0) : nil } ?? "--:--")
                        .monospacedDigit()
                        .frame(width: 44, alignment: .trailing)
                }
                .font(DesignTokens.auxFont)
                .foregroundStyle(Color.secondary)
            }
            if doc.items.count > DesignTokens.libraryPreviewCount {
                Text("還有 \(doc.items.count - DesignTokens.libraryPreviewCount) 首")
                    .font(DesignTokens.auxFont)
                    .foregroundStyle(Color.secondary)
                    .padding(.leading, DesignTokens.space24)
            }
            HStack(spacing: DesignTokens.space8) {
                Button(DesignTokens.Copy.loadIntoQueue, action: onLoad)
                    .buttonStyle(.borderedProminent)
                    .tint(DesignTokens.accentAmber)
                Button(DesignTokens.Copy.appendToQueueEnd, action: onAppend)
                    .buttonStyle(.bordered)
            }
            .controlSize(.small)
            .disabled(doc.items.isEmpty)
            .padding(.top, DesignTokens.space4)
        }
        .padding(.leading, DesignTokens.space16)
    }
}
