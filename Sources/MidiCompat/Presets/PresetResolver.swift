// SPDX-License-Identifier: GPL-3.0-or-later
// multi-standard preset resolution (ENGINE_SPEC §5.4 items 2-4).
// split into RT-safe `select` (scalars only, zero-alloc) and control-side
// `resolve` (names + diagnostics, may allocate).

import MidiEngineCore

/// One voice-selection request: a Program Change plus the bank state in force.
public struct PresetQuery: Sendable, Equatable {
    /// Locked standard of the destination port (§5.1).
    public var standard: MIDIStandard
    /// Last Bank Select MSB (CC0) on the channel, nil = none received.
    public var cc0: UInt8?
    /// Last Bank Select LSB (CC32) on the channel, nil = none received.
    public var cc32: UInt8?
    /// Program Change number (`0...127`).
    public var program: UInt8
    /// True when the destination part is a drum part (channel 10 default or
    /// Part Mode SysEx; determined by the caller).
    public var isDrumPart: Bool

    public init(
        standard: MIDIStandard,
        cc0: UInt8? = nil,
        cc32: UInt8? = nil,
        program: UInt8,
        isDrumPart: Bool = false
    ) {
        self.standard = standard
        self.cc0 = cc0
        self.cc32 = cc32
        self.program = program
        self.isDrumPart = isDrumPart
    }
}

/// Why resolution failed. The caller records the matching `DiagnosticCode`
/// with source location; the resolver itself stays location-free.
public enum MissingPresetReason: String, Sendable, Equatable {
    case missingDrumPreset
    case missingMelodicPreset

    public var code: DiagnosticCode {
        switch self {
        case .missingDrumPreset: .missingDrumPreset
        case .missingMelodicPreset: .missingMelodicPreset
        }
    }
}

/// Structured fallback trace for the UI float bar. The UI formats display
/// strings (including localization) from the structured pairs on demand.
public struct PresetFallbackInfo: Sendable, Equatable {
    public enum Kind: String, Sendable, Equatable {
        /// GS/XG/GM2 variation bank fell back toward the capital tone.
        case variationToCapital
        /// Static XG→GS variation table produced the bank.
        case staticTableRemap
        /// XG SFX voice approximated by a GM program.
        case approxMapping
        /// Drum kit fell back to the Standard kit.
        case kitToStandard
        /// Bank bytes ignored (GM1/MT-32/GM2-outside-120/121 rule).
        case bankIgnored
    }

    public var kind: Kind
    public var requestedCC0: UInt8?
    public var requestedCC32: UInt8?
    public var requestedProgram: UInt8
    public var appliedBank: UInt8
    public var appliedProgram: UInt8

    public init(
        kind: Kind,
        requestedCC0: UInt8?,
        requestedCC32: UInt8?,
        requestedProgram: UInt8,
        appliedBank: UInt8,
        appliedProgram: UInt8
    ) {
        self.kind = kind
        self.requestedCC0 = requestedCC0
        self.requestedCC32 = requestedCC32
        self.requestedProgram = requestedProgram
        self.appliedBank = appliedBank
        self.appliedProgram = appliedProgram
    }
}

/// A successfully resolved voice selection (SoundFont bank space).
public struct ResolvedPreset: Sendable, Equatable {
    /// Winning stack layer (maps to the backend's `sfont_id`).
    public var source: PresetSourceID
    public var bank: UInt8
    public var program: UInt8
    /// SoundFont preset name → standard table name → `Program XXX`.
    public var resolvedName: String
    /// Set when the applied selection differs from the file's request.
    public var fallbackDetail: PresetFallbackInfo?

    public init(
        source: PresetSourceID,
        bank: UInt8,
        program: UInt8,
        resolvedName: String,
        fallbackDetail: PresetFallbackInfo? = nil
    ) {
        self.source = source
        self.bank = bank
        self.program = program
        self.resolvedName = resolvedName
        self.fallbackDetail = fallbackDetail
    }
}

public enum PresetResolution: Sendable, Equatable {
    case resolved(ResolvedPreset)
    /// All candidates exhausted: the caller must suppress new Note Ons on the
    /// channel (§5.4 item 4). Never falls back to `(0, 0)` piano for drums.
    case unresolved(reason: MissingPresetReason)
}

public struct PresetAnswer: Sendable, Equatable {
    public var resolution: PresetResolution
    /// GS Map Select note (§5.4); the caller records it with source location.
    public var diagnostic: Diagnostic?

