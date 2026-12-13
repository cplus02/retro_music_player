// SPDX-License-Identifier: GPL-3.0-or-later
// E23: SysEx payload-arena handoff. E13 sends `.sysEx(handle)` events whose
// bytes live in the song's PayloadArena; backends that consume raw SysEx
// (FluidSynth MTS, MT-32) resolve handles through the arena E19 sets per
// song (nil clears on unload). Control-side only.

import MidiEngineCore

/// A backend that resolves `.sysEx(handle)` events against the song arena.
public protocol ArenaConsumingBackend: MIDISinkBackend {
    /// Sets the arena for handle resolution (nil = none adopted).
    func setActiveArena(_ arena: PayloadArena?)
}
