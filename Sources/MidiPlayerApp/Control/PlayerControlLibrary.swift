// SPDX-License-Identifier: GPL-3.0-or-later
// Control layer: library + track commands. These handlers share the GUI's
// LibraryStore / SongPreferencesStore through the view model, so CLI state
// and GUI state are the same state. Library removal only drops index rows;
// audio files on disk are never touched. Per-song preferences (tempo +
// standard override + playback source) are content-hash keyed, so they
// need the real file.

import Foundation
import MidiEngineKit

/// Minimal `--flag value` / `--flag=value` / boolean-flag parser for the
/// library/track verbs. Unknown flags are rejected instead of ignored.
struct LibraryControlArgs {
    var positionals: [String] = []
    var flags: Set<String> = []
    var values: [String: String] = [:]

    init(_ args: [String], valueFlags: Set<String>) throws {
        var index = args.startIndex
        while index < args.endIndex {
            let arg = args[index]
            index += 1
            guard arg.hasPrefix("--") else {
                positionals.append(arg)
                continue
            }
            let body = arg.dropFirst(2)
            if let eq = body.firstIndex(of: "=") {
                let name = String(body[..<eq])
                guard valueFlags.contains(name) else {
                    throw ControlError.invalid("unknown option --\(name)")
                }
                values[name] = String(body[body.index(after: eq)...])
            } else if valueFlags.contains(String(body)) {
                guard index < args.endIndex else {
                    throw ControlError.invalid("--\(body) needs a value")
                }
                values[String(body)] = args[index]
                index += 1
            } else {
                flags.insert(String(body))
            }
        }
    }

    func has(_ flag: String) -> Bool { flags.contains(flag) }
    func value(_ flag: String) -> String? { values[flag] }
    func intValue(_ flag: String) throws -> Int? {
        guard let raw = values[flag] else { return nil }
        guard let parsed = Int(raw) else {
            throw ControlError.invalid("--\(flag) expects an integer, got \"\(raw)\"")
        }
        return parsed
    }
    func doubleValue(_ flag: String) throws -> Double? {
        guard let raw = values[flag] else { return nil }
        guard let parsed = Double(raw), parsed.isFinite else {
            throw ControlError.invalid("--\(flag) expects a number, got \"\(raw)\"")
        }
        return parsed
    }
}

extension PlayerControlService {

    // MARK: - Help

    public static var libraryHelp: [String] {
        [
            "library list [--search TEXT] [--category CAT] [--standard STD] [--folder NAME] [--missing] [--inspected|--uninspected] [--min-duration SEC] [--max-duration SEC] [--sort title|added|duration] [--desc] [--limit N] [--offset N]",
            "library search TEXT... [--category CAT] [--folder NAME] [--missing] [--limit N] [--offset N]",
            "library import PATH... [--recursive]  (folders expand one level unless --recursive)",
            "library categories",
            "library folders",
            "library missing [--limit N] [--offset N]",
            "library stats",
            "library rescan [ID...] [--all] [--wait]",
            "library remove ID...|--missing|--all --yes  (index rows only; files are not deleted)",
        ]
    }

    public static var trackHelp: [String] {
        [
            "track info ID",
            "track sequences ID",
            "track standard ID [mt32|gs|xg|gm2|gm1|gm|auto] [--save]",
            "track source ID [sourceID|auto] [--save]",
            "track standard|source ID also accepts a playlist/queue item UUID (per-row routing; last write wins)",
            "track tempo ID [0.25...4.0|reset]",
            "track preferences ID [--clear]",
        ]
    }

    // MARK: - library dispatch

    public func library(_ args: [String]) async throws -> Any {
        // The shared dispatcher routes both `library` and `track` here.
        if args.first == "track" { return try await track(args) }
        let rest = Array(args.dropFirst())
        guard let verb = rest.first else {
            throw ControlError.invalid(
                "library needs a subcommand: \(Self.libraryHelp.joined(separator: "; "))")
        }
        let tail = Array(rest.dropFirst())
        switch verb {
        case "list": return try await libraryList(tail, searchVerb: false)
        case "search": return try await libraryList(tail, searchVerb: true)
        case "import": return try libraryImport(tail)
        case "categories": return libraryCategories()
        case "folders": return libraryFolders()
        case "missing": return try await libraryMissing(tail)
        case "stats": return libraryStats()
        case "rescan": return try await libraryRescan(tail)
        case "remove": return try await libraryRemove(tail)
        default:
            throw ControlError.invalid("unknown library subcommand \"\(verb)\"")
        }
    }

