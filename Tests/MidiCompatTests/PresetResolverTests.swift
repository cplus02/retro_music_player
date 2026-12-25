// SPDX-License-Identifier: GPL-3.0-or-later
// E07: PresetCatalog + PresetResolver acceptance (ENGINE_SPEC §5.4).

import Foundation
import Testing

@testable import MidiCompat

private let topSource = PresetSourceID(rawValue: 1)
private let bottomSource = PresetSourceID(rawValue: 2)

private func entry(
    _ source: PresetSourceID, _ bank: UInt8, _ program: UInt8, _ name: String
) -> PresetEntry {
    PresetEntry(source: source, bank: bank, program: program, name: name)
}

private func resolved(_ answer: PresetAnswer) -> ResolvedPreset {
    guard case .resolved(let r) = answer.resolution else {
        Issue.record("expected resolved, got \(answer.resolution)")
        return ResolvedPreset(source: topSource, bank: 0, program: 0, resolvedName: "")
    }
    return r
}

@Test func stackTopLayerWins() {
    let catalog = PresetCatalog(entries: [
        entry(topSource, 0, 40, "Top Violin"),
        entry(bottomSource, 0, 40, "Bottom Violin"),
        entry(bottomSource, 0, 41, "Bottom Viola"),
    ])
    #expect(
        catalog.lookup(bank: 0, program: 40) == PresetHit(source: topSource, name: "Top Violin"))
    #expect(
        catalog.lookup(bank: 0, program: 41)
            == PresetHit(source: bottomSource, name: "Bottom Viola"))
    #expect(catalog.lookup(bank: 0, program: 42) == nil)
}

@Test func xgArrangementDetection() {
    #expect(PresetCatalog(entries: [entry(topSource, 127, 0, "Std1")]).isXGArranged)
    #expect(!PresetCatalog(entries: [entry(topSource, 128, 0, "Std1")]).isXGArranged)
    #expect(!PresetCatalog().isXGArranged)
    #expect(PresetCatalog().isEmpty)
}

@Test func pianoOnlySoundFontDrumIsUnresolved() {
    let catalog = PresetCatalog(entries: [entry(topSource, 0, 0, "Piano")])
    let answer = PresetResolver().resolve(
        PresetQuery(standard: .gm1, program: 0, isDrumPart: true), in: catalog
    )
    #expect(answer.resolution == .unresolved(reason: .missingDrumPreset))
    // Must never fall back to (0, 0) piano for drums.
    if case .resolved(let r) = answer.resolution {
        Issue.record("drum resolved to melodic: bank \(r.bank) program \(r.program)")
    }
    #expect(MissingPresetReason.missingDrumPreset.code == .missingDrumPreset)
    #expect(MissingPresetReason.missingMelodicPreset.code == .missingMelodicPreset)
}

@Test func emptyCatalogMelodicIsUnresolved() {
    let answer = PresetResolver().resolve(
        PresetQuery(standard: .gs, cc0: 8, program: 40), in: PresetCatalog()
    )
    #expect(answer.resolution == .unresolved(reason: .missingMelodicPreset))
}

@Test func gm1IgnoresGarbageBanks() {
    let catalog = PresetCatalog(entries: [entry(topSource, 0, 3, "Honky-tonk")])
    let answer = PresetResolver().resolve(
        PresetQuery(standard: .gm1, cc0: 9, cc32: 5, program: 3), in: catalog
    )
    let r = resolved(answer)
    #expect(r.bank == 0 && r.program == 3)
    #expect(r.fallbackDetail?.kind == .bankIgnored)
    #expect(r.fallbackDetail?.requestedCC0 == 9)
    #expect(r.fallbackDetail?.requestedCC32 == 5)
    #expect(answer.diagnostic == nil)
}

@Test func gm1UnbankedHasNoFallback() {
    let catalog = PresetCatalog(entries: [entry(topSource, 0, 3, "Honky-tonk")])
    let answer = PresetResolver().resolve(PresetQuery(standard: .gm1, program: 3), in: catalog)
    #expect(resolved(answer).fallbackDetail == nil)
}

@Test func gsSubCapitalChain() {
    let resolver = PresetResolver()
    // Direct variation hit: no fallback.
    var catalog = PresetCatalog(entries: [
        entry(topSource, 9, 40, "Var9"), entry(topSource, 8, 40, "Var8"),
        entry(topSource, 0, 40, "Violin"),
    ])
    var r = resolved(resolver.resolve(PresetQuery(standard: .gs, cc0: 9, program: 40), in: catalog))
    #expect(r.bank == 9 && r.fallbackDetail == nil)
    // Sub-capital (9 & 0x78 = 8) hit.
    catalog = PresetCatalog(entries: [
        entry(topSource, 8, 40, "Var8"), entry(topSource, 0, 40, "Violin"),
    ])
    r = resolved(resolver.resolve(PresetQuery(standard: .gs, cc0: 9, program: 40), in: catalog))
    #expect(r.bank == 8 && r.fallbackDetail?.kind == .variationToCapital)
    // Capital fallback.
    catalog = PresetCatalog(entries: [entry(topSource, 0, 40, "Violin")])
    r = resolved(resolver.resolve(PresetQuery(standard: .gs, cc0: 9, program: 40), in: catalog))
    #expect(r.bank == 0 && r.fallbackDetail?.kind == .variationToCapital)
    // CC0 already capital-aligned (8 & 0x78 = 8): single step to capital.
    r = resolved(resolver.resolve(PresetQuery(standard: .gs, cc0: 8, program: 40), in: catalog))
    #expect(r.bank == 0 && r.fallbackDetail?.kind == .variationToCapital)
}

@Test func gsMapSelectRecorded() {
    let catalog = PresetCatalog(entries: [entry(topSource, 0, 0, "Piano")])
    let resolver = PresetResolver()
    let noted = resolver.resolve(
        PresetQuery(standard: .gs, cc0: 0, cc32: 2, program: 0), in: catalog)
    #expect(noted.diagnostic?.code == .gsMapSelectNoted)
    #expect(noted.diagnostic?.severity == .info)
    #expect(resolved(noted).bank == 0)  // Map select never steers selection.
    #expect(
        resolver.resolve(PresetQuery(standard: .gs, cc0: 0, program: 0), in: catalog).diagnostic
            == nil)
    #expect(
        resolver.resolve(PresetQuery(standard: .gs, cc0: 0, cc32: 0, program: 0), in: catalog)
            .diagnostic == nil)
    #expect(
        resolver.resolve(PresetQuery(standard: .gs, cc0: 0, cc32: 5, program: 0), in: catalog)
            .diagnostic == nil)
    #expect(
        resolver.resolve(PresetQuery(standard: .gm1, cc32: 2, program: 0), in: catalog)
            .diagnostic == nil)
}

