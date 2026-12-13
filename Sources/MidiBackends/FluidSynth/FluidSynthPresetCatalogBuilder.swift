// SPDX-License-Identifier: GPL-3.0-or-later
// E16: PresetCatalog builder from loaded SoundFonts (§5.4 item 1).
//
// Enumerates every loaded sfont's real (bank, program) presets via
// `fluid_sfont_iteration_start/next` so `PresetResolver` only offers what
// actually exists (the no-silence/no-wrong-piano root fix). Control side only
// (E19 calls after stack loads, under §7.4 ownership).

import CFluidSynth
import Foundation
import MidiCompat
import MidiEngineCore

/// Builds one catalog per loaded SoundFont.
/// - Parameter fonts: `(sfont_id, source)` pairs in stack order (E16 assigns
///   `PresetSourceID`s; later entries layer over earlier ones in E19's search).
/// - Returns: catalogs keyed by source (empty when a font yields nothing —
///   E19 treats empty as "no offer", never as an error).
public func fluidBuildPresetCatalogs(
    synth: OpaquePointer, fonts: [(sfontID: Int32, source: PresetSourceID)]
) -> [PresetSourceID: PresetCatalog] {
    var out: [PresetSourceID: PresetCatalog] = [:]
    for (sfid, source) in fonts {
        guard let sfont = fluid_synth_get_sfont_by_id(synth, sfid) else { continue }
        var entries: [PresetEntry] = []
        fluid_sfont_iteration_start(sfont)
        while let preset = fluid_sfont_iteration_next(sfont) {
            let bank = fluid_preset_get_banknum(preset)
            let program = fluid_preset_get_num(preset)
            guard bank >= 0, bank <= 128, program >= 0, program <= 127 else {
                continue  // outside the SF2/DLS bank space E07 models (defensive)
            }
            let name: String
            if let cName = fluid_preset_get_name(preset) {
                name = String(cString: cName)
            } else {
                name = ""
            }
            entries.append(
                PresetEntry(
                    source: source, bank: UInt8(bank), program: UInt8(program), name: name
                ))
        }
        out[source] = PresetCatalog(entries: entries)
    }
    return out
}