    public init(resolution: PresetResolution, diagnostic: Diagnostic? = nil) {
        self.resolution = resolution
        self.diagnostic = diagnostic
    }
}

/// RT-safe selection: scalars only (the `name` copies a stored reference).
/// `source`/`bank`/`program`/`name` are valid only when `unresolved == nil`.
public struct PresetSelection: Sendable, Equatable {
    public var source: PresetSourceID
    public var bank: UInt8
    public var program: UInt8
    public var name: String
    public var unresolved: MissingPresetReason?
    public var fallbackKind: PresetFallbackInfo.Kind?
    public var requestedCC0: UInt8?
    public var requestedCC32: UInt8?
    public var requestedProgram: UInt8
    public var isDrum: Bool

    public init(
        source: PresetSourceID,
        bank: UInt8,
        program: UInt8,
        name: String,
        unresolved: MissingPresetReason?,
        fallbackKind: PresetFallbackInfo.Kind?,
        requestedCC0: UInt8?,
        requestedCC32: UInt8?,
        requestedProgram: UInt8,
        isDrum: Bool
    ) {
        self.source = source
        self.bank = bank
        self.program = program
        self.name = name
        self.unresolved = unresolved
        self.fallbackKind = fallbackKind
        self.requestedCC0 = requestedCC0
        self.requestedCC32 = requestedCC32
        self.requestedProgram = requestedProgram
        self.isDrum = isDrum
    }
}

/// Resolves bank/program selections through a profile's SoundFont stack.
///
/// Two entry points: `select` is allocation-free (fixed candidate slots, no
/// strings built) for the render loop; `resolve` adds display names and the
/// Map Select diagnostic for control-side use. `select` is the single source
/// of chain truth; `resolve` describes its result.
public struct PresetResolver: Sendable {
    public init() {}