@Test func gsBank127SelectsMelodicNeverDrums() {
    let resolver = PresetResolver()
    let drumOnly = PresetCatalog(entries: [
        entry(topSource, 128, 9, "Roomish"), entry(topSource, 128, 0, "Standard"),
        entry(topSource, 120, 9, "Room Kit"),
    ])
    let q = PresetQuery(standard: .gs, cc0: 127, program: 9)
    #expect(resolver.resolve(q, in: drumOnly).resolution == .unresolved(reason: .missingMelodicPreset))

    let withMelodic = PresetCatalog(entries: [
        entry(topSource, 0, 9, "Glockenspiel"),
        entry(topSource, 128, 9, "Roomish"),
        entry(topSource, 120, 9, "Room Kit"),
    ])
    let sel = resolver.select(q, in: withMelodic)
    #expect(!sel.isDrum && sel.bank == 0 && sel.program == 9)
    #expect(sel.fallbackKind == .variationToCapital)
}

@Test func gsProgram56StillSelectsSFXKit() {
    // Contrast with the XG guard: in GS space bank 128 program 56 is the SFX
    // kit legitimately, so a GS drum-part query still resolves to it directly.
    let catalog = PresetCatalog(entries: [
        entry(topSource, 128, 56, "SFX Kit"), entry(topSource, 128, 0, "Standard"),
    ])
    let r = resolved(
        PresetResolver().resolve(
            PresetQuery(standard: .gs, cc0: 127, program: 56, isDrumPart: true), in: catalog
        ))
    #expect(r.bank == 128 && r.program == 56 && r.fallbackDetail == nil)
}

@Test func xgSFXApproxMapping() {
    // GM-only stack: (64, 32) and (127, 32) miss, static table maps 32 → 122.
    let catalog = PresetCatalog(entries: [entry(topSource, 0, 122, "Seashore GM")])
    let r = resolved(
        PresetResolver().resolve(
            PresetQuery(standard: .xg, cc0: 64, program: 32), in: catalog
        ))
    #expect(r.bank == 0 && r.program == 122)
    #expect(r.resolvedName == "Seashore GM")
    #expect(r.fallbackDetail?.kind == .approxMapping)
    #expect(r.fallbackDetail?.requestedProgram == 32)
    #expect(r.fallbackDetail?.appliedProgram == 122)
}

@Test func xgSFXDirectAndAlternateHits() {
    let resolver = PresetResolver()
    var catalog = PresetCatalog(entries: [entry(topSource, 64, 33, "Thunder SFX")])
    var r = resolved(
        resolver.resolve(PresetQuery(standard: .xg, cc0: 64, program: 33), in: catalog))
    #expect(r.bank == 64 && r.fallbackDetail == nil && r.resolvedName == "Thunder SFX")
    catalog = PresetCatalog(entries: [entry(topSource, 127, 33, "Thunder Alt")])
    r = resolved(resolver.resolve(PresetQuery(standard: .xg, cc0: 64, program: 33), in: catalog))
    #expect(r.bank == 127 && r.fallbackDetail?.kind == .variationToCapital)
    // Undefined SFX program with no approx entry: exhausted, not piano.
    #expect(
        resolver.resolve(PresetQuery(standard: .xg, cc0: 64, program: 2), in: catalog)
            .resolution == .unresolved(reason: .missingMelodicPreset))
}

@Test func xgDrumChain() {
    let resolver = PresetResolver()
    let catalog = PresetCatalog(entries: [
        entry(topSource, 127, 8, "Room Kit"), entry(topSource, 128, 0, "Standard"),
    ])
    #expect(catalog.isXGArranged)
    var r = resolved(
        resolver.resolve(
            PresetQuery(standard: .xg, cc0: 127, program: 8), in: catalog
        ))
    #expect(r.bank == 127 && r.program == 8 && r.fallbackDetail == nil)
    r = resolved(
        resolver.resolve(
            PresetQuery(standard: .xg, cc0: 127, program: 9), in: catalog
        ))
    #expect(r.bank == 128 && r.program == 0 && r.fallbackDetail?.kind == .kitToStandard)
    // Drum part mode triggers the drum chain without bank bytes.
    r = resolved(
        resolver.resolve(
            PresetQuery(standard: .xg, program: 8, isDrumPart: true), in: catalog
        ))
    #expect(r.bank == 127 && r.program == 8)
}

@Test func xgHipHopNeverSelectsSFXKitCustomCatalog() {
    // XG Hip Hop (MSB 127, program 56) must not fall through to bank 128
    // program 56, which is the SFX kit in GM2/GS space. A custom (non-GeneralUser)
    // catalog holding only that SFX slot plus Standard must resolve to Standard.
    let resolver = PresetResolver()
    let catalog = PresetCatalog(entries: [
        entry(topSource, 128, 56, "SFX Kit"), entry(topSource, 128, 0, "Standard"),
    ])
    var r = resolved(
        resolver.resolve(
            PresetQuery(standard: .xg, cc0: 127, program: 56), in: catalog
        ))
    #expect(r.bank == 128 && r.program == 0 && r.fallbackDetail?.kind == .kitToStandard)
    // Drum-part mode without bank bytes takes the same guard.
    r = resolved(
        resolver.resolve(
            PresetQuery(standard: .xg, program: 56, isDrumPart: true), in: catalog
        ))
    #expect(r.bank == 128 && r.program == 0)
    // A catalog that really carries Hip Hop at (127, 56) still wins directly.
    let hipHopCatalog = PresetCatalog(entries: [
        entry(topSource, 127, 56, "Hip Hop Kit"), entry(topSource, 128, 56, "SFX Kit"),
        entry(topSource, 128, 0, "Standard"),
    ])
    r = resolved(
        resolver.resolve(
            PresetQuery(standard: .xg, cc0: 127, program: 56), in: hipHopCatalog
        ))
    #expect(r.bank == 127 && r.program == 56 && r.fallbackDetail == nil)
}

@Test func xgHipHopGeneralUserFallsToStandard() {
    // Shipped-SoundFont path: GeneralUserMap.kit maps (127, 56) to kit 0
    // (Standard), never to the SFX slot at bank 128 program 56.
    #expect(GeneralUserMap.kit(127, 56) == 0)
    #expect(GeneralUserMap.kit(nil, 56) == 0)
    let gu = { (bank: UInt8, program: UInt8, name: String) in
        PresetEntry(
            source: topSource, bank: bank, program: program, name: name, isGeneralUser: true)
    }
    let catalog = PresetCatalog(entries: [gu(128, 56, "SFX Kit"), gu(128, 0, "Standard Kit")])
    #expect(catalog.generalUserOnly)
    let r = resolved(
        PresetResolver().resolve(
            PresetQuery(standard: .xg, cc0: 127, program: 56), in: catalog
        ))
    #expect(r.bank == 128 && r.program == 0)
}

