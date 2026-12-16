// SPDX-License-Identifier: GPL-3.0-or-later
// 「音源」選單：單曲指定 > 全域標準鎖定 > 自動偵測。播放面板與播放列表／
// 待播清單右鍵共用同一個選單，選項與順序一致。

import MidiEngineKit
import SwiftUI

public struct SongStandardMenu<Label: View>: View {
    @Environment(PlayerViewModel.self) private var shell
    /// What the selection currently uses (nil = automatic). For a mixed
    /// multi-selection pass nil and set `mixed` so no row is checkmarked.
    let currentStandard: MIDIStandard?
    let mixed: Bool
    let detectedStandard: MIDIStandard?
    let detectedFormat: String?
    let action: (MIDIStandard?) -> Void
    let label: () -> Label

    public init(
        currentStandard: MIDIStandard?, mixed: Bool = false,
        detectedStandard: MIDIStandard?, detectedFormat: String? = nil,
        action: @escaping (MIDIStandard?) -> Void,
        @ViewBuilder label: @escaping () -> Label
    ) {
        self.currentStandard = currentStandard
        self.mixed = mixed
        self.detectedStandard = detectedStandard
        self.detectedFormat = detectedFormat
        self.action = action
        self.label = label
    }

    public var body: some View {
        Menu {
            Button {
                action(nil)
            } label: {
                if currentStandard == nil && !mixed {
                    SwiftUI.Label(autoTitle, systemImage: "checkmark")
                } else {
                    Text(autoTitle)
                }
            }
            if currentStandard != nil || mixed {
                Button(L10n.tr("ui.017d8cd53e")) { action(nil) }
            }
            Divider()
            ForEach(MIDIStandard.allCases, id: \.rawValue) { standard in
                Button {
                    action(standard)
                } label: {
                    if currentStandard == standard && !mixed {
                        SwiftUI.Label(displayName(for: standard), systemImage: "checkmark")
                    } else {
                        Text(displayName(for: standard))
                    }
                }
            }
        } label: {
            label()
        }
    }

    private var autoTitle: String {
        if let detectedFormat { return L10n.tr("ui.2a132fad62", "\(detectedFormat)") }
        if let detectedStandard {
            return L10n.tr("ui.2a132fad62", "\(displayName(for: detectedStandard))")
        }
        return L10n.tr("SafariSettingsView.automatic")
    }
}

extension SongStandardMenu where Label == SwiftUI.Label<Text, Image> {
    /// Compact row/context-menu entry: 「指定音源種類」submenu.
    public init(
        currentStandard: MIDIStandard?, mixed: Bool = false,
        detectedStandard: MIDIStandard?, action: @escaping (MIDIStandard?) -> Void
    ) {
        self.init(
            currentStandard: currentStandard, mixed: mixed,
            detectedStandard: detectedStandard, action: action
        ) {
            SwiftUI.Label(L10n.tr("ui.dc9c9f98b5"), systemImage: "pianokeys")
        }
    }
}