    /// RT-safe selection (§5.4 items 2-4): zero heap allocation.
    ///
    /// First call must happen control-side: it lazily initializes the static
    /// remap tables. `CompatEngine.init` warms them via `PresetTables.warm()`.
    public func select(_ query: PresetQuery, in catalog: PresetCatalog) -> PresetSelection {
        let program = query.program & 0x7F
        let drum = isDrumQuery(query)
        if catalog.hasGeneralUserSource, query.standard == .gs, !drum,
           let msb = query.cc0, msb < 126, program >= 120 {
            if let exact = lookupMelodic(bank: msb, program: program, in: catalog) {
                return selected(exact, bank: msb, program: program, query: query,
                                program: program, isDrum: false, kind: nil)
            }
            if let family = GeneralUserMap.gsFamily(msb, program),
               let hit = lookupMelodic(bank: family.bank, program: family.program, in: catalog),
               catalog.isSourceGeneralUser(hit.source) {
                return selected(hit, bank: family.bank, program: family.program, query: query,
                                program: program, isDrum: false, kind: .staticTableRemap)
            }
        }
        if let recipe = catalog.recipe(query, drum: drum) {
            return selected(PresetHit(source: recipe.source, name: recipe.name),
                            bank: recipe.bank, program: recipe.program, query: query,
                            program: program, isDrum: drum, kind: .staticTableRemap)
        }
        if catalog.generalUserOnly, let pc = GeneralUserMap.extendedProgram(query, drum: drum),
            let hit = catalog.lookup(bank: 129, program: pc)
        {
            return selected(hit, bank: 129, program: pc, query: query, program: program,
                            isDrum: drum, kind: .staticTableRemap)
        }
        if drum {
            return selectDrum(query, program: program, catalog: catalog)
        }
        switch query.standard {
        case .gm1, .mt32:
            // MT-32 reaches the catalog path only after the caller pre-maps
            // timbres to GM (§5.6); bank bytes are meaningless here, same as GM1.
            var candidates = Candidates()
            candidates.append(bank: 0, program: program, kind: ignoredBankKind(query))
            return selectChain(
                candidates, query: query, program: program, isDrum: false,
                catalog: catalog, missReason: .missingMelodicPreset
            )
        case .gm2:
            if query.cc0 == 121 {
                let lsb = query.cc32 ?? 0
                if lsb != 120,
                    let exact = lookupMelodic(bank: lsb, program: program, in: catalog),
                    !catalog.isSourceGeneralUser(exact.source)
                {
                    return selected(
                        exact, bank: lsb, program: program, query: query,
                        program: program, isDrum: false, kind: nil
                    )
                }
                if catalog.hasGeneralUserSource,
                    let bank = GeneralUserMap.gm2Bank(lsb, program),
                    let hit = lookupMelodic(bank: bank, program: program, in: catalog),
                    catalog.isSourceGeneralUser(hit.source)
                {
                    return selected(
                        hit, bank: bank, program: program, query: query,
                        program: program, isDrum: false, kind: .staticTableRemap
                    )
                }
                var candidates = Candidates()
                if lsb != 120 {
                    candidates.append(bank: lsb, program: program, kind: nil)
                }
                candidates.append(
                    bank: 0, program: program, kind: lsb == 0 ? nil : .variationToCapital
                )
                return selectChain(
                    candidates, query: query, program: program, isDrum: false,
                    catalog: catalog, missReason: .missingMelodicPreset
                )
            }
            // CC0 outside 120/121 carries no GM2 meaning: GM1-equivalent.
            var candidates = Candidates()
            candidates.append(bank: 0, program: program, kind: ignoredBankKind(query))
            return selectChain(
                candidates, query: query, program: program, isDrum: false,
                catalog: catalog, missReason: .missingMelodicPreset
            )
        case .gs:
            let msb = query.cc0 ?? 0
            let sub = msb & 0x78  // S02 Spike 3: sub-capital retained.
            var candidates = Candidates()
            if msb == 126 || msb == 127 {
                if let exact = lookupMelodic(bank: msb, program: program, in: catalog),
                    !catalog.isSourceGeneralUser(exact.source)
                {
                    return selected(
                        exact, bank: msb, program: program, query: query,
                        program: program, isDrum: false, kind: nil
                    )
                }
                if catalog.hasGeneralUserSource {
                    let target = GeneralUserMap.cm(msb, program)
                    if let hit = lookupMelodic(bank: target.bank, program: target.program, in: catalog) {
                        let kind: PresetFallbackInfo.Kind =
                            catalog.isSourceGeneralUser(hit.source)
                            ? .staticTableRemap : .variationToCapital
                        return selected(
                            hit, bank: target.bank, program: target.program, query: query,
                            program: program, isDrum: false, kind: kind)
                    }
                    if target.bank != 0,
                        let hit = lookupMelodic(bank: 0, program: target.program, in: catalog)
                    {
                        return selected(
                            hit, bank: 0, program: target.program, query: query,
                            program: program, isDrum: false, kind: .variationToCapital)
                    }
                    // Never descend into GU bank 120 (percussion) on a melodic part.
                    return PresetSelection(
                        source: PresetSourceID(rawValue: 0), bank: 0, program: program, name: "",
                        unresolved: .missingMelodicPreset, fallbackKind: nil,
                        requestedCC0: query.cc0, requestedCC32: query.cc32,
                        requestedProgram: program, isDrum: false)
                }
            }
            candidates.append(bank: msb, program: program, kind: nil)
            if sub != msb, sub != 0 {
                candidates.append(bank: sub, program: program, kind: .variationToCapital)
            }
            if msb != 0 {
                candidates.append(bank: 0, program: program, kind: .variationToCapital)
            }
            return selectChain(
                candidates, query: query, program: program, isDrum: false,
                catalog: catalog, missReason: .missingMelodicPreset
            )
        case .xg:
            if catalog.hasGeneralUserSource, !catalog.hasNonGUXGSource {
                let msb = query.cc0 ?? 0
                let lsb = query.cc32 ?? 0
                var skipGURemap = false
                if msb == 64 {
                    if let hit = catalog.lookup(bank: 64, program: program),
                        !catalog.isSourceGeneralUser(hit.source)
                    {
                        skipGURemap = true
                    } else if let hit = catalog.lookup(bank: 127, program: program),
                        !catalog.isSourceGeneralUser(hit.source)
                    {
                        skipGURemap = true
                    }
                } else if msb == 0, lsb == 0,
                    let exact = lookupMelodic(bank: 0, program: program, in: catalog),
                    !catalog.isSourceGeneralUser(exact.source)
                {
                    return selected(
                        exact, bank: 0, program: program, query: query,
                        program: program, isDrum: false, kind: nil
                    )
                }
                if !skipGURemap {
                    if let target = GeneralUserMap.voice(msb, lsb, program),
                        let hit = lookupMelodic(bank: target.bank, program: target.program, in: catalog),
                        catalog.isSourceGeneralUser(hit.source)
                    {
                        let kind: PresetFallbackInfo.Kind?
                        if msb == 0 && lsb == 0 && target.bank == 0 && target.program == program {
                            kind = nil
                        } else if target.bank == 0 && target.program == program {
                            kind = .variationToCapital
                        } else {
                            kind = .staticTableRemap
                        }
                        return selected(
                            hit, bank: target.bank, program: target.program, query: query,
                            program: program, isDrum: false, kind: kind)
                    }
                    if let target = GeneralUserMap.extraXG(msb, lsb, program),
                        let hit = lookupMelodic(bank: target.bank, program: target.program, in: catalog),
                        catalog.isSourceGeneralUser(hit.source)
                    {
                        return selected(
                            hit, bank: target.bank, program: target.program, query: query,
                            program: program, isDrum: false, kind: .approxMapping)
                    }
                }
            }
            if query.cc0 == 64 {
                return selectSFX(query, program: program, catalog: catalog)
            }
            // Melodic: CC32-driven (CC0 is 0 on conforming files; any other
            // non-SFX MSB is treated as garbage, same spirit as the GM1 rule).
            let lsb = query.cc32 ?? 0
            if lsb != 0, (query.cc0 ?? 0) == 0, !catalog.isXGArranged,
                let mapped = PresetTables.xgToGSBank(xgLSB: lsb, program: program),
                let hit = lookupMelodic(bank: mapped, program: program, in: catalog)
            {
                return selected(
                    hit, bank: mapped, program: program, query: query,
                    program: program, isDrum: false, kind: .staticTableRemap
                )
            }
            var candidates = Candidates()
            // Only probe SF2 bank == CC32 when the winning layer is actually
            // XG-arranged (GS-compatible layers store GS CC0 variations in
            // banks 1..63 and often store XG SFX CC0=64 in bank 64, e.g.
            // Timbres of Heaven XGM putting "XG Machine Gun" at (64, 112),
            // which would otherwise hijack melodic CC0=0/CC32=64/PC=112).
            // Even on XG-arranged layers, never match a bank 64 that holds
            // XG SFX for a melodic CC0=0, CC32=64 request.
            if lsb != 0,
                catalog.isXGArranged,
                let hit = catalog.lookup(bank: lsb, program: program),
                catalog.isSourceXGArranged(hit.source),
                !(lsb == 64 && catalog.isSourceBank64XGSFX(hit.source))
            {
                candidates.append(bank: lsb, program: program, kind: nil)
            }
            candidates.append(
                bank: 0, program: program,
                kind: ((query.cc0 ?? 0) == 0 && lsb == 0) ? nil : .variationToCapital
            )
            return selectChain(
                candidates, query: query, program: program, isDrum: false,
                catalog: catalog, missReason: .missingMelodicPreset
            )
        }
    }