@Test(arguments: [UInt8(0), 1])
func xgSFXKitTakesItsOwnBankAndName(program: UInt8) {
    let resolver = PresetResolver()
    let query = PresetQuery(standard: .xg, cc0: 126, cc32: 0, program: program)
    // Conventional kits with the same program number must not displace the SFX kit.
    let regular = [
        entry(topSource, 127, program, "XG Standard"),
        entry(topSource, 128, program, "SF2 Standard"),
        entry(topSource, 128, 0, "Default"),
    ]
    let catalog = PresetCatalog(entries: regular + [entry(bottomSource, 126, program, "")])
    let kit = resolved(resolver.resolve(query, in: catalog))
    #expect(kit.source == bottomSource && kit.bank == 126 && kit.program == program)
    #expect(kit.resolvedName == "SFX Kit \(Int(program) + 1)")
    #expect(kit.fallbackDetail == nil)
    #expect(
        resolver.resolve(query, in: PresetCatalog(entries: regular)).resolution
            == .unresolved(reason: .missingDrumPreset))
}

@Test func xgSFXKitDoesNotRequireRegularXGBank() {
    let catalog = PresetCatalog(entries: [entry(topSource, 126, 43, "Latin custom")])
    let kit = resolved(
        PresetResolver().resolve(PresetQuery(standard: .xg, cc0: 126, program: 43), in: catalog))
    #expect(kit.source == topSource && kit.bank == 126 && kit.program == 43)
    #expect(kit.resolvedName == "Latin custom")
}

@Test func xgMelodicArrangedVsCompatible() {
    let resolver = PresetResolver()
    // XG-arranged stack: (CC32, prog) → (0, prog).
    var catalog = PresetCatalog(entries: [
        entry(topSource, 127, 0, "Std1"), entry(topSource, 41, 0, "Dream"),
        entry(topSource, 0, 0, "Piano"),
    ])
    var r = resolved(
        resolver.resolve(
            PresetQuery(standard: .xg, cc0: 0, cc32: 41, program: 0), in: catalog
        ))
    #expect(r.bank == 41 && r.fallbackDetail == nil)
    r = resolved(
        resolver.resolve(
            PresetQuery(standard: .xg, cc0: 0, cc32: 42, program: 0), in: catalog
        ))
    #expect(r.bank == 0 && r.fallbackDetail?.kind == .variationToCapital)
    // GS-compatible stack: exact 0:0:0 resolves cleanly with no fallback; non-zero variations use static table then chain.
    catalog = PresetCatalog(entries: [entry(topSource, 0, 0, "Piano")])
    r = resolved(
        resolver.resolve(
            PresetQuery(standard: .xg, cc0: 0, cc32: 0, program: 0), in: catalog
        ))
    #expect(r.bank == 0 && r.fallbackDetail == nil)
    r = resolved(
        resolver.resolve(
            PresetQuery(standard: .xg, cc0: 0, cc32: 41, program: 0), in: catalog
        ))
    #expect(r.bank == 0 && r.fallbackDetail?.kind == .variationToCapital)
}

@Test func xgMelodicVariationsUseVerifiedBanks() {
    let mappings: [(UInt8, UInt8, UInt8)] = [
        (6, 60, 1), (6, 80, 1), (6, 81, 1), (16, 56, 1),
        (18, 0, 8), (18, 57, 1), (27, 62, 8), (32, 4, 8),
        (32, 5, 8), (32, 16, 8), (32, 19, 8), (32, 21, 8),
        (35, 25, 8), (35, 50, 8), (40, 28, 8), (40, 48, 8),
        (40, 61, 8), (41, 30, 8), (41, 81, 8), (43, 28, 8),
        (64, 27, 12), (64, 98, 1), (64, 117, 8), (66, 80, 8),
        (96, 14, 8), (96, 24, 8), (96, 25, 16), (96, 116, 8),
        (97, 14, 9),
        (8, 40, 8), (12, 5, 8), (14, 102, 2), (32, 17, 8),
        (32, 27, 8), (32, 81, 20), (33, 27, 8), (35, 6, 8),
        (35, 19, 8), (40, 0, 11), (40, 30, 8), (40, 38, 11),
        (40, 63, 8), (40, 98, 11), (41, 48, 12), (48, 5, 8),
        (64, 50, 11), (64, 88, 12), (64, 118, 8), (65, 31, 8),
        (65, 39, 11), (65, 80, 8), (66, 25, 8), (66, 68, 17),
        (67, 5, 8), (69, 5, 8), (69, 98, 11), (70, 4, 8),
        (71, 5, 8), (73, 27, 8), (73, 39, 11), (73, 61, 11),
        (74, 27, 8), (74, 39, 11), (74, 98, 11), (75, 39, 11),
        (78, 80, 8), (79, 80, 13), (86, 81, 8), (96, 26, 8),
        (96, 107, 8), (96, 115, 8), (97, 25, 16),
        (24, 38, 8), (41, 39, 8), (42, 39, 8),
    ]
    let resolver = PresetResolver()
    for (lsb, program, bank) in mappings {
        let query = PresetQuery(standard: .xg, cc0: 0, cc32: lsb, program: program)
        let base = entry(topSource, 0, program, "Capital")
        let variant = entry(topSource, bank, program, "Variation")
        let hit = resolved(resolver.resolve(query, in: PresetCatalog(entries: [base, variant])))
        #expect(hit.bank == bank && hit.program == program)
        #expect(hit.fallbackDetail?.kind == .staticTableRemap)
        let miss = resolved(resolver.resolve(query, in: PresetCatalog(entries: [base])))
        #expect(miss.bank == 0 && miss.fallbackDetail?.kind == .variationToCapital)
    }
}

@Test func xgMelodicRespectsNativeBanksAndAmbiguousVariations() {
    let resolver = PresetResolver()
    let native = PresetCatalog(entries: [
        entry(topSource, 127, 0, "Kit"), entry(topSource, 66, 80, "Native"),
        entry(topSource, 8, 80, "GS"),
    ])
    let query = PresetQuery(standard: .xg, cc0: 0, cc32: 66, program: 80)
    let hit = resolved(resolver.resolve(query, in: native))
    #expect(hit.bank == 66 && hit.fallbackDetail == nil)
    let gs = PresetCatalog(entries: [
        entry(topSource, 0, 38, "Capital"), entry(topSource, 8, 38, "Other"),
    ])
    let bass = PresetQuery(standard: .xg, cc0: 0, cc32: 24, program: 38)
    let remapped = resolved(resolver.resolve(bass, in: gs))
    #expect(remapped.bank == 8 && remapped.fallbackDetail?.kind == .staticTableRemap)
    // Stereo-to-mono substitutions stay unmapped.
    for (lsb, pc): (UInt8, UInt8) in [(3, 48), (3, 49)] {
        #expect(PresetTables.xgToGSBank(xgLSB: lsb, program: pc) == nil)
    }
    #expect(PresetTables.xgToGSBank(xgLSB: 255, program: 0) == nil)
    #expect(PresetTables.xgToGSBank(xgLSB: 66, program: 255) == nil)
}

