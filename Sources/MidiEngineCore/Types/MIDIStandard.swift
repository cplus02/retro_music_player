// SPDX-License-Identifier: GPL-3.0-or-later
// S04: detected/locked MIDI standard (ENGINE_SPEC §5.1).

/// MIDI standard variant. Raw values are stable identifiers, not display
/// strings (presentation mapping lives in the UI layer).
public enum MIDIStandard: String, Sendable, CaseIterable, Codable {
    case gm1
    case gm2
    case gs
    case xg
    case mt32
}
