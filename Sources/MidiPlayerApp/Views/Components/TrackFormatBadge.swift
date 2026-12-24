// SPDX-License-Identifier: GPL-3.0-or-later
// 合成器格式徽章：override 圖釘、分類圖示＋名稱與 hover 說明，
// 播放列表列與待播清單列共用同一外觀。

import MidiEngineKit
import SwiftUI

struct TrackFormatBadge: View {
    let category: SynthCategory
    let chosenStandard: MIDIStandard?

    var body: some View {
        HStack(spacing: 3) {
            if chosenStandard != nil {
                Image(systemName: "pin.fill")
                    .font(.system(size: 8))
                    .accessibilityHidden(true)
            }
            Label(category.title, systemImage: category.symbolName)
                .labelStyle(.titleAndIcon)
        }
        .font(DesignTokens.auxFont)
        .foregroundStyle(
            chosenStandard == nil
                ? Color.secondary : DesignTokens.accentAmber
        )
        .lineLimit(1)
        .fixedSize(horizontal: true, vertical: false)
        .help(
            chosenStandard.map {
                L10n.tr("ui.1310a8bff3", "\(displayName(for: $0))")
            } ?? category.detail)
    }
}