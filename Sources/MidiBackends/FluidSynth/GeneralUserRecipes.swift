// SPDX-License-Identifier: GPL-3.0-or-later
import CFluidSynth
import Foundation
import MidiCompat
import MidiEngineCore

/// Only unrepresented effects and mixed XG SFX kits, not a replacement GM bank.
struct GeneralUserRecipe: Decodable {
    let standard: MIDIStandard
    let msb, pc: UInt8
    let name: String
    let values: [Float]
    var drum: Bool { standard == .xg && msb == 126 }
    var bank: UInt8 { drum ? 151 : 130 }

    static let all: [Self] = {
        guard let url = Bundle.module.url(forResource: "GeneralUser", withExtension: "json"),
              let data = try? Data(contentsOf: url),
              let list = try? JSONDecoder().decode([Self].self, from: data), list.count <= 128,
              list.allSatisfy({ $0.values.count == ($0.drum ? 128 : 1) * 26 }) else { return [] }
        return list
    }()

    static func register(font: OpaquePointer, source: PresetSourceID, entries: inout [PresetEntry]) {
        for (i, recipe) in all.enumerated() {
            let query = PresetQuery(standard: recipe.standard, cc0: recipe.msb,
                                    program: recipe.pc, isDrumPart: recipe.drum)
            guard let address = PresetCatalog.recipeAddress(query, drum: recipe.drum) else { continue }
            // A second stack build can revisit the same sfont.
            let bank = Int32(recipe.bank)
            let program = recipe.drum ? Int32(recipe.pc) : Int32(i)
            if fluid_sfont_get_preset(font, bank, program) == nil {
                let result = recipe.values.withUnsafeBufferPointer {
                    fluid_sfont_add_gu_preset(font, bank, program, recipe.name,
                                               $0.baseAddress, recipe.drum ? 128 : 1)
                }
                guard result == 0 else { continue }
            }
            var entry = PresetEntry(source: source, bank: recipe.bank, program: UInt8(program),
                                    name: recipe.name, isGeneralUser: true)
            entry.recipeAddress = address
            entries.append(entry)
        }
    }

    /// Virtual presets have no zones. Pin physical sources before selecting on the audio thread.
    static func pinLayers(_ key: FluidPresetKey, synth: OpaquePointer, sfid: Int32) -> Bool {
        guard let i = all.indices.first(where: {
            all[$0].bank == key.bank && (all[$0].drum ? Int(all[$0].pc) : $0) == Int(key.program)
        }) else { return false }
        let values = all[i].values
        for base in stride(from: 0, to: values.count, by: 26) {
            for j in [base, base + 6] where values[j + 3] > 0 {
                guard fluid_synth_pin_preset(synth, sfid, Int32(values[j]), Int32(values[j + 1])) == 0
                else { return false }
            }
        }
        return true
    }
}