    /// Control-side resolution: `select` plus display name and Map Select note.
    public func resolve(_ query: PresetQuery, in catalog: PresetCatalog) -> PresetAnswer {
        let selection = select(query, in: catalog)
        let diagnostic = mapSelectNote(for: query)
        if let reason = selection.unresolved {
            return PresetAnswer(resolution: .unresolved(reason: reason), diagnostic: diagnostic)
        }
        let detail = selection.fallbackKind.map {
            PresetFallbackInfo(
                kind: $0, requestedCC0: selection.requestedCC0,
                requestedCC32: selection.requestedCC32,
                requestedProgram: selection.requestedProgram,
                appliedBank: selection.bank, appliedProgram: selection.program
            )
        }
        return PresetAnswer(
            resolution: .resolved(
                ResolvedPreset(
                    source: selection.source, bank: selection.bank, program: selection.program,
                    resolvedName: displayName(
                        hitName: selection.name, standard: query.standard,
                        appliedBank: selection.bank, appliedProgram: selection.program,
                        isDrum: selection.isDrum
                    ),
                    fallbackDetail: detail
                )),
            diagnostic: diagnostic
        )
    }

    // MARK: - Drums

    private func isDrumQuery(_ query: PresetQuery) -> Bool {
        if query.isDrumPart { return true }
        switch query.standard {
        case .xg:
            return query.cc0 == 126 || query.cc0 == 127
        case .gm2:
            return query.cc0 == 120
        case .gs:
            // Per Roland GS spec, melodic channels never become drum parts via CC0=127.
            return false
        case .gm1, .mt32:
            return false
        }
    }

