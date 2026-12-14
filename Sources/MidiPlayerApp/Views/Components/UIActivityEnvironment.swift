// SPDX-License-Identifier: GPL-3.0-or-later
// App-level UI activity flag: hidden windows stop per-frame TimelineViews.
// Default true keeps previews/tests and the mini player unchanged.

import SwiftUI

private struct MidiUIActiveKey: EnvironmentKey {
    static let defaultValue = true
}

extension EnvironmentValues {
    var midiUIActive: Bool {
        get { self[MidiUIActiveKey.self] }
        set { self[MidiUIActiveKey.self] = newValue }
    }
}
