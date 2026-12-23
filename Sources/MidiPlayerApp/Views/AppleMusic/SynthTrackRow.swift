// SPDX-License-Identifier: GPL-3.0-or-later

import MidiEngineKit
import SwiftUI

/// Category song row: synth icon, title, source lists + folder, mono duration.
struct SynthTrackRow: View {
    let entry: SynthTrackEntry
    let isMissing: Bool
    let standardOverride: MIDIStandard?

    var body: some View {
        HStack(alignment: .center, spacing: DesignTokens.space8) {
            HStack(spacing: 2) {
                Image(systemName: entry.category.symbolName)
                if standardOverride != nil {
                    Image(systemName: "pin.fill").font(.system(size: 8))
                }
            }
            .foregroundStyle(
                standardOverride == nil ? Color.secondary : DesignTokens.accentAmber
            )
            .frame(width: 20)
            .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(entry.item.title)
                    .font(DesignTokens.bodyFont)
                    .foregroundStyle(isMissing ? Color.secondary : Color.primary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .trackPathHelp(entry.item.fallbackPath)
                HStack(spacing: DesignTokens.space4) {
                    Text(entry.sourceNames.joined(separator: L10n.tr("format.separator")))
                    Text("·")
                    Text(entry.folderName)
                    if isMissing {
                        Text(DesignTokens.Copy.missingFile)
                    }
                }
                .font(DesignTokens.auxFont)
                .foregroundStyle(Color.secondary)
                .lineLimit(1)
            }
            Spacer(minLength: DesignTokens.space4)
            Text(clock)
                .font(DesignTokens.auxFont)
                .monospacedDigit()
                .foregroundStyle(Color.secondary)
                .frame(width: 48, alignment: .trailing)
        }
        .padding(.vertical, DesignTokens.space4)
        .padding(.trailing, DesignTokens.space4)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityLabel(
            L10n.tr(
                "format.track", entry.item.title, entry.category.title,
                entry.sourceNames.joined(separator: L10n.tr("format.separator")))
                + (isMissing ? L10n.tr("ui.f8152136f3") : "")
        )
    }

    private var clock: String {
        if let seconds = entry.durationSeconds, seconds > 0 {
            return DesignTokens.Copy.formatClock(seconds)
        }
        return "--:--"
    }
}
