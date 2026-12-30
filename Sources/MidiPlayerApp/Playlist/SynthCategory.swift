// SPDX-License-Identifier: GPL-3.0-or-later
// 合成器種類 (sidebar): pure value types that group every song of the saved
// playlists + the queue by its detected MIDI standard. No UI, no engine, no
// disk access here, so the grouping rules are unit-tested directly.

import MidiEngineKit
import Foundation

/// One sidebar bucket. Raw values are stable identifiers (never shown).
public enum SynthCategory: String, CaseIterable, Hashable, Sendable {
    case mt32
    case gs
    case xg
    case gm2
    case gm
    case play5
    /// Not detected yet (background scan running) or the file cannot be read.
    case unidentified

    /// Always-listed categories, in sidebar order.
    public static let primaryCategories: [SynthCategory] = [.mt32, .gs, .xg, .gm2, .gm, .play5]

    public var title: String {
        switch self {
        case .mt32: displayName(for: MIDIStandard.mt32)
        case .gs: displayName(for: MIDIStandard.gs)
        case .xg: displayName(for: MIDIStandard.xg)
        case .gm2: displayName(for: MIDIStandard.gm2)
        case .gm: displayName(for: MIDIStandard.gm1)
        case .play5: "PLAY5"
        case .unidentified: L10n.tr("SynthCategory.unidentified")
        }
    }

    public var detail: String {
        switch self {
        case .mt32: L10n.tr("SynthCategory.mt32")
        case .gs: L10n.tr("format.detail", "Roland GS", "SC-55 / SC-88")
        case .xg: L10n.tr("SynthCategory.xg")
        case .gm2: "General MIDI Level 2"
        case .gm: "General MIDI"
        case .play5: L10n.tr("format.detail", "elf PLAY5", "PC-98 .M")
        case .unidentified: L10n.tr("SynthCategory.unidentified.2")
        }
    }

    /// SF Symbol shown in front of the category.
    public var symbolName: String {
        switch self {
        case .mt32: "cpu"
        case .gs: "dial.medium"
        case .xg: "waveform"
        case .gm2: "pianokeys.inverse"
        case .gm: "pianokeys"
        case .play5: "waveform.path"
        case .unidentified: "questionmark.circle"
        }
    }

    /// Accepts both `MIDIStandard.rawValue` (`mt32`, `gs`, `xg`, `gm2`, `gm1`)
    /// and the display names (`MT-32`, `GS`, `XG`, `GM2`, `GM`), any case.
    /// Everything else (nil, empty, "待辨識", unknown) is `.unidentified`.
    public static func parse(_ raw: String?) -> SynthCategory {
        guard let raw else { return .unidentified }
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "mt32", "mt-32": return .mt32
        case "gs": return .gs
        case "xg": return .xg
        case "gm2": return .gm2
        case "play5": return .play5
        case "gm1", "gm": return .gm
        default: return .unidentified
        }
    }
}

/// One de-duplicated song of the catalog (a playlist and/or queue member).
public struct SynthTrackEntry: Identifiable, Equatable, Sendable {
    /// `item.id` (the first-seen reference of that file).
    public var id: UUID
    public var item: PlaylistItem
    /// Standardised file path used as the de-dupe / lookup key.
    public var normalizedPath: String
    public var folderName: String
    /// Every playlist name (and 待播清單) that contains this file, no repeats.
    public var sourceNames: [String]
    public var category: SynthCategory
    public var durationSeconds: Double?

    public init(
        id: UUID, item: PlaylistItem, normalizedPath: String, folderName: String,
        sourceNames: [String], category: SynthCategory, durationSeconds: Double?
    ) {
        self.id = id
        self.item = item
        self.normalizedPath = normalizedPath
        self.folderName = folderName
        self.sourceNames = sourceNames
        self.category = category
        self.durationSeconds = durationSeconds
    }
}

public enum SynthTrackCatalog {
    /// Source label used for the current queue.
    public static var queueSourceName: String { L10n.tr("copy.queueSourceName") }
    public static var unknownFolderName: String { L10n.tr("copy.unknownFolderName") }

    /// Same normalisation as the library index (`LibraryStore`).
    public static func normalizedPath(_ path: String) -> String {
        URL(fileURLWithPath: path).standardizedFileURL.path
    }

    /// Key for one item (an item without a path can never match another).
    static func key(for item: PlaylistItem) -> String {
        item.fallbackPath.isEmpty ? "id:\(item.id.uuidString)" : normalizedPath(item.fallbackPath)
    }