@Test func xgMelodicNeverHijacksBank64SFXOrGSBanks() {
    let resolver = PresetResolver()
    // kurai.mid ch07 shape: GS-compatible stack [GU (top), Timbres of Heaven XGM (bottom)]
    // where ToH stores XG SFX (CC0=64) in SF2 bank 64 and GS variations in banks 1..40.
    let gsStack = PresetCatalog(entries: [
        entry(topSource, 0, 112, "Tinker Bell"),
        entry(topSource, 8, 80, "Sine Wave"),
        entry(topSource, 0, 80, "Square Lead"),
        entry(bottomSource, 0, 112, "Tinkle Bell"),
        entry(bottomSource, 64, 112, "XG Machine Gun"),
        entry(bottomSource, 64, 33, "XG Thunder"),
    ])
    #expect(!gsStack.isXGArranged)
    #expect(gsStack.isSourceBank64XGSFX(bottomSource))
    // Melodic CC0=0, CC32=64, PC=112 must fall back to capital Tinkle Bell, never Machine Gun.
    var r = resolved(
        resolver.resolve(
            PresetQuery(standard: .xg, cc0: 0, cc32: 64, program: 112), in: gsStack
        ))
    #expect(r.source == topSource && r.bank == 0 && r.program == 112)
    #expect(r.fallbackDetail?.kind == .variationToCapital)
    // Melodic CC0=0, CC32=8, PC=80 on a GS stack must not hit GS bank 8 ("Sine Wave").
    r = resolved(
        resolver.resolve(
            PresetQuery(standard: .xg, cc0: 0, cc32: 8, program: 80), in: gsStack
        ))
    #expect(r.bank == 0 && r.program == 80 && r.fallbackDetail?.kind == .variationToCapital)
    // True XG SFX CC0=64, PC=112 still resolves to ToH's bank 64 "XG Machine Gun".
    r = resolved(
        resolver.resolve(
            PresetQuery(standard: .xg, cc0: 64, cc32: 0, program: 112), in: gsStack
        ))
    #expect(r.source == bottomSource && r.bank == 64 && r.program == 112)
    #expect(r.fallbackDetail == nil)

    // XG-arranged font (bank 127 drums) whose bank 64 holds XG SFX: melodic CC32=64 skips
    // bank 64, while other XG melodic banks (e.g. 41) and CC0=64 SFX still hit directly.
    let xgWithBank64SFX = PresetCatalog(entries: [
        entry(topSource, 127, 0, "Std1"),
        entry(topSource, 41, 0, "Dream"),
        entry(topSource, 0, 0, "Piano"),
        entry(topSource, 0, 112, "Tinkle Bell"),
        entry(topSource, 64, 112, "XG Machine Gun"),
    ])
    #expect(xgWithBank64SFX.isXGArranged)
    #expect(xgWithBank64SFX.isSourceBank64XGSFX(topSource))
    r = resolved(
        resolver.resolve(
            PresetQuery(standard: .xg, cc0: 0, cc32: 64, program: 112), in: xgWithBank64SFX
        ))
    #expect(r.bank == 0 && r.program == 112 && r.fallbackDetail?.kind == .variationToCapital)
    r = resolved(
        resolver.resolve(
            PresetQuery(standard: .xg, cc0: 0, cc32: 41, program: 0), in: xgWithBank64SFX
        ))
    #expect(r.bank == 41 && r.fallbackDetail == nil)

    // XG-arranged font whose bank 64 holds real melodic variations (e.g. Bonang): allowed.
    let xgWithMelodic64 = PresetCatalog(entries: [
        entry(topSource, 127, 0, "Std1"),
        entry(topSource, 64, 112, "Bonang"),
        entry(topSource, 0, 112, "Tinkle Bell"),
    ])
    #expect(!xgWithMelodic64.isSourceBank64XGSFX(topSource))
    r = resolved(
        resolver.resolve(
            PresetQuery(standard: .xg, cc0: 0, cc32: 64, program: 112), in: xgWithMelodic64
        ))
    #expect(r.bank == 64 && r.resolvedName == "Bonang" && r.fallbackDetail == nil)

    // Mixed stack: GS-only top + XG-arranged bottom — top's GS bank 8 is rejected for XG,
    // while bottom's XG bank 41 is accepted.
    let mixed = PresetCatalog(entries: [
        entry(topSource, 8, 80, "Sine Wave"),
        entry(topSource, 0, 80, "Square Lead"),
        entry(bottomSource, 127, 0, "Std1"),
        entry(bottomSource, 41, 0, "Dream"),
        entry(bottomSource, 0, 0, "Piano"),
    ])
    r = resolved(
        resolver.resolve(
            PresetQuery(standard: .xg, cc0: 0, cc32: 8, program: 80), in: mixed
        ))
    #expect(r.source == topSource && r.bank == 0 && r.fallbackDetail?.kind == .variationToCapital)
    r = resolved(
        resolver.resolve(
            PresetQuery(standard: .xg, cc0: 0, cc32: 41, program: 0), in: mixed
        ))
    #expect(r.source == bottomSource && r.bank == 41 && r.fallbackDetail == nil)
}

@Test func gm2BankChains() {
    let resolver = PresetResolver()
    let catalog = PresetCatalog(entries: [
        entry(topSource, 2, 0, "Var2"), entry(topSource, 0, 0, "Piano"),
        entry(topSource, 128, 0, "Standard"),
    ])
    var r = resolved(
        resolver.resolve(
            PresetQuery(standard: .gm2, cc0: 121, cc32: 2, program: 0), in: catalog
        ))
    #expect(r.bank == 2 && r.fallbackDetail == nil)
    r = resolved(
        resolver.resolve(
            PresetQuery(standard: .gm2, cc0: 121, cc32: 3, program: 0), in: catalog
        ))
    #expect(r.bank == 0 && r.fallbackDetail?.kind == .variationToCapital)
    r = resolved(
        resolver.resolve(
            PresetQuery(standard: .gm2, cc0: 120, program: 5), in: catalog
        ))
    #expect(r.bank == 128 && r.program == 0 && r.fallbackDetail?.kind == .kitToStandard)
    // CC0 outside 120/121: GM1-equivalent, bank ignored.
    r = resolved(
        resolver.resolve(
            PresetQuery(standard: .gm2, cc0: 7, program: 0), in: catalog
        ))
    #expect(r.bank == 0 && r.fallbackDetail?.kind == .bankIgnored)
}