    // MARK: - library list / search / missing

    private func libraryList(_ args: [String], searchVerb: Bool) async throws -> Any {
        let parsed = try LibraryControlArgs(
            args,
            valueFlags: [
                "search", "category", "standard", "folder", "min-duration", "max-duration", "sort",
                "limit", "offset",
            ])
        if parsed.has("inspected"), parsed.has("uninspected") {
            throw ControlError.invalid("--inspected and --uninspected cannot be combined")
        }
        var query = parsed.value("search")
        if searchVerb {
            let words = parsed.positionals.joined(separator: " ").trimmingCharacters(
                in: .whitespaces)
            if !words.isEmpty { query = words }
        } else if !parsed.positionals.isEmpty {
            throw ControlError.invalid("library list takes no positional arguments (use --search)")
        }
        let limit = try parsed.intValue("limit")
        let offset = try parsed.intValue("offset") ?? 0
        guard offset >= 0 else { throw ControlError.invalid("--offset must be >= 0") }
        if let limit, limit <= 0 { throw ControlError.invalid("--limit must be > 0") }
        let minDuration = try parsed.doubleValue("min-duration")
        let maxDuration = try parsed.doubleValue("max-duration")
        if let minDuration, let maxDuration, minDuration > maxDuration {
            throw ControlError.invalid("--min-duration must be <= --max-duration")
        }
        let sortKey = parsed.value("sort") ?? "added"
        guard ["title", "added", "duration"].contains(sortKey) else {
            throw ControlError.invalid("--sort expects title|added|duration, got \"\(sortKey)\"")
        }

        var entries = vm.library.entries
        if let categoryRaw = parsed.value("category") ?? parsed.value("standard") {
            let wanted = try Self.libraryCategory(from: categoryRaw)
            entries = entries.filter {
                Self.libraryEffectiveCategory(of: $0, override: vm.standardOverride(for: $0.item))
                    == wanted
            }
        }
        if let folder = parsed.value("folder") {
            entries = entries.filter {
                $0.folderName.localizedCaseInsensitiveCompare(folder) == .orderedSame
            }
        }
        if parsed.has("missing") {
            entries = entries.filter { vm.library.isMissing($0) }
        }
        if parsed.has("inspected") { entries = entries.filter(\.inspected) }
        if parsed.has("uninspected") { entries = entries.filter { !$0.inspected } }
        if minDuration != nil || maxDuration != nil {
            entries = entries.filter { entry in
                guard let duration = entry.durationSeconds else { return false }
                if let minDuration, duration < minDuration { return false }
                if let maxDuration, duration > maxDuration { return false }
                return true
            }
        }
        if let query, !query.isEmpty {
            let needle = query.lowercased()
            entries = entries.filter { entry in
                entry.item.title.lowercased().contains(needle)
                    || entry.item.fallbackPath.lowercased().contains(needle)
                    || entry.folderName.lowercased().contains(needle)
            }
        }

        switch sortKey {
        case "title":
            entries.sort {
                let order = $0.item.title.localizedStandardCompare($1.item.title)
                return order != .orderedSame
                    ? order == .orderedAscending : $0.id.uuidString < $1.id.uuidString
            }
        case "duration":
            entries.sort {
                switch ($0.durationSeconds, $1.durationSeconds) {
                case (let lhs?, let rhs?): return lhs < rhs
                case (nil, _?): return false
                case (_?, nil): return true
                case (nil, nil): return $0.id.uuidString < $1.id.uuidString
                }
            }
        default:
            break  // library (insertion) order == added order
        }
        if parsed.has("desc") { entries.reverse() }

        let total = entries.count
        let page = Array(entries.dropFirst(offset).prefix(limit ?? .max))
        var out: [String: Any] = [
            "count": total,
            "offset": offset,
            "entries": page.enumerated().map { index, entry in
                controlLibraryEntryDict(
                    entry, index: offset + index + 1, missing: vm.library.isMissing(entry))
            },
        ]
        if let limit { out["limit"] = limit }
        return out
    }

