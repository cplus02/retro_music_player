// SPDX-License-Identifier: GPL-3.0-or-later
// per-profile SoundFont stack index (ENGINE_SPEC §5.4 item 1).

/// One indexed SoundFont preset: which stack layer provides it, and its name.
public struct PresetEntry: Sendable, Equatable {
    /// Owning stack layer (the backend maps it to `sfont_id`).
    public var source: PresetSourceID
    /// SoundFont bank number (`0...128`).
    public var bank: UInt8
    /// SoundFont program number (`0...127`).
    public var program: UInt8
    /// Preset name from the file; may be empty.
    public var isGeneralUser = false
    public var isBundledGeneralUser = false
    package var recipeAddress: UInt32?
    public var name: String

    public init(
        source: PresetSourceID, bank: UInt8, program: UInt8, name: String,
        isGeneralUser: Bool = false, isBundledGeneralUser: Bool? = nil
    ) {
        self.isGeneralUser = isGeneralUser
        self.isBundledGeneralUser = isBundledGeneralUser ?? isGeneralUser
        self.source = source
        self.bank = bank
        self.program = program
        self.name = name
    }
}

/// A catalog hit: the winning stack layer and the preset name it carries.
public struct PresetHit: Sendable, Equatable {
    public var source: PresetSourceID
    public var name: String

    public init(source: PresetSourceID, name: String) {
        self.source = source
        self.name = name
    }
}

/// Per-profile SoundFont stack index (§5.4 item 1).
///
/// Entries are stored top-down (highest stack layer first). Lookup is O(1) via
/// a precomputed index where the topmost writer wins each `(bank, program)`
/// slot, so a single hit already reflects top-down precedence.
public struct PresetCatalog: Sendable {
    /// Stack entries, top layer first.
    public private(set) var entries: [PresetEntry]
    private var index: [UInt32: PresetHit]
    private var recipes: [UInt32: Int] = [:]
    /// Sources carrying XG-arranged drums (`bank == 127`).
    private var xgArrangedSources: Set<PresetSourceID>
    /// Sources whose SF2 bank 64 holds XG SFX (`CC0 == 64`) presets rather
    /// than XG melodic variation 64 (`CC32 == 64`).
    private var bank64XGSFXSources: Set<PresetSourceID>
    /// Sources whose SF2 bank 120 holds GM2 drum kits rather than melodic voices.
    private var bank120DrumSources: Set<PresetSourceID>
    /// Sources marked as GeneralUser with GU remapping enabled.
    private var generalUserSources: Set<PresetSourceID>
    /// True when any layer in the stack contains XG-arranged drums (`bank == 127`).
    public private(set) var generalUserOnly = false
    public private(set) var bundledGeneralUserOnly = false
    public var hasGeneralUserSource: Bool { !generalUserSources.isEmpty }
    public private(set) var hasNonGUXGSource = false
    public var isXGArranged: Bool { !xgArrangedSources.isEmpty }

    public init() {
        self.entries = []
        self.index = [:]
        self.xgArrangedSources = []
        self.bank64XGSFXSources = []
        self.bank120DrumSources = []
        self.generalUserSources = []
    }

    /// Builds a catalog from top-down stack entries.
    public init(entries: [PresetEntry]) {
        self.init()
        for entry in entries {
            append(entry)
        }
    }

    /// Appends one entry below all existing layers.
    public mutating func append(_ entry: PresetEntry) {
        generalUserOnly = (entries.isEmpty || generalUserOnly) && entry.isGeneralUser
        bundledGeneralUserOnly = (entries.isEmpty || bundledGeneralUserOnly) && entry.isBundledGeneralUser
        if let address = entry.recipeAddress, recipes[address] == nil {
            recipes[address] = entries.count
        }
        entries.append(entry)
        if entry.isGeneralUser {
            generalUserSources.insert(entry.source)
        }
        if entry.bank == 127 {
            xgArrangedSources.insert(entry.source)
            if !entry.isGeneralUser { hasNonGUXGSource = true }
        } else if entry.bank == 64,
            PresetTables.looksLikeXGSFXPreset(program: entry.program, name: entry.name)
        {
            bank64XGSFXSources.insert(entry.source)
        } else if entry.bank == 120,
            PresetTables.looksLikeBank120DrumPreset(program: entry.program, name: entry.name)
        {
            bank120DrumSources.insert(entry.source)
        }
        // First (topmost) writer wins: lower layers fill only empty slots.
        let key = Self.key(bank: entry.bank, program: entry.program)
        if index[key] == nil {
            index[key] = PresetHit(source: entry.source, name: entry.name)
        }
    }

    /// O(1) top-down lookup. Returns nil when no layer provides the preset.
    public func lookup(bank: UInt8, program: UInt8) -> PresetHit? {
        index[Self.key(bank: bank, program: program)]
    }

    // Match the original MIDI address, never a previously substituted preset.
    package static func recipeAddress(_ q: PresetQuery, drum: Bool) -> UInt32? {
        let msb = UInt32(q.cc0 ?? 0), pc = UInt32(q.program)
        guard msb < 128, (q.cc32 ?? 0) < 128, pc < 128 else { return nil }
        // Never let acoustic search replace GM instruments, ordinary kits or
        // already represented GS variations. XG SFX ignores Bank Select LSB.
        switch q.standard {
        case .gs where !drum && msb > 0 && pc >= 120: return (msb << 8) | pc
        case .xg where !drum && msb == 64: return 0x10000 | pc
        case .xg where drum && msb == 126: return 0x20000 | pc
        default: return nil
        }
    }

    func recipe(_ query: PresetQuery, drum: Bool) -> PresetEntry? {
        guard generalUserOnly, !recipes.isEmpty,
              let key = Self.recipeAddress(query, drum: drum), let i = recipes[key] else { return nil }
        return entries[i]
    }

    /// O(1) RT-safe check whether `source` is a GeneralUser source with GU mapping enabled.
    public func isSourceGeneralUser(_ source: PresetSourceID) -> Bool {
        generalUserSources.contains(source)
    }

    /// O(1) RT-safe check whether `source` is XG-arranged (`bank == 127` drums).
    public func isSourceXGArranged(_ source: PresetSourceID) -> Bool {
        xgArrangedSources.contains(source)
    }

    /// O(1) RT-safe check whether `source`'s SF2 bank 64 stores XG SFX voices.
    public func isSourceBank64XGSFX(_ source: PresetSourceID) -> Bool {
        bank64XGSFXSources.contains(source)
    }

    /// O(1) RT-safe check whether `source`'s SF2 bank 120 stores GM2 drum kits.
    public func isSourceBank120Drum(_ source: PresetSourceID) -> Bool {
        bank120DrumSources.contains(source)
    }

    public var isEmpty: Bool { entries.isEmpty }

    private static func key(bank: UInt8, program: UInt8) -> UInt32 {
        UInt32(bank) << 8 | UInt32(program)
    }
}