@Test func resolvedNameFallbackChain() {
    let resolver = PresetResolver()
    // SoundFont name wins.
    var catalog = PresetCatalog(entries: [entry(topSource, 0, 40, "My Violin")])
    #expect(
        resolved(resolver.resolve(PresetQuery(standard: .gm1, program: 40), in: catalog))
            .resolvedName == "My Violin")
    // Empty SoundFont name → standard table name.
    catalog = PresetCatalog(entries: [entry(topSource, 0, 40, "")])
    #expect(
        resolved(resolver.resolve(PresetQuery(standard: .gm1, program: 40), in: catalog))
            .resolvedName == "Violin")
    // XG SFX bank → SFX table name.
    catalog = PresetCatalog(entries: [entry(topSource, 64, 33, "")])
    #expect(
        resolved(resolver.resolve(PresetQuery(standard: .xg, cc0: 64, program: 33), in: catalog))
            .resolvedName == "Thunder")
    // Undefined SFX voice → Program XXX.
    catalog = PresetCatalog(entries: [entry(topSource, 64, 2, "")])
    #expect(
        resolved(resolver.resolve(PresetQuery(standard: .xg, cc0: 64, program: 2), in: catalog))
            .resolvedName == "Program 2")
    // GS drum kit → kit table name.
    catalog = PresetCatalog(entries: [entry(topSource, 128, 0, "")])
    #expect(
        resolved(
            resolver.resolve(PresetQuery(standard: .gs, program: 0, isDrumPart: true), in: catalog)
        )
        .resolvedName == "Standard 1")
    // GM drums have no kit table → Program XXX.
    #expect(
        resolved(
            resolver.resolve(PresetQuery(standard: .gm1, program: 0, isDrumPart: true), in: catalog)
        )
        .resolvedName == "Program 0")
    // MT-32 timbre name.
    catalog = PresetCatalog(entries: [entry(topSource, 0, 41, "")])
    #expect(
        resolved(resolver.resolve(PresetQuery(standard: .mt32, program: 41), in: catalog))
            .resolvedName == "Ice Rain")
}

@Test func staticTablesSanity() {
    #expect(PresetTables.gmNames.count == 128)
    #expect(PresetTables.mt32Names.count == 128)
    #expect(PresetTables.gmName(program: 0) == "Acoustic Grand Piano")
    #expect(PresetTables.gmName(program: 56) == "Trumpet")
    #expect(PresetTables.gmName(program: 127) == "Gunshot")
    #expect(PresetTables.mt32Name(program: 0) == "Acou Piano 1")
    #expect(PresetTables.mt32Name(program: 127) == "Jungle Tune")
    #expect(PresetTables.xgSFXName(program: 33) == "Thunder")
    #expect(PresetTables.xgSFXName(program: 66) == "Door Slam")
    #expect(PresetTables.xgSFXName(program: 2) == nil)
    #expect(PresetTables.xgKitName(msb: 127, lsb: 0, program: 8) == "Room Kit")
    #expect(PresetTables.xgKitName(msb: 126, lsb: 0, program: 0) == "SFX Kit 1")
    #expect(PresetTables.xgKitName(msb: 127, lsb: 0, program: 2) == nil)
    #expect(PresetTables.gsKitName(program: 16) == "Power")
    #expect(PresetTables.gsKitName(program: 48) == "Orchestra")
    #expect(PresetTables.gsKitName(program: 56) == "SFX")
    #expect(PresetTables.gsKitName(program: 2) == "Standard 3")
    #expect(PresetTables.xgToGSBank(xgLSB: 0, program: 5) == 0)
    #expect(PresetTables.xgToGSBank(xgLSB: 41, program: 5) == nil)
    #expect(PresetTables.xgSFXToGMProgram(sfxProgram: 32) == 122)
    #expect(PresetTables.xgSFXToGMProgram(sfxProgram: 33) == 116)
    #expect(PresetTables.xgSFXToGMProgram(sfxProgram: 2) == nil)
}

@Test func generalUserCMAndGM2AreMelodicOnly() {
    let entries = [(0, 43), (8, 25), (8, 31), (1, 31), (128, 56), (120, 12)].map {
        PresetEntry(source: topSource, bank: UInt8($0.0), program: UInt8($0.1), name: "", isGeneralUser: true)
    }
    let gu = PresetCatalog(entries: entries)
    let mixed = PresetCatalog(entries: entries + [entry(bottomSource, 0, 0, "Piano")])
    let bass = PresetQuery(standard: .gs, cc0: 127, program: 56)
    let guitar = PresetQuery(standard: .gs, cc0: 126, program: 12)
    let feedback = PresetQuery(standard: .gm2, cc0: 121, cc32: 1, program: 31)
    let resolver = PresetResolver()
    let b = resolver.select(bass, in: gu)
    #expect(!b.isDrum && b.bank == 0 && b.program == 43 && b.fallbackKind == .staticTableRemap)
    #expect(b.requestedCC0 == 127 && b.requestedProgram == 56)
    let g = resolver.select(guitar, in: gu)
    #expect(!g.isDrum && g.bank == 8 && g.program == 25)
    #expect(resolver.select(feedback, in: gu).bank == 8)
    #expect(resolver.select(feedback, in: mixed).bank == 8)
    #expect(resolver.select(feedback, in: mixed).source == topSource)
    let bMixed = resolver.select(bass, in: mixed)
    #expect(!bMixed.isDrum && bMixed.bank == 0 && bMixed.program == 43 && bMixed.source == topSource)
    #expect(bMixed.fallbackKind == .staticTableRemap)
    let kit = PresetQuery(standard: .gs, cc0: 127, program: 56, isDrumPart: true)
    #expect(resolver.select(kit, in: gu).bank == 128)
    let missing = PresetCatalog(entries: [entries.last!])
    #expect(resolver.select(guitar, in: missing).unresolved == .missingMelodicPreset)
}