    private func libraryMissing(_ args: [String]) async throws -> Any {
        let parsed = try LibraryControlArgs(args, valueFlags: ["limit", "offset"])
        guard parsed.positionals.isEmpty else {
            throw ControlError.invalid("library missing takes flags only")
        }
        let limit = try parsed.intValue("limit")
        let offset = try parsed.intValue("offset") ?? 0
        guard offset >= 0 else { throw ControlError.invalid("--offset must be >= 0") }
        if let limit, limit <= 0 { throw ControlError.invalid("--limit must be > 0") }
        vm.library.refreshMissingAsync()
        _ = await vm.library.waitForResolutionRefresh()
        let missing = vm.library.entries.filter { vm.library.isMissing($0) }
        let page = Array(missing.dropFirst(offset).prefix(limit ?? .max))
        var out: [String: Any] = [
            "count": missing.count,
            "offset": offset,
            "entries": page.enumerated().map { index, entry in
                controlLibraryEntryDict(
                    entry, index: offset + index + 1, missing: true)
            },
        ]
        if let limit { out["limit"] = limit }
        return out
    }

    // MARK: - library import

    private func libraryImport(_ args: [String]) throws -> Any {
        let parsed = try LibraryControlArgs(args, valueFlags: [])
        guard !parsed.positionals.isEmpty else {
            throw ControlError.invalid("library import needs at least one file or folder path")
        }
        let recursive = parsed.has("recursive")
        var expanded: [URL] = []
        var errors: [String] = []
        let fm = FileManager.default
        for rawPath in parsed.positionals {
            let url = URL(fileURLWithPath: rawPath).standardizedFileURL
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: url.path, isDirectory: &isDir) else {
                errors.append("\(url.path): not found")
                continue
            }
            if isDir.boolValue {
                if recursive {
                    expanded.append(contentsOf: MIDIFileIntake.midiFiles(in: [url]))
                } else {
                    let children =
                        (try? fm.contentsOfDirectory(
                            at: url, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]))
                        ?? []
                    expanded.append(
                        contentsOf: children.filter { MIDIFileIntake.isMIDI($0) }.sorted {
                            $0.path < $1.path
                        })
                }
            } else if MIDIFileIntake.isMIDI(url) {
                expanded.append(url)
            } else {
                errors.append("\(url.path): not a MIDI file")
            }
        }
        var seen = Set<String>()
        expanded = expanded.filter { seen.insert($0.standardizedFileURL.path).inserted }

        let beforeIDs = Set(vm.library.entries.map(\.id))
        let added = vm.library.add(urls: expanded)
        let newEntries = vm.library.entries.filter { !beforeIDs.contains($0.id) }
        if added > 0 { vm.refreshSynthCatalog() }
        return [
            "added": added,
            "skipped": max(0, expanded.count - added),
            "recursive": recursive,
            "entries": newEntries.enumerated().map { index, entry in
                controlLibraryEntryDict(entry, index: index + 1, missing: false)
            },
            "errors": errors,
        ] as [String: Any]
    }

    // MARK: - library categories / folders / stats

    private func libraryCategories() -> Any {
        var counts: [SynthCategory: Int] = [:]
        for entry in vm.library.entries {
            let category = Self.libraryEffectiveCategory(
                of: entry, override: vm.standardOverride(for: entry.item))
            counts[category, default: 0] += 1
        }
        let ordered = SynthCategory.primaryCategories + [.unidentified]
        return [
            "total": vm.library.entries.count,
            "categories": ordered.map { category -> [String: Any] in
                [
                    "category": category.rawValue,
                    "title": category.title,
                    "count": counts[category, default: 0],
                ]
            },
        ] as [String: Any]
    }

    private func libraryFolders() -> Any {
        var counts: [String: Int] = [:]
        for entry in vm.library.entries { counts[entry.folderName, default: 0] += 1 }
        return [
            "folders": counts.keys.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
                .map { name -> [String: Any] in
                    ["folder": name, "count": counts[name] ?? 0]
                }
        ] as [String: Any]
    }

    private func libraryStats() -> Any {
        let entries = vm.library.entries
        var out: [String: Any] = [
            "total": entries.count,
            "inspected": entries.filter(\.inspected).count,
            "uninspected": entries.filter { !$0.inspected }.count,
            "missing": entries.filter { vm.library.isMissing($0) }.count,
        ]
        let durations = entries.compactMap(\.durationSeconds)
        if !durations.isEmpty { out["totalDurationSeconds"] = durations.reduce(0, +) }
        return out
    }

    // MARK: - library rescan / remove

    private func libraryRescan(_ args: [String]) async throws -> Any {
        let parsed = try LibraryControlArgs(args, valueFlags: [])
        let scanAll = parsed.has("all") || (parsed.positionals.isEmpty && !parsed.has("all"))
        var targets: [LibraryEntry] = []
        var errors: [String] = []
        if scanAll {
            targets = vm.library.entries
        } else {
            for id in parsed.positionals { targets.append(try track(id)) }
        }
        var urls: [URL] = []
        var rescannedEntries: [LibraryEntry] = []
        for entry in targets {
            if let url = controlLibraryResolvedURL(entry) {
                urls.append(url)
                rescannedEntries.append(entry)
            } else {
                errors.append("\(entry.item.fallbackPath): file is missing, skipped")
            }
        }
        if !urls.isEmpty { vm.library.reinspect(urls: urls) }
        var out: [String: Any] = [
            "rescanning": urls.count,
            "entries": rescannedEntries.enumerated().map { index, entry in
                controlLibraryEntryDict(entry, index: index + 1, missing: false)
            },
            "errors": errors,
        ]
        if parsed.has("wait") {
            out["inspected"] = await vm.library.waitForInspection()
            vm.refreshSynthCatalog()
        }
        return out
    }

    private func libraryRemove(_ args: [String]) async throws -> Any {
        let parsed = try LibraryControlArgs(args, valueFlags: [])
        guard parsed.has("yes") else {
            throw ControlError.confirmation(
                "library remove drops library index entries (the audio files are not deleted); pass --yes to confirm"
            )
        }
        var targets: [LibraryEntry] = []
        var seen = Set<UUID>()
        func addTarget(_ entry: LibraryEntry) {
            if seen.insert(entry.id).inserted { targets.append(entry) }
        }
        if parsed.has("all") { vm.library.entries.forEach(addTarget) }
        if parsed.has("missing") {
            vm.library.refreshMissingAsync()
            _ = await vm.library.waitForResolutionRefresh()
            vm.library.entries.filter { vm.library.isMissing($0) }.forEach(addTarget)
        }
        for id in parsed.positionals { addTarget(try track(id)) }
        guard !targets.isEmpty else {
            throw ControlError.invalid("library remove needs track IDs, --missing, or --all")
        }
        let removedDicts = targets.enumerated().map { index, entry in
            controlLibraryEntryDict(
                entry, index: index + 1, missing: vm.library.isMissing(entry))
        }
        vm.library.remove(ids: Set(targets.map(\.id)))
        vm.refreshSynthCatalog()
        return [
            "removed": targets.count,
            "ids": targets.map { $0.id.uuidString },
            "entries": removedDicts,
            "filesDeleted": false,
        ] as [String: Any]
    }

    // MARK: - Shared helpers (also used by the track handlers)

    /// Effective category: per-song override > detected standard / PLAY5
    /// container (via `SynthTrackCatalog.category`), mirroring the GUI.
    static func libraryEffectiveCategory(of entry: LibraryEntry, override: MIDIStandard?)
        -> SynthCategory
    {
        SynthTrackCatalog.category(for: entry.item, inspected: entry, standardOverride: override)
    }

    static func libraryCategory(from raw: String) throws -> SynthCategory {
        let category = SynthCategory.parse(raw)
        if category == .unidentified,
            raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() != "unidentified"
        {
            throw ControlError.invalid(
                "unknown category \"\(raw)\" (mt32|gs|xg|gm2|gm|play5|unidentified)")
        }
        return category
    }

    /// Detected standard by the engine's priority order (first match wins);
    /// nil for PLAY5/DK4 containers and unscanned rows.
    static func libraryDetectedStandard(_ standards: [String], container: SongContainer?)
        -> MIDIStandard?
    {
        if container?.isOPNA == true { return nil }
        let detected = Set(standards.compactMap { MIDIStandard(rawValue: $0) })
        return MIDIStandard.priorityOrder.first { detected.contains($0) }
    }

    /// Parses a CLI standard value: `mt32|gs|xg|gm2|gm|gm1`, plus
    /// `auto|clear|none|default` meaning "no per-song override".
    static func libraryParseStandard(_ raw: String) throws -> MIDIStandard? {
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "auto", "clear", "none", "default": return nil
        case "mt32", "mt-32": return .mt32
        case "gs": return .gs
        case "xg": return .xg
        case "gm2": return .gm2
        case "gm1", "gm": return .gm1
        case "play5":
            throw ControlError.invalid("PLAY5/OPNA songs have no MIDI standard override")
        default:
            throw ControlError.invalid("unknown standard \"\(raw)\" (mt32|gs|xg|gm2|gm|gm1|auto)")
        }
    }

    static func libraryStandardDict(_ standard: MIDIStandard?) -> Any {
        standard?.rawValue ?? NSNull()
    }
}