    private func selectDrum(
        _ query: PresetQuery, program: UInt8, catalog: PresetCatalog
    ) -> PresetSelection {
        var candidates = Candidates()
        if query.standard == .xg, catalog.hasGeneralUserSource, !catalog.hasNonGUXGSource,
            let kit = GeneralUserMap.kit(query.cc0, program)
        {
            let nativeBank: UInt8 = query.cc0 == 126 ? 126 : 127
            if let exact = catalog.lookup(bank: nativeBank, program: program),
                !catalog.isSourceGeneralUser(exact.source)
            {
                return selected(
                    exact, bank: nativeBank, program: program, query: query,
                    program: program, isDrum: true, kind: nil)
            }
            if query.cc0 != 126, program != 56,
                let customKit = catalog.lookup(bank: 128, program: program),
                !catalog.isSourceGeneralUser(customKit.source)
            {
                return selected(
                    customKit, bank: 128, program: program, query: query,
                    program: program, isDrum: true, kind: .variationToCapital)
            }
            if query.cc0 == 126 { candidates.append(bank: 126, program: program, kind: nil) }
            let mappedProg = GeneralUserMap.preset(kit)
            if let hit = catalog.lookup(bank: 128, program: mappedProg),
                catalog.isSourceGeneralUser(hit.source)
            {
                return selected(
                    hit, bank: 128, program: mappedProg, query: query,
                    program: program, isDrum: true, kind: .staticTableRemap)
            }
            candidates.append(bank: 128, program: 0, kind: .kitToStandard)
        } else if query.standard == .xg, query.cc0 == 126 {
            // SFX kits have different key maps from regular drums at 127/128.
            candidates.append(bank: 126, program: program, kind: nil)
        } else if query.standard == .xg {
            candidates.append(bank: 127, program: program, kind: nil)
            // XG Hip Hop (127/56) must never fall through to bank 128 program 56:
            // in GM2/GS space that slot is the SFX kit, not a Hip Hop variation.
            // Standard (128/0) is the safe fallback (mirrors GeneralUserMap.kit).
            if program != 56 {
                candidates.append(bank: 128, program: program, kind: .variationToCapital)
            }
            candidates.append(bank: 128, program: 0, kind: .kitToStandard)
        } else {
            candidates.append(bank: 128, program: program, kind: nil)
            candidates.append(bank: 128, program: 0, kind: .kitToStandard)
        }
        return selectChain(
            candidates, query: query, program: program, isDrum: true,
            catalog: catalog, missReason: .missingDrumPreset
        )
    }

    // MARK: - XG SFX

    private func selectSFX(
        _ query: PresetQuery, program: UInt8, catalog: PresetCatalog
    ) -> PresetSelection {
        if let hit = catalog.lookup(bank: 64, program: program) {
            return selected(
                hit, bank: 64, program: program, query: query,
                program: program, isDrum: false, kind: nil
            )
        }
        if let hit = catalog.lookup(bank: 127, program: program) {
            return selected(
                hit, bank: 127, program: program, query: query,
                program: program, isDrum: false, kind: .variationToCapital
            )
        }
        if let approx = PresetTables.xgSFXToGMProgram(sfxProgram: program),
            let hit = catalog.lookup(bank: 0, program: approx)
        {
            return selected(
                hit, bank: 0, program: approx, query: query,
                program: program, isDrum: false, kind: .approxMapping
            )
        }
        return PresetSelection(
            source: PresetSourceID(rawValue: 0), bank: 0, program: program, name: "",
            unresolved: .missingMelodicPreset, fallbackKind: nil,
            requestedCC0: query.cc0, requestedCC32: query.cc32,
            requestedProgram: program, isDrum: false
        )
    }

    // MARK: - Chain engine

    /// Fixed candidate slots (chains never exceed 4): probing allocates nothing.
    private struct Candidates: Sendable {
        var count: Int = 0
        var b0: UInt8 = 0
        var p0: UInt8 = 0
        var k0: PresetFallbackInfo.Kind?
        var b1: UInt8 = 0
        var p1: UInt8 = 0
        var k1: PresetFallbackInfo.Kind?
        var b2: UInt8 = 0
        var p2: UInt8 = 0
        var k2: PresetFallbackInfo.Kind?
        var b3: UInt8 = 0
        var p3: UInt8 = 0
        var k3: PresetFallbackInfo.Kind?

        mutating func append(bank: UInt8, program: UInt8, kind: PresetFallbackInfo.Kind?) {
            switch count {
            case 0:
                b0 = bank
                p0 = program
                k0 = kind
            case 1:
                b1 = bank
                p1 = program
                k1 = kind
            case 2:
                b2 = bank
                p2 = program
                k2 = kind
            case 3:
                b3 = bank
                p3 = program
                k3 = kind
            default: preconditionFailure("preset chain exceeds 4 candidates")
            }
            count += 1
        }