    /// Category of one song: a manual override wins (the file may be
    /// misdetected), then a finished background scan (newest PreScanner),
    /// then the standard stored on the item. When no explicit override is
    /// passed, the item's own routing supplies it — an explicit
    /// `.automatic` / `.source` routing carries no standard, so those
    /// fall through to the scan instead of resurrecting an old value.
    public static func category(
        for item: PlaylistItem, inspected: LibraryEntry?,
        standardOverride: MIDIStandard? = nil
    ) -> SynthCategory {
        if inspected?.container?.isOPNA == true { return .play5 }
        if let standardOverride = standardOverride ?? item.routing?.standard {
            let found = SynthCategory.parse(standardOverride.rawValue)
            if found != .unidentified { return found }
        }
        if let inspected, inspected.inspected, let first = inspected.standards.first {
            let found = SynthCategory.parse(first)
            if found != .unidentified { return found }
        }
        return SynthCategory.parse(item.standard)
    }

    /// All saved playlists + the queue → one entry per distinct file *and*
    /// effective routing, natural alphabetical by title. Playlists come
    /// first, so an item that is in both keeps its playlist reference; the
    /// queue only adds its own source name. Copies of one file are
    /// independent items (own UUID, own routing): merging them into a
    /// single category-page row would let that row's setting silently
    /// overwrite a differently-routed copy, so copies whose effective
    /// routing differs stay separate entries. The effective routing is
    /// the item's explicit routing when it has one (an explicit
    /// `.automatic` is a real setting and never falls back to the legacy
    /// per-file preferences); legacy items (routing nil) resolve through
    /// the per-file caches — playback source first, then standard — which
    /// is identical for every copy of the same file, so those still merge.
    public static func build(
        playlists: [PlaylistDocument], queue: [PlaylistItem],
        inspectedByPath: [String: LibraryEntry],
        overridesByPath: [String: MIDIStandard] = [:],
        playbackSourcesByPath: [String: String] = [:]
    ) -> [SynthTrackEntry] {
        struct Slot {
            var item: PlaylistItem
            var pathKey: String
            var sources: [String]
            var effectiveRouting: ItemRouting
        }
        var order: [String] = []
        var slots: [String: Slot] = [:]

        func effectiveRouting(for item: PlaylistItem, pathKey: String) -> ItemRouting {
            if let routing = item.routing { return routing }
            if let source = playbackSourcesByPath[pathKey] { return .source(source) }
            if let standard = overridesByPath[pathKey] { return .standard(standard) }
            return .automatic
        }

        func discriminator(_ routing: ItemRouting) -> String {
            switch routing {
            case .automatic: return "automatic"
            case .standard(let standard): return "standard:\(standard.rawValue)"
            case .source(let source): return "source:\(source)"
            }
        }

        func add(_ item: PlaylistItem, source: String) {
            let pathKey = key(for: item)
            let routing = effectiveRouting(for: item, pathKey: pathKey)
            let k = pathKey + "#" + discriminator(routing)
            if var slot = slots[k] {
                if !slot.sources.contains(source) { slot.sources.append(source) }
                // Prefer a representative that carries an explicit routing,
                // so the category row edits the copy that actually holds
                // the setting (copies merged here share one effective value).
                if slot.item.routing == nil, item.routing != nil {
                    slot.item = item
                }
                slots[k] = slot
            } else {
                order.append(k)
                slots[k] = Slot(
                    item: item, pathKey: pathKey, sources: [source],
                    effectiveRouting: routing)
            }
        }

        for doc in playlists {
            for item in doc.items { add(item, source: doc.name) }
        }
        for item in queue { add(item, source: queueSourceName) }

        let entries: [SynthTrackEntry] = order.compactMap { k in
            guard let slot = slots[k] else { return nil }
            let inspected = inspectedByPath[slot.pathKey]
            let parent = URL(fileURLWithPath: slot.item.fallbackPath)
                .deletingLastPathComponent().lastPathComponent
            return SynthTrackEntry(
                id: slot.item.id, item: slot.item, normalizedPath: slot.pathKey,
                folderName: parent.isEmpty || slot.item.fallbackPath.isEmpty
                    ? unknownFolderName : parent,
                sourceNames: slot.sources,
                category: category(
                    for: slot.item, inspected: inspected,
                    standardOverride: slot.effectiveRouting.standard),
                durationSeconds: inspected?.durationSeconds ?? slot.item.durationSec)
        }
        return entries.sorted {
            let order = $0.item.title.localizedStandardCompare($1.item.title)
            if order != .orderedSame { return order == .orderedAscending }
            return $0.normalizedPath < $1.normalizedPath
        }
    }
}
