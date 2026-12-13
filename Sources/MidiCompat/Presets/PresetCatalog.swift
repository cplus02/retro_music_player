// SPDX-License-Identifier: GPL-3.0-or-later
// E07: per-profile SoundFont stack index (ENGINE_SPEC §5.4 item 1).

/// One indexed SoundFont preset: which stack layer provides it, and its name.
public struct PresetEntry: Sendable, Equatable {
    /// Owning stack layer (the backend maps it to `sfont_id`).
    public var source: PresetSourceID
    /// SoundFont bank number (`0...128`).
    public var bank: UInt8
    /// SoundFont program number (`0...127`).
    public var program: UInt8
    /// Preset name from the file; may be empty.
    public var name: String

    public init(source: PresetSourceID, bank: UInt8, program: UInt8, name: String) {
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
    /// True when the stack contains XG-arranged drums (`bank == 127`).
    public private(set) var isXGArranged: Bool

    public init() {
        self.entries = []
        self.index = [:]
        self.isXGArranged = false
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
        entries.append(entry)
        if entry.bank == 127 {
            isXGArranged = true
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

    public var isEmpty: Bool { entries.isEmpty }

    private static func key(bank: UInt8, program: UInt8) -> UInt32 {
        UInt32(bank) << 8 | UInt32(program)
    }
}