extension PlayerControlService {

    /// JSON dict for one library row. `index` is the 1-based position in the
    /// returned list (display only; always address tracks by UUID `id`).
    ///
    /// Routing: a library row has no stored routing apart from its item's
    /// own routing and the per-file defaults, both of which
    /// `vm.cachedRouting(for:)` folds together (synth catalog by item
    /// UUID, then the item's routing, then the path-keyed caches) as a
    /// pure cache read. The row therefore never hashes a file, and rows
    /// for identical-content files at different paths stay independent.
    /// That cached routing is the row's specified routing as well as its
    /// effective one (mirroring the GUI library rows and the
    /// `track source` / `track standard` library states): automatic
    /// means nothing is specified, reported as null like a legacy
    /// playlist row, while the effective fields still resolve to
    /// automatic. `playbackSource` mirrors the specified source: the
    /// source id when one is specified, otherwise null.
    func controlLibraryEntryDict(
        _ entry: LibraryEntry, index: Int, missing: Bool
    ) -> [String: Any] {
        let routing = vm.cachedRouting(for: entry.item)
        let specified: ItemRouting? = routing == .automatic ? nil : routing
        let kind: Any
        switch specified {
        case .automatic: kind = "automatic"
        case .standard: kind = "standard"
        case .source: kind = "source"
        case nil: kind = NSNull()
        }
        var dict: [String: Any] = [
            "id": entry.id.uuidString,
            "itemId": entry.item.id.uuidString,
            "index": index,
            "title": entry.item.title,
            "path": entry.item.fallbackPath,
            "folder": entry.folderName,
            "inspected": entry.inspected,
            "missing": missing,
            "standards": entry.standards,
            "category": Self.libraryEffectiveCategory(of: entry, override: routing.standard)
                .rawValue,
            "routing": specified.map { controlRoutingDict($0) } ?? NSNull(),
            "routingKind": kind,
            "specifiedStandard": specified?.standard?.rawValue ?? NSNull(),
            "specifiedPlaybackSource": specified?.source ?? NSNull(),
            "effectiveRouting": controlRoutingDict(routing),
            "effectiveStandard": routing.standard?.rawValue ?? NSNull(),
            "effectivePlaybackSource": routing.source ?? NSNull(),
            "playbackSource": specified?.source ?? NSNull(),
            "addedAt": entry.addedAt.ISO8601Format(),
        ]
        if let format = entry.formatDescription { dict["format"] = format }
        if let container = entry.container {
            dict["container"] = controlLibraryContainerName(container)
        }
        if let duration = entry.durationSeconds { dict["durationSeconds"] = duration }
        if let segments = entry.segmentCount { dict["segmentCount"] = segments }
        return dict
    }
}

func controlLibraryContainerName(_ container: SongContainer) -> String {
    switch container {
    case .smf: return "smf"
    case .rmi: return "rmi"
    case .play5: return "play5"
    case .dk4: return "dk4"
    }
}

/// Live URL for an entry (bookmark first, then fallback path); nil = missing.
func controlLibraryResolvedURL(_ entry: LibraryEntry) -> URL? {
    BookmarkResolver.resolve(entry.item).url
}
