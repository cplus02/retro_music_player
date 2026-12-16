// SPDX-License-Identifier: GPL-3.0-or-later

import MidiEngineKit
import SwiftUI

/// 指定音源種類 ▸（多選批次；不用先播放）。
/// Stateless: callers supply each item's current override and the action.
struct StandardOverrideMenu: View {
    let values: [MIDIStandard?]
    let onSelect: (MIDIStandard?) -> Void

    var body: some View {
        let same = values.dropFirst().allSatisfy { $0 == values.first }
        let current: MIDIStandard? = same ? (values.first ?? nil) : nil
        SongStandardMenu(
            currentStandard: current,
            mixed: !same,
            detectedStandard: nil,
            action: onSelect
        )
    }
}