        func bank(_ i: Int) -> UInt8 {
            switch i {
            case 0: b0
            case 1: b1
            case 2: b2
            default: b3
            }
        }

        func program(_ i: Int) -> UInt8 {
            switch i {
            case 0: p0
            case 1: p1
            case 2: p2
            default: p3
            }
        }

        func kind(_ i: Int) -> PresetFallbackInfo.Kind? {
            switch i {
            case 0: k0
            case 1: k1
            case 2: k2
            default: k3
            }
        }
    }

    private func lookupMelodic(bank: UInt8, program: UInt8, in catalog: PresetCatalog) -> PresetHit? {
        guard let hit = catalog.lookup(bank: bank, program: program) else { return nil }
        if bank == 120 && catalog.isSourceBank120Drum(hit.source) { return nil }
        return hit
    }

    private func selectChain(
        _ candidates: Candidates,
        query: PresetQuery, program: UInt8, isDrum: Bool,
        catalog: PresetCatalog,
        missReason: MissingPresetReason
    ) -> PresetSelection {
        for i in 0..<candidates.count {
            let bank = candidates.bank(i)
            let prog = candidates.program(i)
            let hit = isDrum
                ? catalog.lookup(bank: bank, program: prog)
                : lookupMelodic(bank: bank, program: prog, in: catalog)
            if let hit {
                return selected(
                    hit, bank: bank, program: prog,
                    query: query, program: program, isDrum: isDrum,
                    kind: candidates.kind(i)
                )
            }
        }
        return PresetSelection(
            source: PresetSourceID(rawValue: 0), bank: 0, program: program, name: "",
            unresolved: missReason, fallbackKind: nil,
            requestedCC0: query.cc0, requestedCC32: query.cc32,
            requestedProgram: program, isDrum: isDrum
        )
    }

    private func selected(
        _ hit: PresetHit, bank: UInt8, program: UInt8,
        query: PresetQuery, program requestedProgram: UInt8, isDrum: Bool,
        kind: PresetFallbackInfo.Kind?
    ) -> PresetSelection {
        PresetSelection(
            source: hit.source, bank: bank, program: program, name: hit.name,
            unresolved: nil, fallbackKind: kind,
            requestedCC0: query.cc0, requestedCC32: query.cc32,
            requestedProgram: requestedProgram, isDrum: isDrum
        )
    }

    // MARK: - Names

    private func displayName(
        hitName: String, standard: MIDIStandard,
        appliedBank: UInt8, appliedProgram: UInt8, isDrum: Bool
    ) -> String {
        if !hitName.isEmpty { return hitName }
        if isDrum {
            if let kit = kitName(standard: standard, bank: appliedBank, program: appliedProgram) {
                return kit
            }
            return "Program \(appliedProgram)"
        }
        switch standard {
        case .xg where appliedBank == 64 || appliedBank == 127:
            return PresetTables.xgSFXName(program: appliedProgram) ?? "Program \(appliedProgram)"
        case .mt32:
            return PresetTables.mt32Name(program: appliedProgram)
        default:
            return PresetTables.gmName(program: appliedProgram)
        }
    }

    private func kitName(standard: MIDIStandard, bank: UInt8, program: UInt8) -> String? {
        switch standard {
        case .gs:
            return PresetTables.gsKitName(program: program)
        case .xg:
            // Regular XG and compatible SF2 drums share kit numbers; SFX kits do not.
            return PresetTables.xgKitName(msb: bank == 126 ? 126 : 127, lsb: 0, program: program)
        case .gm1, .gm2, .mt32:
            return nil
        }
    }

    // MARK: - Diagnostics

    private func ignoredBankKind(_ query: PresetQuery) -> PresetFallbackInfo.Kind? {
        (query.cc0 ?? 0) != 0 || (query.cc32 ?? 0) != 0 ? .bankIgnored : nil
    }

    private func mapSelectNote(for query: PresetQuery) -> Diagnostic? {
        guard query.standard == .gs,
            let cc32 = query.cc32, (1...4).contains(cc32)
        else { return nil }
        return Diagnostic(
            severity: .info, code: .gsMapSelectNoted,
            message: "GS Map Select CC32=\(cc32) noted; voice selection ignores it"
        )
    }
}