@Test func generalUserDrumCoverageMatchesMUKeyRanges() {
    let notes = GeneralUserMap.notes
    for kit in [0, 1, 8, 16, 24, 25, 27, 32, 40, 48] {
        let base = kit * 128
        #expect(notes[base + 13] == 86 && notes[base + 14] == 87)
        // Electro and Analog use Filter Snap, not Castanets.
        #expect(notes[base + 30] == (kit == 24 || kit == 25 ? 27 : 85))
        for key in 25...28 { #expect((27...87).contains(notes[base + key])) }
        for key in 85...87 { #expect(notes[base + key] == GeneralUserMap.drop) }
    }
    for (kit, ranges) in [(128, [28...29, 36...41, 52...52, 68...74, 84...91]),
        (129, [36...44, 52...65, 68...73, 84...88])]
    {
        for key in 0..<128 {
            let defined = ranges.contains { $0.contains(key) }
            #expect((notes[kit * 128 + key] != GeneralUserMap.drop) == defined)
        }
    }
}

@Test func generalUserDecisions() {
    let voices = GeneralUserMap.voices.compactMap { $0 }
    #expect(voices.count == 506)
    let catalog = PresetCatalog(
        entries: voices.map {
            PresetEntry(
                source: topSource, bank: $0.bank, program: $0.program, name: "", isGeneralUser: true
            )
        })
    func check(_ lsb: UInt8, _ pc: UInt8, _ bank: UInt8, _ target: UInt8) -> Bool {
        let hit = PresetResolver().select(
            PresetQuery(standard: .xg, cc0: 0, cc32: lsb, program: pc), in: catalog)
        return hit.bank == bank && hit.program == target && hit.unresolved == nil
    }
    #expect(check(6, 80, 1, 80))
    #expect(check(6, 81, 1, 81))
    #expect(check(40, 48, 8, 48))
    #expect(check(40, 0, 11, 0))
    #expect(check(64, 50, 11, 50))
    #expect(check(64, 88, 12, 88))
    #expect(check(69, 98, 11, 98))
    #expect(check(40, 98, 11, 98))
    #expect(check(8, 40, 0, 40))
    #expect(check(18, 0, 0, 0))
    #expect(check(8, 48, 0, 49))
}

// Check actual key ranges, not just the names of the bundled presets.
@Test func generalUserExtendedBankRequiresVerifiedCatalog() {
    let special = PresetEntry(source: topSource, bank: 129, program: 5, name: "Vein +", isGeneralUser: true)
    let kit = PresetEntry(source: topSource, bank: 129, program: 120, name: "SFX", isGeneralUser: true)
    let base = PresetEntry(source: topSource, bank: 0, program: 48, name: "Strings", isGeneralUser: true)
    let full = PresetCatalog(entries: [special, kit, base])
    let resolver = PresetResolver()
    let voice = PresetQuery(standard: .xg, cc0: 48, cc32: 72, program: 8)
    #expect(resolver.select(voice, in: full).bank == 129)
    #expect(resolver.select(voice, in: PresetCatalog(entries: [base])).bank == 0)
    let mixed = PresetCatalog(entries: [special, entry(bottomSource, 0, 8, "Custom")])
    #expect(resolver.select(voice, in: mixed).bank != 129)
    let sfx = PresetQuery(standard: .xg, cc0: 126, program: 1, isDrumPart: true)
    #expect(resolver.select(sfx, in: full).program == 120)
    #expect(resolver.select(sfx, in: full).isDrum)
    #expect(resolver.select(.init(standard: .gs, cc0: 48, cc32: 72, program: 8), in: full).bank != 129)
}

@Test func generalUserCoverage() throws {
    let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Vendor/SoundFonts/GeneralUser-GS.sf2")
    let data = try Data(contentsOf: url, options: .mappedIfSafe)
    let start = try #require(data.range(of: Data("pdta".utf8))).upperBound
    func word(_ i: Int) -> Int { Int(data[i]) + Int(data[i + 1]) * 256 }
    func chunk(_ name: String) throws -> Int {
        let range = try #require(data.range(of: Data(name.utf8), in: start..<data.count))
        return range.upperBound + 4
    }
    func rows(_ start: Int, _ stride: Int) -> Range<Int> {
        0..<((word(start - 4) + word(start - 2) * 65536) / stride - 1)
    }
    func zones(
        _ bag: Int, _ gen: Int, _ index: Int, _ stride: Int, _ op: Int,
        _ visit: (Int, ClosedRange<Int>) -> Void
    ) {
        var global = 0...127
        for zone in word(index)..<word(index + stride) {
            var keys = global
            var id: Int?
            for g in word(bag + zone * 4)..<word(bag + zone * 4 + 4) {
                let i = gen + g * 4
                if word(i) == 43 { keys = Int(data[i + 2])...Int(data[i + 3]) }
                if word(i) == op { id = word(i + 2) }
            }
            if let id { visit(id, keys) } else { global = keys }
        }
    }
    let inst = try chunk("inst")
    let ibag = try chunk("ibag")
    let igen = try chunk("igen")
    let samples = rows(try chunk("shdr"), 46)
    var instruments = [Set<Int>](repeating: [], count: rows(inst, 22).count)
    for i in instruments.indices {
        zones(ibag, igen, inst + i * 22 + 20, 22, 53) { id, keys in
            if samples.contains(id) { instruments[i].formUnion(keys) }
        }
    }
    let ph = try chunk("phdr")
    let pb = try chunk("pbag")
    let pg = try chunk("pgen")
    var presets: [Int: Set<Int>] = [:]
    for i in rows(ph, 38) {
        let row = ph + i * 38 + 20
        let address = word(row + 2) * 128 + word(row)
        zones(pb, pg, row + 4, 38, 41) { id, keys in
            presets[address, default: []].formUnion(instruments[id].intersection(keys))
        }
    }
    #expect(presets.count == 287)
    var melodies = GeneralUserMap.voices.compactMap { $0 }
    for pc in UInt8(0)...127 {
        for bank: UInt8 in [126, 127] { melodies.append(GeneralUserMap.cm(bank, pc)) }
        for lsb in UInt8(0)...127 {
            if let bank = GeneralUserMap.gm2Bank(lsb, pc) { melodies.append(.init(bank, pc)) }
            for msb: UInt8 in [0, 48, 64] {
                if let target = GeneralUserMap.extraXG(msb, lsb, pc) { melodies.append(target) }
            }
        }
    }
    for voice in melodies {
        #expect(voice.bank < 120)
        #expect(presets[Int(voice.bank) * 128 + Int(voice.program)]?.isEmpty == false)
    }
    for kit in [0, 1, 8, 16, 24, 25, 27, 32, 40, 48, 128, 129] {
        let keys = try #require(presets[128 * 128 + Int(GeneralUserMap.preset(kit))])
        for note in 0..<128 {
            let target = GeneralUserMap.notes[kit * 128 + note]
            if target != GeneralUserMap.drop && (kit >= 128 || Int(target) != note) {
                #expect(keys.contains(Int(target)))
            }
        }
    }
}

@Test func gsMelodicNeverHitsBank120DrumKit() {
    let resolver = PresetResolver()
    let drumBank120 = PresetCatalog(entries: [
        entry(topSource, 0, 0, "Piano"),
        entry(topSource, 0, 1, "Bright Piano"),
        entry(topSource, 120, 0, "Standard 1 Kit"),
        entry(topSource, 120, 1, "Standard 2 Kit"),
        entry(topSource, 120, 127, "CM-64/32L Kit"),
    ])
    #expect(drumBank120.isSourceBank120Drum(topSource))
    for cc0: UInt8 in [120, 121, 125, 127] {
        let sel = resolver.select(
            PresetQuery(standard: .gs, cc0: cc0, program: 0), in: drumBank120)
        #expect(!sel.isDrum && sel.bank == 0 && sel.program == 0)
    }
    let gm2 = resolver.select(
        PresetQuery(standard: .gm2, cc0: 121, cc32: 120, program: 0), in: drumBank120)
    #expect(!gm2.isDrum && gm2.bank == 0 && gm2.program == 0)

    let melodicBank120 = PresetCatalog(entries: [
        entry(topSource, 0, 0, "Piano"),
        entry(topSource, 120, 0, "Synth Pad"),
    ])
    #expect(!melodicBank120.isSourceBank120Drum(topSource))
}

@Test func xgFallbackKindIsHonest() {
    func gu(_ bank: UInt8, _ program: UInt8, _ name: String) -> PresetEntry {
        PresetEntry(source: topSource, bank: bank, program: program, name: name, isGeneralUser: true)
    }
    let catalog = PresetCatalog(entries: [
        gu(0, 0, "Acoustic Grand Piano"),
        gu(0, 4, "Electric Piano 1"),
        gu(8, 4, "Detuned EP 1"),
        gu(0, 123, "Bird Tweet"),
    ])
    let resolver = PresetResolver()
    let exact = resolver.select(
        PresetQuery(standard: .xg, cc0: 0, cc32: 0, program: 0), in: catalog)
    #expect(exact.bank == 0 && exact.program == 0 && exact.fallbackKind == nil)

    let ksp = resolver.select(
        PresetQuery(standard: .xg, cc0: 0, cc32: 1, program: 0), in: catalog)
    #expect(ksp.bank == 0 && ksp.program == 0 && ksp.fallbackKind == .variationToCapital)

    let mapped = resolver.select(
        PresetQuery(standard: .xg, cc0: 0, cc32: 32, program: 4), in: catalog)
    #expect(mapped.bank == 8 && mapped.program == 4 && mapped.fallbackKind == .staticTableRemap)

    let extra = resolver.select(
        PresetQuery(standard: .xg, cc0: 64, cc32: 0, program: 51), in: catalog)
    #expect(extra.bank == 0 && extra.program == 123 && extra.fallbackKind == .approxMapping)

    let unmappedMSB = resolver.select(
        PresetQuery(standard: .xg, cc0: 10, cc32: 0, program: 0), in: catalog)
    #expect(unmappedMSB.bank == 0 && unmappedMSB.program == 0)
    #expect(unmappedMSB.fallbackKind == .variationToCapital)
}

@Test func gm2BankCoversAll8NewBank8Variations() {
    let programs: [UInt8] = [4, 5, 16, 17, 26, 39, 62, 63]
    var entries: [PresetEntry] = []
    for pc in programs {
        entries.append(PresetEntry(source: topSource, bank: 0, program: pc, name: "Cap", isGeneralUser: true))
        entries.append(PresetEntry(source: topSource, bank: 8, program: pc, name: "Var", isGeneralUser: true))
    }
    let catalog = PresetCatalog(entries: entries)
    let resolver = PresetResolver()
    for pc in programs {
        let sel = resolver.select(
            PresetQuery(standard: .gm2, cc0: 121, cc32: 1, program: pc), in: catalog)
        #expect(sel.bank == 8 && sel.program == pc && sel.fallbackKind == .staticTableRemap)
    }
}

@Test func gsKitNamesIncludeStandard3DanceAndCM64() {
    #expect(PresetTables.gsKitName(program: 2) == "Standard 3")
    #expect(PresetTables.gsKitName(program: 26) == "Dance")
    #expect(PresetTables.gsKitName(program: 127) == "CM-64/32L")
}

@Test func mixedStackCustomPianoPreservesGUOnOtherChannels() {
    let custom = PresetSourceID(rawValue: 1)
    let gu = PresetSourceID(rawValue: 2)
    let catalog = PresetCatalog(entries: [
        entry(custom, 0, 0, "Custom Grand"),
        PresetEntry(source: gu, bank: 0, program: 0, name: "GU Grand", isGeneralUser: true),
        PresetEntry(source: gu, bank: 11, program: 0, name: "GU Bright", isGeneralUser: true),
        PresetEntry(source: gu, bank: 0, program: 43, name: "Double Bass", isGeneralUser: true),
        PresetEntry(source: gu, bank: 8, program: 4, name: "Detuned EP 1", isGeneralUser: true),
        PresetEntry(source: gu, bank: 0, program: 4, name: "EP 1", isGeneralUser: true),
    ])
    #expect(!catalog.generalUserOnly)
    #expect(catalog.hasGeneralUserSource)
    #expect(!catalog.hasNonGUXGSource)
    #expect(catalog.isSourceGeneralUser(gu))
    #expect(!catalog.isSourceGeneralUser(custom))

    let resolver = PresetResolver()
    let piano = resolver.select(
        PresetQuery(standard: .xg, cc0: 0, cc32: 0, program: 0), in: catalog)
    #expect(piano.source == custom && piano.bank == 0 && piano.program == 0)
    #expect(piano.fallbackKind == nil)

    let bright = resolver.select(
        PresetQuery(standard: .xg, cc0: 0, cc32: 40, program: 0), in: catalog)
    #expect(bright.source == gu && bright.bank == 11 && bright.program == 0)
    #expect(bright.fallbackKind == .staticTableRemap)

    let bass = resolver.select(
        PresetQuery(standard: .gs, cc0: 127, program: 56), in: catalog)
    #expect(bass.source == gu && bass.bank == 0 && bass.program == 43)
    #expect(bass.fallbackKind == .staticTableRemap)

    let gm2EP = resolver.select(
        PresetQuery(standard: .gm2, cc0: 121, cc32: 1, program: 4), in: catalog)
    #expect(gm2EP.source == gu && gm2EP.bank == 8 && gm2EP.program == 4)
    #expect(gm2EP.fallbackKind == .staticTableRemap)

    // GS CM-64 126:4 maps to (0, 0) Grand Piano. CustomPiano(0:0) wins with
    // .variationToCapital instead of falling through to GU (0:4) Electric Piano.
    let cmPiano = resolver.select(
        PresetQuery(standard: .gs, cc0: 126, program: 4), in: catalog)
    #expect(cmPiano.source == custom && cmPiano.bank == 0 && cmPiano.program == 0)
    #expect(cmPiano.fallbackKind == .variationToCapital)
}

@Test func mixedStackNonGUXGFontDisablesGUXGRemap() {
    let xgFont = PresetSourceID(rawValue: 1)
    let gu = PresetSourceID(rawValue: 2)
    let catalog = PresetCatalog(entries: [
        entry(xgFont, 127, 0, "XG Standard Kit"),
        entry(xgFont, 0, 0, "XG Grand"),
        entry(xgFont, 64, 33, "XG Thunder"),
        PresetEntry(source: gu, bank: 11, program: 0, name: "GU Bright", isGeneralUser: true),
        PresetEntry(source: gu, bank: 0, program: 0, name: "GU Grand", isGeneralUser: true),
        PresetEntry(source: gu, bank: 128, program: 0, name: "GU Standard", isGeneralUser: true),
        PresetEntry(source: gu, bank: 128, program: 8, name: "GU Room", isGeneralUser: true),
    ])
    #expect(catalog.hasGeneralUserSource)
    #expect(catalog.hasNonGUXGSource)

    let resolver = PresetResolver()
    let melodic = resolver.select(
        PresetQuery(standard: .xg, cc0: 0, cc32: 40, program: 0), in: catalog)
    #expect(melodic.source == xgFont && melodic.bank == 0 && melodic.program == 0)
    #expect(melodic.fallbackKind == .variationToCapital)

    let drum = resolver.select(
        PresetQuery(standard: .xg, cc0: 127, program: 0), in: catalog)
    #expect(drum.source == xgFont && drum.bank == 127 && drum.program == 0)
    #expect(drum.fallbackKind == nil)

    let sfx = resolver.select(
        PresetQuery(standard: .xg, cc0: 64, cc32: 0, program: 33), in: catalog)
    #expect(sfx.source == xgFont && sfx.bank == 64 && sfx.program == 33)
    #expect(sfx.fallbackKind == nil)
}

@Test func mixedStackKeepsVirtualRecipesPureGUOnly() {
    let dls = PresetSourceID(rawValue: 1)
    let gu = PresetSourceID(rawValue: 2)
    var recipeEntry = PresetEntry(
        source: gu, bank: 130, program: 1, name: "GU Recipe", isGeneralUser: true)
    recipeEntry.recipeAddress = PresetCatalog.recipeAddress(
        PresetQuery(standard: .xg, cc0: 64, program: 0), drum: false)
    let catalog = PresetCatalog(entries: [entry(dls, 0, 0, "Embedded Piano"), recipeEntry])
    #expect(!catalog.generalUserOnly)
    #expect(catalog.hasGeneralUserSource)
    #expect(
        catalog.recipe(PresetQuery(standard: .xg, cc0: 64, program: 0), drum: false) == nil)
}

@Test func generalUserDrumKeyIsPerSourceInMixedStack() {
    let custom = PresetSourceID(rawValue: 1)
    let gu = PresetSourceID(rawValue: 2)
    let caps: BackendCapabilities = [.presetSelection]

    let customPianoStack = PresetCatalog(entries: [
        entry(custom, 0, 0, "Custom Piano"),
        PresetEntry(source: gu, bank: 128, program: 0, name: "GU Standard", isGeneralUser: true),
    ])
    var engineA = CompatEngine(profiles: [
        (standard: .xg, caps: caps, catalogs: [.xg: customPianoStack])
    ])
    var output = CompatOutput()
    engineA.process(
        .voice(.init(tick: 0, kind: .programChange, channel: 9, port: 0, data1: 0, data2: 0,
                     payload: .inlineValue(value: 0, length: 0))),
        into: &output)
    #expect(engineA.generalUserDrumKey(port: 0, channel: 9, note: 13) == 86)

    let customDrumStack = PresetCatalog(entries: [
        entry(custom, 128, 0, "Custom Drum"),
        PresetEntry(source: gu, bank: 128, program: 0, name: "GU Standard", isGeneralUser: true),
    ])
    var engineB = CompatEngine(profiles: [
        (standard: .xg, caps: caps, catalogs: [.xg: customDrumStack])
    ])
    engineB.process(
        .voice(.init(tick: 0, kind: .programChange, channel: 9, port: 0, data1: 0, data2: 0,
                     payload: .inlineValue(value: 0, length: 0))),
        into: &output)
    #expect(engineB.generalUserDrumKey(port: 0, channel: 9, note: 13) == nil)
}

@Test func xgDanceKitMapsToGeneralUserDanceAndSymphonyStaysStandard() {
    let custom = PresetSourceID(rawValue: 1)
    let gu = PresetSourceID(rawValue: 2)
    let resolver = PresetResolver()
    func guEntry(_ bank: UInt8, _ program: UInt8, _ name: String) -> PresetEntry {
        PresetEntry(source: gu, bank: bank, program: program, name: name, isGeneralUser: true)
    }

    let pureGU = PresetCatalog(entries: [
        guEntry(128, 0, "Standard 1"),
        guEntry(128, 26, "Dance"),
        guEntry(128, 48, "Orchestra"),
    ])
    let dance = PresetQuery(standard: .xg, cc0: 127, program: 27, isDrumPart: true)
    let symphony = PresetQuery(standard: .xg, cc0: 127, program: 48, isDrumPart: true)

    let guDance = resolver.select(dance, in: pureGU)
    #expect(guDance.isDrum && guDance.bank == 128 && guDance.program == 26)
    #expect(guDance.fallbackKind == .staticTableRemap)

    let guSymphony = resolver.select(symphony, in: pureGU)
    #expect(guSymphony.isDrum && guSymphony.bank == 128 && guSymphony.program == 0)
    #expect(guSymphony.fallbackKind == .staticTableRemap)

    let mixed = PresetCatalog(entries: [
        entry(custom, 0, 0, "Custom Piano"),
        guEntry(128, 0, "Standard 1"),
        guEntry(128, 26, "Dance"),
        guEntry(128, 48, "Orchestra"),
    ])
    let mixedDance = resolver.select(dance, in: mixed)
    #expect(mixedDance.isDrum && mixedDance.source == gu && mixedDance.bank == 128 && mixedDance.program == 26)

    let nonGU = PresetCatalog(entries: [
        entry(custom, 128, 0, "Standard 1"),
        entry(custom, 128, 26, "Dance"),
        entry(custom, 128, 48, "Orchestra"),
    ])
    let offDance = resolver.select(dance, in: nonGU)
    #expect(offDance.isDrum && offDance.bank == 128 && offDance.program == 0)
    #expect(offDance.fallbackKind == .kitToStandard)

    #expect(GeneralUserMap.kit(127, 27) == 27)
    #expect(GeneralUserMap.preset(27) == 26)
    for key in 85...87 {
        #expect(GeneralUserMap.notes[27 * 128 + key] == GeneralUserMap.drop)
    }
}
