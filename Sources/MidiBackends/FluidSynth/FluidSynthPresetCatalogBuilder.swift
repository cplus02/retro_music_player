// SPDX-License-Identifier: GPL-3.0-or-later
// PresetCatalog builder from loaded SoundFonts (§5.4 item 1).
//
// Enumerates every loaded sfont's real (bank, program) presets via
// `fluid_sfont_iteration_start/next` so `PresetResolver` only offers what
// actually exists (the no-silence/no-wrong-piano root fix). Control side only
// (MIDIPlayerEngine calls after stack loads, under §7.4 ownership).

import CFluidSynth
import CryptoKit
import Foundation
import MidiCompat
import MidiEngineCore

// Control side only. A renamed copy is fine, an unrelated font with the same name isn't.
private func isGeneralUser(_ font: OpaquePointer) -> Bool {
    guard let name = fluid_sfont_get_name(font) else { return false }
    let url = URL(fileURLWithPath: String(cString: name))
    guard let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize,
        size == 32_319_396 || size == 63_158_032,
        let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { return false }
    let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    return digest == "9575028c7a1f589f5770fccc8cff2734566af40cd26ed836944e9a5152688cfe"
        || digest == "155fa704e355e14622bb2507fa6f9d509ad8b2e4a0afc1e53a440a92e193ab95"
}

/// Builds one catalog per loaded SoundFont.
/// - Parameter fonts: `(sfont_id, source)` pairs in stack order (FluidSynthBackend assigns
///   `PresetSourceID`s; later entries layer over earlier ones in MIDIPlayerEngine's search).
/// - Returns: catalogs keyed by source (empty when a font yields nothing —
///   MIDIPlayerEngine treats empty as "no offer", never as an error).
public func fluidBuildPresetCatalogs(
    synth: OpaquePointer, fonts: [(sfontID: Int32, source: PresetSourceID)],
    enableGeneralUserMapping: Bool = true
) -> [PresetSourceID: PresetCatalog] {
    var out: [PresetSourceID: PresetCatalog] = [:]
    for (sfid, source) in fonts {
        guard let sfont = fluid_synth_get_sfont_by_id(synth, sfid) else { continue }
        let bundled = isGeneralUser(sfont)
        let useGU = bundled && enableGeneralUserMapping
        var entries: [PresetEntry] = []
        fluid_sfont_iteration_start(sfont)
        while let preset = fluid_sfont_iteration_next(sfont) {
            let bank = fluid_preset_get_banknum(preset)
            let program = fluid_preset_get_num(preset)
            guard bank >= 0, bank <= 128 || (useGU && bank == 129), program >= 0, program <= 127 else {
                continue  // outside the SF2/DLS bank space PreScanner models (defensive)
            }
            let name: String
            if let cName = fluid_preset_get_name(preset) {
                name = String(cString: cName)
            } else {
                name = ""
            }
            entries.append(
                PresetEntry(
                    source: source, bank: UInt8(bank), program: UInt8(program),
                    name: name, isGeneralUser: useGU, isBundledGeneralUser: bundled
                ))
        }
        if useGU {
            GeneralUserRecipe.register(font: sfont, source: source, entries: &entries)
        }
        out[source] = PresetCatalog(entries: entries)
    }
    return out
}
