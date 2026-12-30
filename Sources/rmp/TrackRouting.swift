// SPDX-License-Identifier: GPL-3.0-or-later
// Pure helpers for per-track playback-source / standard routing in the TUI.
//
// Row fields mirror the Control JSON emitted by PlayerControlTrack.swift:
// playlist/queue rows carry routing / routingKind / specifiedStandard /
// specifiedPlaybackSource plus effectiveRouting / effectiveStandard /
// effectivePlaybackSource / isLegacyRouting (controlRoutingFields), while
// track source / track standard read states additionally carry
// playbackSource, sources and (for library entries) standardOverride.
// Only the *specified* (or, for library-shaped rows, the saved per-file)
// source counts as specified here; effective values never do, because a
// legacy row resolving through the per-file default was not specified
// on that row itself.
import Foundation

enum TrackRouting {
    /// Per-track standard cycle for the C key, in order. The server also
    /// accepts "gm1" for "gm"; rows report the raw value "gm1", so the
    /// token is normalized back to "gm" when reading current state.
    static let standardCycle = ["auto", "gm", "gm2", "gs", "mt32", "xg"]

    private static func nonEmpty(_ text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    // MARK: - Specified source / standard

    /// Whether the row exposes explicit routing fields (see header).
    /// Such rows also carry effective values (for example playbackSource
    /// in a track source read state), which must not be treated as the
    /// row's own specified setting.
    static func isRoutingRow(_ row: Row) -> Bool {
        row["routing"] != nil || row["routingKind"] != nil
            || row["specifiedPlaybackSource"] != nil || row["specifiedStandard"] != nil
    }

    /// The playback source specified on this row, if any: specifiedPlaybackSource,
    /// else routing.source, else (library-shaped rows only) the saved
    /// playbackSource. Nil means automatic / not specified.
    static func specifiedSourceID(in row: Row) -> String? {
        if let id = nonEmpty(str(row, "specifiedPlaybackSource")) { return id }
        if let routing = row["routing"] as? Row, str(routing, "kind") == "source",
            let id = nonEmpty(str(routing, "source"))
        {
            return id
        }
        guard !isRoutingRow(row) else { return nil }
        return nonEmpty(str(row, "playbackSource"))
    }

    /// Normalizes a standard token: "gm1" / "GM" become "gm", anything
    /// outside the cycle (including empty) becomes "auto".
    static func normalizeStandardToken(_ raw: String) -> String {
        let token = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if token == "gm1" { return "gm" }
        return standardCycle.contains(token) ? token : "auto"
    }

    /// The standard specified on this row as a cycle token ("auto" when
    /// none): specifiedStandard, else routing.standard, else (library-
    /// shaped rows only) the saved standardOverride.
    static func specifiedStandardToken(in row: Row) -> String {
        if let raw = nonEmpty(str(row, "specifiedStandard")) {
            return normalizeStandardToken(raw)
        }
        if let routing = row["routing"] as? Row, str(routing, "kind") == "standard",
            let raw = nonEmpty(str(routing, "standard"))
        {
            return normalizeStandardToken(raw)
        }
        guard !isRoutingRow(row) else { return "auto" }
        if let raw = nonEmpty(str(row, "standardOverride")) {
            return normalizeStandardToken(raw)
        }
        return "auto"
    }

    /// Next token in standardCycle after the given token (normalized first).
    static func nextStandardToken(after token: String) -> String {
        let current = normalizeStandardToken(token)
        let index = standardCycle.firstIndex(of: current) ?? 0
        return standardCycle[(index + 1) % standardCycle.count]
    }

    /// Next per-track standard token for the row's specified standard.
    static func nextStandardToken(in row: Row) -> String {
        nextStandardToken(after: specifiedStandardToken(in: row))
    }

    /// Display label for a standard cycle token.
    static func standardDisplay(_ token: String) -> String {
        switch normalizeStandardToken(token) {
        case "auto": return "自動"
        case "gm": return "GM"
        case "gm2": return "GM2"
        case "gs": return "GS"
        case "mt32": return "MT-32"
        case "xg": return "XG"
        default: return token
        }
    }

    // MARK: - Available sources and the Y cycle

    /// Available source ids from track source / status source rows
    /// ([{"id": ..., "name": ...}]), in order, de-duplicated.
    static func availableSourceIDs(in sources: [Row]) -> [String] {
        var seen = Set<String>()
        var ids: [String] = []
        for source in sources {
            guard let id = nonEmpty(str(source, "id")), seen.insert(id).inserted else { continue }
            ids.append(id)
        }
        return ids
    }

    /// Next source in the cycle [auto, ...available]: auto (nil specified)
    /// steps to the first available source, the last available wraps to
    /// auto (nil), and a specified id that is no longer available also
    /// steps to auto so the stale setting is cleared. Nil means "auto".
    static func nextSourceID(available: [String], specified: String?) -> String? {
        guard !available.isEmpty else { return nil }
        guard let specified = nonEmpty(specified ?? "") else { return available.first }
        guard let index = available.firstIndex(of: specified) else { return nil }
        let next = index + 1
        return next < available.count ? available[next] : nil
    }

    /// The track source argument for the next Y step: a source id, or
    /// "auto" when the cycle wraps to automatic.
    static func nextSourceArgument(available: [String], specified: String?) -> String {
        nextSourceID(available: available, specified: specified) ?? "auto"
    }

    /// Display name for a source id: the matching catalog row's name when
    /// present, otherwise a name derived from the id (emu88:<model> and
    /// mt32:<machine> keep their model part; other backends go through
    /// sourceLabel, which maps ymf262 to its menu name).
    static func sourceName(forID id: String, in sources: [Row]) -> String {
        if let source = sources.first(where: { str($0, "id") == id }),
            let name = nonEmpty(str(source, "name"))
        {
            return name
        }
        return derivedSourceName(forID: id)
    }

    static func derivedSourceName(forID id: String) -> String {
        if id.hasPrefix("emu88:") {
            let model = String(id.dropFirst("emu88:".count))
            return model.isEmpty ? id : model
        }
        if id.hasPrefix("mt32:") {
            let machine = String(id.dropFirst("mt32:".count))
            return machine.isEmpty ? id : machine
        }
        return sourceLabel(id)
    }

    // MARK: - Synth column text

    /// Category display shared with the browser nav (raw -> display word).
    static func categoryDisplay(_ raw: String) -> String {
        switch raw.lowercased() {
        case "mt32": return "MT-32"
        case "gs": return "GS"
        case "xg": return "XG"
        case "gm2": return "GM2"
        case "gm", "gm1": return "GM"
        case "play5": return "PLAY5"
        case "unidentified": return "待辨識"
        case "": return "--"
        default: return raw.uppercased()
        }
    }

    /// Original synth-column text when no playback source is specified:
    /// category, else standard, else "--".
    static func categoryText(in row: Row) -> String {
        let category = str(row, "category")
        if !category.isEmpty { return categoryDisplay(category) }
        let standard = str(row, "standard")
        return standard.isEmpty ? "--" : categoryDisplay(standard)
    }

    /// "♪ <name>" truncated with an ellipsis to fit width characters;
    /// a width of 1 yields just the note.
    static func noteText(name: String, width: Int) -> String {
        guard width > 0 else { return "" }
        guard width > 1 else { return "♪" }
        guard let name = nonEmpty(name) else { return "♪" }
        let budget = width - 2  // the "♪ " prefix
        guard budget > 0 else { return "♪" }
        if name.count <= budget { return "♪ " + name }
        let letters = budget - 1  // reserve one character for the ellipsis
        guard letters > 0 else { return "♪ …" }
        return "♪ " + String(name.prefix(letters)) + "…"
    }

    /// Synth-column text for one browse row: "♪ <source name>" when a
    /// playback source is specified on the row, otherwise the original
    /// category/standard text.
    static func synthColumnText(in row: Row, sources: [Row], width: Int) -> String {
        guard let id = specifiedSourceID(in: row) else { return categoryText(in: row) }
        return noteText(name: sourceName(forID: id, in: sources), width: width)
    }
}
