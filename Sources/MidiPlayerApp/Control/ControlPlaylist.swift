// SPDX-License-Identifier: GPL-3.0-or-later
// `playlist` control domain: full saved-playlist CRUD through the live
// PlaylistStore / QueueCoordinator (same GUI state, no second pathway).
// Play-replace and every destructive edit are gated: a non-empty or dirty
// queue is never replaced without --yes, and playlist/item deletion,
// clearing, and M3U overwrite always require --yes.

import Foundation

private struct PLParsedArgs {
    var positionals: [String] = []
    var flags: Set<String> = []
    /// Flag name -> values in order (--track/--path repeat; single-value
    /// flags keep the last occurrence via `single(_:)`).
    var values: [String: [String]] = [:]
    var yes = false

    func has(_ flag: String) -> Bool { flags.contains(flag) }
    func single(_ flag: String) -> String? { values[flag]?.last }
    func all(_ flag: String) -> [String] { values[flag] ?? [] }
}

extension PlayerControlService {

    public static var playlistHelp: [String] {
        [
            "playlist list [--search <text>]",
            "playlist show <playlist-id|index|name>",
            "playlist create <name...> [--track <library-track-id>]... [--path <file-or-folder>]... [--from-queue]",
            "playlist rename <playlist> <new-name...>",
            "playlist duplicate <playlist>",
            "playlist delete <playlist> --yes",
            "playlist restore [--file <playlist-json-path>]",
            "playlist add <playlist> [--path <file-or-folder>]... [--track <library-track-id>]...",
            "playlist remove <playlist> <track-index|item-id> [...] --yes",
            "playlist clear <playlist> --yes",
            "playlist move <playlist> <from-index> <to-index>",
            "playlist move-list <from-index> <to-index>",
            "playlist play <playlist> [--index <1-based-track>] [--yes]",
            "playlist play-track <playlist> <track-index|item-id> [--yes]",
            "playlist append-to-queue <playlist> [track-index|item-id]",
            "playlist relink <playlist> <track-index|item-id> --path <absolute-file>",
            "playlist relink <playlist> --path <absolute-directory>   (batch-relink missing tracks by filename)",
            "playlist skip <playlist> on|off|inherit [--threshold <seconds>]",
            "playlist export <playlist> --output <absolute.m3u8> [--yes]",
            "playlist import --path <absolute.m3u8> [--name <name>] [--into <playlist>]",
            "playlist folder list",
            "playlist folder create <name...> [--parent <uuid>]",
            "playlist folder rename <uuid> <name...>",
            "playlist folder delete <uuid> --mode flatten|delete",
            "playlist folder play <uuid> [--yes]",
            "playlist move-to-folder <playlist> --folder <uuid>|--root",
        ]
    }

    /// Entry point. `args` includes the leading "playlist" token.
    public func playlist(_ args: [String]) async throws -> Any {
        let tail = Array(args.dropFirst())
        guard !tail.isEmpty else { return plListOutput(search: nil) }
        let sub = tail[0]
        let rest = Array(tail.dropFirst())
        switch sub {
        case "list", "ls":
            let p = try plParse(rest, valueFlags: ["search"])
            guard p.positionals.isEmpty else {
                throw ControlError.invalid("playlist list takes no positional arguments")
            }
            return plListOutput(search: p.single("search"))
        case "show", "get", "items":
            let p = try plParse(rest, valueFlags: [])
            let ref = try plOneRef(p, usage: "playlist show <playlist>")
            let doc = try plDocument(ref)
            return plDocDict(doc)
        case "create":
            return try await plCreate(rest)
        case "rename":
            let p = try plParse(rest, valueFlags: [])
            guard p.positionals.count >= 2 else {
                throw ControlError.invalid("playlist rename requires <playlist> <new-name...>")
            }
            let summary = try plResolve(p.positionals[0])
            let newName = p.positionals.dropFirst().joined(separator: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !newName.isEmpty else {
                throw ControlError.invalid("new playlist name must not be empty")
            }
            guard plQC.renamePlaylist(id: summary.id, to: newName) else {
                throw ControlError.failed("could not rename playlist \(summary.id.uuidString)")
            }
            return plDocDict(try plDocument(summary.id.uuidString))
        case "duplicate":
            let p = try plParse(rest, valueFlags: [])
            let summary = try plResolve(try plOneRef(p, usage: "playlist duplicate <playlist>"))
            guard let copy = plQC.duplicatePlaylist(id: summary.id) else {
                throw ControlError.notFound("playlist \(summary.id.uuidString) not found")
            }
            var out = plDocDict(copy)
            out["sourceId"] = summary.id.uuidString
            return out
        case "delete", "rm":
            let p = try plParse(rest, valueFlags: [])
            let summary = try plResolve(try plOneRef(p, usage: "playlist delete <playlist>"))
            try plRequireYes(p, "deleting playlist \"\(summary.name)\"")
            let doc = try plDocument(summary.id.uuidString)
            plQC.deletePlaylist(id: summary.id)
            guard plStore.loadDocument(id: summary.id) == nil else {
                throw ControlError.failed("could not delete playlist \(summary.id.uuidString)")
            }
            var out = plDocDict(doc)
            out["deleted"] = true
            return out
        case "restore":
            return try plRestore(rest)
        case "add", "add-tracks", "add-files":
            return try plAdd(rest)
        case "remove-items", "remove-track", "remove":
            return try plRemoveItems(rest)
        case "clear":
            let p = try plParse(rest, valueFlags: [])
            let summary = try plResolve(try plOneRef(p, usage: "playlist clear <playlist>"))
            try plRequireYes(p, "removing every track from playlist \"\(summary.name)\"")
            let doc = try plDocument(summary.id.uuidString)
            plQC.removeItemsFromPlaylist(ids: Set(doc.items.map(\.id)), listID: summary.id)
            var out = plDocDict(try plDocument(summary.id.uuidString))
            out["removed"] = doc.items.count
            return out
        case "move":
            let p = try plParse(rest, valueFlags: [])
            guard p.positionals.count == 3 else {
                throw ControlError.invalid(
                    "playlist move requires <playlist> <from-index> <to-index>")
            }
            let summary = try plResolve(p.positionals[0])
            let doc = try plDocument(summary.id.uuidString)
            let (from0, toOffset) = try plMoveOffsets(
                from: p.positionals[1], to: p.positionals[2], count: doc.items.count)
            plQC.movePlaylistItems(
                from: IndexSet(integer: from0), to: toOffset, in: summary.id)
            return plDocDict(try plDocument(summary.id.uuidString))
        case "move-list", "reorder":
            let p = try plParse(rest, valueFlags: [])
            guard p.positionals.count == 2 else {
                throw ControlError.invalid("playlist move-list requires <from-index> <to-index>")
            }
            let (from0, toOffset) = try plMoveOffsets(
                from: p.positionals[0], to: p.positionals[1], count: plStore.summaries.count)
            plStore.moveSummaries(from: IndexSet(integer: from0), to: toOffset)
            return plListOutput(search: nil)
        case "play":
            let p = try plParse(rest, valueFlags: ["index"])
            guard p.positionals.count == 1 || p.positionals.count == 2 else {
                throw ControlError.invalid(
                    "playlist play requires <playlist> [--index <1-based-track>]")
            }
            let summary = try plResolve(p.positionals[0])
            let doc = try plDocument(summary.id.uuidString)
            var atIndex: Int? = nil
            if let token = p.single("index") {
                atIndex = try plTrackIndex(doc, token)
            } else if p.positionals.count == 2 {
                atIndex = try plTrackIndex(doc, p.positionals[1])
            }
            return try await plPlay(doc, atIndex: atIndex, yes: p.yes, operation: "play playlist")
        case "play-track":
            let p = try plParse(rest, valueFlags: [])
            guard p.positionals.count == 2 else {
                throw ControlError.invalid(
                    "playlist play-track requires <playlist> <track-index|item-id>")
            }
            let summary = try plResolve(p.positionals[0])
            let doc = try plDocument(summary.id.uuidString)
            let index = try plTrackIndex(doc, p.positionals[1])
            return try await plPlay(doc, atIndex: index, yes: p.yes, operation: "play track")
        case "append-to-queue", "append":
            return try plAppendToQueue(rest)
        case "relink":
            return try plRelink(rest)
        case "skip", "set-skip":
            return try plSkip(rest)
        case "export", "export-m3u":
            return try plExport(rest)
        case "import", "import-m3u":
            return try plImport(rest)
        case "folder":
            return try await plFolder(rest)
        case "move-to-folder":
            return try plMoveToFolder(rest)
        default:
            throw ControlError.invalid("unknown playlist subcommand \"\(sub)\"")
        }
    }

    // MARK: - Shortcuts

    private var plStore: PlaylistStore { vm.playlistStore }
    private var plQC: QueueCoordinator { vm.queueCoordinator }

    // MARK: - Argument parsing

    private func plParse(
        _ tokens: [String], valueFlags: [String], boolFlags: [String] = []
    ) throws -> PLParsedArgs {
        var parsed = PLParsedArgs()
        var i = tokens.startIndex
        while i < tokens.endIndex {
            let token = tokens[i]
            i += 1
            guard token.hasPrefix("--") else {
                parsed.positionals.append(token)
                continue
            }
            let body = String(token.dropFirst(2))
            let name: String
            var inlineValue: String? = nil
            if let eq = body.firstIndex(of: "=") {
                name = String(body[..<eq])
                inlineValue = String(body[body.index(after: eq)...])
            } else {
                name = body
            }
            if name == "yes" || boolFlags.contains(name) {
                guard inlineValue == nil else {
                    throw ControlError.invalid("--\(name) takes no value")
                }
                if name == "yes" { parsed.yes = true }
                parsed.flags.insert(name)
                continue
            }
            guard valueFlags.contains(name) else {
                throw ControlError.invalid("unknown flag --\(name)")
            }
            let value: String
            if let inlineValue {
                value = inlineValue
            } else {
                guard i < tokens.endIndex else {
                    throw ControlError.invalid("--\(name) requires a value")
                }
                value = tokens[i]
                i += 1
            }
            parsed.flags.insert(name)
            parsed.values[name, default: []].append(value)
        }
        return parsed
    }

    private func plOneRef(_ p: PLParsedArgs, usage: String) throws -> String {
        guard p.positionals.count == 1 else {
            throw ControlError.invalid("\(usage): expected exactly one playlist argument")
        }
        return p.positionals[0]
    }

    private func plRequireYes(_ p: PLParsedArgs, _ action: String) throws {
        guard p.yes else {
            throw ControlError.confirmation("\(action) is destructive; pass --yes to confirm")
        }
    }

    /// Converts CLI 1-based from/to into SwiftUI `move(fromOffsets:toOffset:)`.
    private func plMoveOffsets(from: String, to: String, count: Int) throws -> (
        from0: Int, toOffset: Int
    ) {
        guard let from1 = Int(from), let to1 = Int(to) else {
            throw ControlError.invalid(
                "move indexes must be integers, got \"\(from)\" and \"\(to)\"")
        }
        guard count > 0, (1...count).contains(from1), (1...count).contains(to1) else {
            throw ControlError.invalid(
                "move indexes must be within 1...\(count), got \(from1) -> \(to1)")
        }
        let from0 = from1 - 1
        let to0 = to1 - 1
        return (from0, from0 < to0 ? to0 + 1 : to0)
    }

    // MARK: - Resolution

    /// Accepts a stable playlist UUID, a 1-based index into `list` order, or a
    /// unique exact playlist name.
    private func plResolve(_ ref: String) throws -> PlaylistSummary {
        let summaries = plStore.summaries
        if let id = UUID(uuidString: ref) {
            if let hit = summaries.first(where: { $0.id == id }) { return hit }
            throw ControlError.notFound("playlist \(ref) not found")
        }
        if let index = Int(ref) {
            guard index >= 1, index <= summaries.count else {
                throw ControlError.notFound(
                    "playlist index \(index) out of range (1...\(summaries.count))")
            }
            return summaries[index - 1]
        }
        let exact = summaries.filter { $0.name == ref }
        if exact.count == 1 { return exact[0] }
        if exact.count > 1 {
            throw ControlError.invalid(
                "playlist name \"\(ref)\" is ambiguous; use its id or list index")
        }
        let folded = summaries.filter { $0.name.lowercased() == ref.lowercased() }
        if folded.count == 1 { return folded[0] }
        if folded.count > 1 {
            throw ControlError.invalid(
                "playlist name \"\(ref)\" is ambiguous; use its id or list index")
        }
        throw ControlError.notFound("playlist \"\(ref)\" not found")
    }

    private func plDocument(_ ref: String) throws -> PlaylistDocument {
        let summary = try plResolve(ref)
        return try plDocument(summary: summary)
    }

    private func plDocument(summary: PlaylistSummary) throws -> PlaylistDocument {
        if let doc = plStore.loadDocument(id: summary.id) { return doc }
        if summary.isUnreadable || summary.needsUpdate {
            throw ControlError.failed(
                "playlist \"\(summary.name)\" is unreadable or needs an app update")
        }
        throw ControlError.notFound("playlist \(summary.id.uuidString) not found")
    }

    /// 1-based track indexes in the CLI; item UUIDs also accepted.
    private func plTrackIndex(_ doc: PlaylistDocument, _ ref: String) throws -> Int {
        if let id = UUID(uuidString: ref) {
            if let hit = doc.items.firstIndex(where: { $0.id == id }) { return hit + 1 }
            throw ControlError.notFound("track \(ref) not found in playlist \"\(doc.name)\"")
        }
        guard let index = Int(ref) else {
            throw ControlError.invalid(
                "track reference \"\(ref)\" must be a 1-based index or an item id")
        }
        guard index >= 1, index <= doc.items.count else {
            throw ControlError.notFound(
                "track index \(index) out of range (1...\(doc.items.count)) in playlist \"\(doc.name)\""
            )
        }
        return index
    }

    private func plItem(_ doc: PlaylistDocument, _ ref: String) throws -> PlaylistItem {
        doc.items[try plTrackIndex(doc, ref) - 1]
    }

    // MARK: - Output shaping (JSONSerialization-safe: no Swift optionals)

    private func plOpt(_ value: Double?) -> Any {
        guard let value, value.isFinite else { return NSNull() }
        return value
    }

    private func plOpt(_ value: String?) -> Any {
        guard let value else { return NSNull() }
        return value
    }

    private func plDate(_ date: Date) -> String {
        PlaylistDocument.iso8601.string(from: date)
    }

    private func plSummaryDict(_ s: PlaylistSummary) -> [String: Any] {
        [
            "id": s.id.uuidString,
            "name": s.name,
            "count": s.count,
            "modifiedAt": plDate(s.modifiedAt),
            "isUnreadable": s.isUnreadable,
            "needsUpdate": s.needsUpdate,
            "parentFolderID": s.parentFolderID?.uuidString ?? NSNull(),
        ]
    }

    private func plItemDict(
        _ item: PlaylistItem, index1: Int, library: [String: LibraryEntry]
    ) -> [String: Any] {
        let resolved = BookmarkResolver.resolve(item)
        let path = resolved.url?.path ?? item.fallbackPath
        let entry =
            library[SynthTrackCatalog.key(for: item)]
            ?? (path == item.fallbackPath ? nil : library[SynthTrackCatalog.normalizedPath(path)])
        let category = SynthTrackCatalog.category(
            for: item, inspected: entry, standardOverride: vm.standardOverride(for: item))
        var row: [String: Any] = [
            "index": index1,
            "id": item.id.uuidString,
            "title": item.title,
            "path": path,
            "fallbackPath": item.fallbackPath,
            "missing": plStore.isMissing(item),
            "durationSec": plOpt(item.durationSec),
            "standard": plOpt(item.standard),
            "category": category.rawValue,
        ]
        // The row's own UUID is "id" above; expose its specified routing
        // (and the effective one for legacy rows) alongside it.
        for (key, value) in controlRoutingFields(for: item) { row[key] = value }
        if let duration = entry?.durationSeconds, duration.isFinite {
            row["durationSeconds"] = duration
        }
        if let format = entry?.formatDescription { row["format"] = format }
        if let container = entry?.container {
            row["container"] = controlLibraryContainerName(container)
        }
        return row
    }

    private func plDocDict(_ doc: PlaylistDocument) -> [String: Any] {
        plStore.refreshMissing(for: doc.items)
        let library = doc.items.isEmpty ? [:] : vm.library.entriesByNormalizedPath()
        let skip: Any
        if let pref = doc.shortTrackSkip {
            skip =
                ["enabled": pref.enabled, "thresholdSeconds": pref.thresholdSeconds]
                as [String: Any]
        } else {
            skip = NSNull()
        }
        return [
            "id": doc.id.uuidString,
            "name": doc.name,
            "count": doc.items.count,
            "createdAt": plDate(doc.createdAt),
            "modifiedAt": plDate(doc.modifiedAt),
            "schemaVersion": doc.schemaVersion,
            "parentFolderID": doc.parentFolderID?.uuidString ?? NSNull(),
            "shortTrackSkip": skip,
            "items": doc.items.enumerated().map {
                plItemDict($0.element, index1: $0.offset + 1, library: library)
            },
        ]
    }

    private func plListOutput(search: String?) -> [String: Any] {
        var summaries = plStore.summaries
        if let search, !search.isEmpty {
            summaries = summaries.filter {
                $0.name.localizedCaseInsensitiveContains(search)
            }
        }
        return [
            "ok": true,
            "playlists": summaries.map(plSummaryDict),
            "count": summaries.count,
            "corruptNames": plStore.corruptNames,
            "needsUpdateNames": plStore.needsUpdateNames,
        ]
    }

    // MARK: - Create / add item collection

    /// Expands file/folder paths (folders recurse, MIDI files only, in intake
    /// order). Every path must exist; a path yielding no MIDI file is an error.
    private func plItems(fromPaths pathTokens: [String]) throws -> [PlaylistItem] {
        var urls: [URL] = []
        for token in pathTokens {
            let url = plURL(token)
            guard FileManager.default.fileExists(atPath: url.path) else {
                throw ControlError.notFound("no such file or folder: \(url.path)")
            }
            let expanded = MIDIFileIntake.midiFiles(in: [url])
            guard !expanded.isEmpty else {
                throw ControlError.failed("no MIDI files found at \(url.path)")
            }
            urls.append(contentsOf: expanded)
        }
        return urls.map { plStore.makeItem(for: $0) }
    }

    private func plURL(_ token: String) -> URL {
        let expanded = (token as NSString).expandingTildeInPath
        return URL(fileURLWithPath: expanded)
    }

    private func plCollect(trackTokens: [String], pathTokens: [String]) throws -> [PlaylistItem] {
        var items: [PlaylistItem] = []
        if !pathTokens.isEmpty {
            // Index paths in the library first, mirroring the GUI intake path.
            let urls = pathTokens.map(plURL)
            vm.library.add(urls: urls)
            items.append(contentsOf: try plItems(fromPaths: pathTokens))
        }
        for token in trackTokens {
            items.append(try track(token).item)
        }
        // No dedupe: the same file may be added repeatedly, and every
        // occurrence is an independent row (the store/queue assign fresh
        // UUIDs per occurrence, routing preserved), mirroring the GUI.
        return items
    }

    // MARK: - Subcommands

    private func plCreate(_ tokens: [String]) async throws -> Any {
        let p = try plParse(tokens, valueFlags: ["track", "path"], boolFlags: ["from-queue"])
        let name = p.positionals.joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else {
            throw ControlError.invalid("playlist create requires a name")
        }
        let doc: PlaylistDocument
        if p.has("from-queue") {
            guard p.all("track").isEmpty, p.all("path").isEmpty else {
                throw ControlError.invalid("--from-queue cannot combine with --track/--path")
            }
            guard !plQC.queue.queue.isEmpty else {
                throw ControlError.failed("queue is empty; nothing to save as a playlist")
            }
            doc = plQC.saveQueueAsPlaylist(named: name)
        } else {
            let items = try plCollect(trackTokens: p.all("track"), pathTokens: p.all("path"))
            doc = plQC.createPlaylist(named: name, items: items)
        }
        guard plStore.summaries.contains(where: { $0.id == doc.id }) else {
            throw ControlError.failed("could not save the new playlist")
        }
        var out = plDocDict(doc)
        out["ok"] = true
        return out
    }

    private func plRestore(_ tokens: [String]) throws -> Any {
        let p = try plParse(tokens, valueFlags: ["file"])
        if let fileToken = p.single("file") {
            guard p.positionals.isEmpty else {
                throw ControlError.invalid("playlist restore --file takes no positional arguments")
            }
            let url = plURL(fileToken)
            guard FileManager.default.fileExists(atPath: url.path) else {
                throw ControlError.notFound("no such playlist file: \(url.path)")
            }
            let doc: PlaylistDocument
            do {
                doc = try JSONDecoder().decode(PlaylistDocument.self, from: Data(contentsOf: url))
            } catch {
                throw ControlError.failed("cannot decode playlist document at \(url.path)")
            }
            guard doc.schemaVersion <= 1 else {
                throw ControlError.failed(
                    "playlist document schema \(doc.schemaVersion) needs a newer app version")
            }
            plStore.restore(doc)
            vm.refreshSynthCatalog()
            var out = plDocDict(try plDocument(doc.id.uuidString))
            out["ok"] = true
            out["restored"] = true
            return out
        }
        // Undo the most recent GUI/CLI delete (same backing as the toast's 復原).
        guard let deleted = plQC.recentlyDeletedList else {
            throw ControlError.notFound("no recently deleted playlist to restore")
        }
        if !p.positionals.isEmpty {
            let ref = p.positionals[0]
            guard p.positionals.count == 1, ref == deleted.id.uuidString else {
                throw ControlError.notFound(
                    "only the most recently deleted playlist \(deleted.id.uuidString) can be restored this way; use --file for a saved document"
                )
            }
        }
        plQC.restoreDeletedList()
        var out = plDocDict(try plDocument(deleted.id.uuidString))
        out["ok"] = true
        out["restored"] = true
        return out
    }

    private func plAdd(_ tokens: [String]) throws -> Any {
        let p = try plParse(tokens, valueFlags: ["track", "path"])
        guard !p.positionals.isEmpty else {
            throw ControlError.invalid(
                "playlist add requires <playlist> [--path <file-or-folder>]... [--track <library-track>]..."
            )
        }
        let summary = try plResolve(p.positionals[0])
        _ = try plDocument(summary: summary)
        // Bare positionals after the playlist are treated as file paths.
        let pathTokens = p.all("path") + Array(p.positionals.dropFirst())
        guard !pathTokens.isEmpty || !p.all("track").isEmpty else {
            throw ControlError.invalid("playlist add requires at least one --path or --track")
        }
        let before = try plDocument(summary: summary)
        let items = try plCollect(trackTokens: p.all("track"), pathTokens: pathTokens)
        plQC.addItemsToPlaylist(items, listID: summary.id)
        let after = try plDocument(summary: summary)
        var out = plDocDict(after)
        out["ok"] = true
        out["added"] = after.items.count - before.items.count
        out["skippedDuplicates"] = max(items.count - (after.items.count - before.items.count), 0)
        return out
    }

    private func plRemoveItems(_ tokens: [String]) throws -> Any {
        let p = try plParse(tokens, valueFlags: [])
        guard p.positionals.count >= 2 else {
            throw ControlError.invalid(
                "playlist remove requires <playlist> <track-index|item-id> [...] --yes")
        }
        let summary = try plResolve(p.positionals[0])
        let doc = try plDocument(summary: summary)
        // Validate every reference before mutating anything.
        var ids = Set<UUID>()
        for ref in p.positionals.dropFirst() {
            ids.insert(try plItem(doc, ref).id)
        }
        try plRequireYes(p, "removing \(ids.count) track(s) from playlist \"\(doc.name)\"")
        let before = doc.items.count
        plQC.removeItemsFromPlaylist(ids: ids, listID: summary.id)
        let after = try plDocument(summary: summary)
        var out = plDocDict(after)
        out["ok"] = true
        out["removed"] = before - after.items.count
        return out
    }

    private func plPlay(
        _ doc: PlaylistDocument, atIndex: Int?, yes: Bool, operation: String
    ) async throws -> Any {
        guard !doc.items.isEmpty else {
            throw ControlError.failed("playlist \"\(doc.name)\" is empty")
        }
        let queue = plQC.queue
        // Never replace a live (let alone dirty/unsaved) queue silently: the
        // GUI would prompt, the CLI requires an explicit --yes instead.
        if !queue.queue.isEmpty || queue.isDirty {
            guard yes else {
                throw ControlError.confirmation(
                    queue.isDirty
                        ? "the queue has unsaved edits; pass --yes to discard them and \(operation)"
                        : "the queue is not empty; pass --yes to replace it and \(operation)")
            }
        }
        plStore.refreshMissing(for: doc.items)
        if let atIndex {
            await plQC.replaceQueueAndPlay(doc, at: atIndex - 1)
        } else {
            guard await plQC.startPlaylist(doc) else {
                throw ControlError.failed("No eligible track started in playlist \"\(doc.name)\"")
            }
        }
        var out: [String: Any] = [
            "ok": true,
            "played": true,
            "playlistId": doc.id.uuidString,
            "name": doc.name,
            "queueCount": plQC.queue.queue.count,
            "trackIndex": plQC.queue.currentIndex.map { $0 + 1 } ?? NSNull(),
        ]
        out["requestedIndex"] = atIndex.map { $0 as Any } ?? NSNull()
        return out
    }

    private func plAppendToQueue(_ tokens: [String]) throws -> Any {
        let p = try plParse(tokens, valueFlags: [])
        guard p.positionals.count == 1 || p.positionals.count == 2 else {
            throw ControlError.invalid(
                "playlist append-to-queue requires <playlist> [track-index|item-id]")
        }
        let summary = try plResolve(p.positionals[0])
        let doc = try plDocument(summary: summary)
        let before = plQC.queue.queue.count
        var trackIndex: Any = NSNull()
        if p.positionals.count == 2 {
            let item = try plItem(doc, p.positionals[1])
            guard BookmarkResolver.resolve(item).url != nil else {
                throw ControlError.failed(
                    "track \"\(item.title)\" is missing; relink it before queueing")
            }
            trackIndex = try plTrackIndex(doc, p.positionals[1])
            plQC.appendPlaylistTrackToQueue(item)
        } else {
            guard !doc.items.isEmpty else {
                throw ControlError.failed("playlist \"\(doc.name)\" is empty")
            }
            plQC.appendListToQueue(id: summary.id)
        }
        return [
            "ok": true,
            "playlistId": summary.id.uuidString,
            "name": doc.name,
            "trackIndex": trackIndex,
            "added": plQC.queue.queue.count - before,
            "queueCount": plQC.queue.queue.count,
        ] as [String: Any]
    }

    private func plRelinkOne(_ item: PlaylistItem, in listID: UUID, to url: URL) {
        // The queue holds an independent copy of this row (fresh UUID), so
        // matching queue rows by the list row's UUID never finds it. Hand
        // the list row itself to relinkQueueItem: it resolves the actual
        // queue copy (source list + mirror position) and preserves that
        // copy's id and routing, relinking the source list too when this
        // list is the queue source. It no-ops when the queue has no copy.
        plQC.relinkQueueItem(item, to: url)
        // Covers a target list that is not the queue source. Idempotent
        // with the relink above.
        plStore.relink(item, in: listID, to: url)
    }

    private func plRelink(_ tokens: [String]) throws -> Any {
        let p = try plParse(tokens, valueFlags: ["path"])
        guard !p.positionals.isEmpty else {
            throw ControlError.invalid(
                "playlist relink requires <playlist> <track-index|item-id> --path <absolute-file>")
        }
        let summary = try plResolve(p.positionals[0])
        let doc = try plDocument(summary: summary)
        var pathToken = p.single("path")
        if pathToken == nil, p.positionals.count >= 3 {
            pathToken = p.positionals[2]
        }
        guard let pathToken else {
            throw ControlError.invalid(
                "playlist relink requires --path <absolute-file-or-directory>")
        }
        let url = plURL(pathToken)
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) else {
            throw ControlError.notFound("no such file or folder: \(url.path)")
        }

        if p.positionals.count >= 2 {
            guard p.positionals.count == 2 || p.positionals.count == 3 else {
                throw ControlError.invalid(
                    "playlist relink requires <playlist> <track-index|item-id> --path <absolute-file>"
                )
            }
            guard !isDirectory.boolValue else {
                throw ControlError.invalid(
                    "relinking one track requires --path to be a file, not a folder")
            }
            let item = try plItem(doc, p.positionals[1])
            plRelinkOne(item, in: summary.id, to: url)
            let after = try plDocument(summary: summary)
            var out = plDocDict(after)
            out["ok"] = true
            out["relinked"] = item.id.uuidString
            out["path"] = url.path
            return out
        }

        // Batch mode: every missing track gets its same-named file from the folder.
        guard isDirectory.boolValue else {
            throw ControlError.invalid(
                "batch relink requires --path to be a directory (pass a track index to relink one file)"
            )
        }
        plStore.refreshMissing(for: doc.items)
        let missing = doc.items.filter { plStore.isMissing($0) }
        let candidates = BookmarkResolver.batchCandidates(missing: missing, in: url)
        for item in missing {
            if let candidate = candidates[item.id] {
                plRelinkOne(item, in: summary.id, to: candidate)
            }
        }
        let after = try plDocument(summary: summary)
        var out = plDocDict(after)
        out["ok"] = true
        out["relinkedCount"] = candidates.count
        out["missingBefore"] = missing.count
        return out
    }

    private func plSkip(_ tokens: [String]) throws -> Any {
        let p = try plParse(tokens, valueFlags: ["threshold"])
        guard p.positionals.count == 2 else {
            throw ControlError.invalid(
                "playlist skip requires <playlist> on|off|inherit [--threshold <seconds>]")
        }
        let summary = try plResolve(p.positionals[0])
        let doc = try plDocument(summary: summary)
        var threshold =
            doc.shortTrackSkip?.thresholdSeconds
            ?? ShortTrackSkipPreference.defaultThresholdSeconds
        if let token = p.single("threshold") {
            let lo = ShortTrackSkipPreference.minThresholdSeconds
            let hi = ShortTrackSkipPreference.maxThresholdSeconds
            guard let value = Int(token), value >= lo, value <= hi else {
                throw ControlError.invalid("--threshold must be an integer in \(lo)...\(hi)")
            }
            threshold = value
        }
        let preference: ShortTrackSkipPreference?
        switch p.positionals[1].lowercased() {
        case "on":
            preference = ShortTrackSkipPreference(enabled: true, thresholdSeconds: threshold)
        case "off":
            preference = ShortTrackSkipPreference(enabled: false, thresholdSeconds: threshold)
        case "inherit":
            guard !p.has("threshold") else {
                throw ControlError.invalid("--threshold does not apply to \"inherit\"")
            }
            preference = nil
        default:
            throw ControlError.invalid("playlist skip mode must be on, off, or inherit")
        }
        plStore.updateShortTrackSkip(preference, for: summary.id)
        if plQC.queue.sourceListID == summary.id {
            plQC.reloadShortTrackSkipCache()
            plQC.sessionSkip = nil
        }
        var out = plDocDict(try plDocument(summary: summary))
        out["ok"] = true
        return out
    }

    private func plExport(_ tokens: [String]) throws -> Any {
        let p = try plParse(tokens, valueFlags: ["output"])
        let summary = try plResolve(
            try plOneRef(p, usage: "playlist export <playlist> --output <file>"))
        let doc = try plDocument(summary: summary)
        guard let outputToken = p.single("output") else {
            throw ControlError.invalid("playlist export requires --output <absolute.m3u8>")
        }
        let url = plURL(outputToken)
        guard MIDIFileIntake.isPlaylist(url) else {
            throw ControlError.invalid("export output must end in .m3u or .m3u8: \(url.path)")
        }
        let parent = url.deletingLastPathComponent()
        guard FileManager.default.fileExists(atPath: parent.path) else {
            throw ControlError.notFound("export folder does not exist: \(parent.path)")
        }
        if FileManager.default.fileExists(atPath: url.path) {
            try plRequireYes(p, "overwriting \(url.path)")
        }
        do {
            try plStore.exportM3U(listID: summary.id, to: url)
        } catch {
            throw ControlError.failed(
                "could not export M3U to \(url.path): \(error.localizedDescription)")
        }
        let bytes =
            (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?
            .intValue ?? 0
        return [
            "ok": true,
            "playlistId": summary.id.uuidString,
            "name": doc.name,
            "path": url.path,
            "count": doc.items.count,
            "bytes": bytes,
        ] as [String: Any]
    }

    private func plImport(_ tokens: [String]) throws -> Any {
        let p = try plParse(tokens, valueFlags: ["path", "name", "into"])
        var pathToken = p.single("path")
        if pathToken == nil, !p.positionals.isEmpty {
            pathToken = p.positionals[0]
        }
        guard p.positionals.count <= 1, let pathToken else {
            throw ControlError.invalid(
                "playlist import requires --path <absolute.m3u8> [--name <name>] [--into <playlist>]"
            )
        }
        let url = plURL(pathToken)
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw ControlError.notFound("no such M3U file: \(url.path)")
        }
        guard MIDIFileIntake.isPlaylist(url) else {
            throw ControlError.invalid("import file must end in .m3u or .m3u8: \(url.path)")
        }
        // Pre-decode so an entry-less file fails without creating an empty list.
        guard let data = try? Data(contentsOf: url) else {
            throw ControlError.failed("could not read \(url.path)")
        }
        let decoded = M3UCodec.decode(
            M3UCodec.decodeText(from: data), baseDirectory: url.deletingLastPathComponent())
        guard !decoded.entries.isEmpty else {
            throw ControlError.failed("no tracks found in \(url.path)")
        }

        if let intoRef = p.single("into") {
            guard !p.has("name") else {
                throw ControlError.invalid(
                    "--name does not apply when importing --into an existing playlist")
            }
            let summary = try plResolve(intoRef)
            let before = try plDocument(summary: summary)
            var items: [PlaylistItem] = []
            for entry in decoded.entries {
                var item = plStore.makeItem(for: URL(fileURLWithPath: entry.path))
                if let title = entry.title, !title.isEmpty { item.title = title }
                if let duration = entry.durationSec { item.durationSec = duration }
                items.append(item)
            }
            plQC.addItemsToPlaylist(items, listID: summary.id)
            let after = try plDocument(summary: summary)
            var out = plDocDict(after)
            out["ok"] = true
            out["imported"] = after.items.count - before.items.count
            out["missing"] = decoded.missingCount
            return out
        }

        let result = plStore.importM3U(from: url)
        vm.refreshSynthCatalog()
        if let name = p.single("name") {
            let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else {
                throw ControlError.invalid("--name must not be empty")
            }
            _ = plQC.renamePlaylist(id: result.doc.id, to: trimmed)
        }
        var out = plDocDict(try plDocument(result.doc.id.uuidString))
        out["ok"] = true
        out["imported"] = result.doc.items.count
        out["missing"] = result.missing
        return out
    }

    // MARK: - Folders

    private func plFolderDict(_ folder: PlaylistFolder) -> [String: Any] {
        [
            "id": folder.id.uuidString,
            "name": folder.name,
            "parentFolderID": plOpt(folder.parentFolderID?.uuidString),
        ]
    }

    private func plFolderUUID(_ token: String, usage: String) throws -> UUID {
        guard let id = UUID(uuidString: token) else {
            throw ControlError.invalid(
                "\(usage): folder reference must be a UUID, got \"\(token)\"")
        }
        return id
    }

    private func plFolder(_ tokens: [String]) async throws -> Any {
        guard !tokens.isEmpty else {
            throw ControlError.invalid(
                "playlist folder requires a subcommand (list|create|rename|delete|play)")
        }
        let sub = tokens[0]
        let rest = Array(tokens.dropFirst())
        switch sub {
        case "list":
            let p = try plParse(rest, valueFlags: [])
            guard p.positionals.isEmpty else {
                throw ControlError.invalid("playlist folder list takes no positional arguments")
            }
            return [
                "ok": true,
                "folders": plStore.folders.map(plFolderDict),
            ] as [String: Any]
        case "create":
            let p = try plParse(rest, valueFlags: ["parent"])
            let name = p.positionals.joined(separator: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty else {
                throw ControlError.invalid("playlist folder create requires a name")
            }
            var parentID: UUID? = nil
            if let token = p.single("parent") {
                parentID = try plFolderUUID(token, usage: "playlist folder create --parent")
            }
            guard let folder = plStore.createFolder(name: name, parentID: parentID) else {
                throw ControlError.failed("could not create folder \"\(name)\"")
            }
            var out = plFolderDict(folder)
            out["ok"] = true
            return out
        case "rename":
            let p = try plParse(rest, valueFlags: [])
            guard p.positionals.count >= 2 else {
                throw ControlError.invalid("playlist folder rename requires <uuid> <name...>")
            }
            let id = try plFolderUUID(p.positionals[0], usage: "playlist folder rename")
            let newName = p.positionals.dropFirst().joined(separator: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !newName.isEmpty else {
                throw ControlError.invalid("new folder name must not be empty")
            }
            guard plStore.renameFolder(id: id, to: newName) else {
                throw ControlError.failed("could not rename folder \(id.uuidString)")
            }
            guard let folder = plStore.folders.first(where: { $0.id == id }) else {
                throw ControlError.failed("could not rename folder \(id.uuidString)")
            }
            var out = plFolderDict(folder)
            out["ok"] = true
            return out
        case "delete":
            let p = try plParse(rest, valueFlags: ["mode"])
            guard let mode = p.single("mode"), mode == "flatten" || mode == "delete" else {
                throw ControlError.invalid(
                    "playlist folder delete requires --mode flatten|delete")
            }
            guard p.positionals.count == 1 else {
                throw ControlError.invalid(
                    "playlist folder delete requires <uuid> --mode flatten|delete")
            }
            let id = try plFolderUUID(p.positionals[0], usage: "playlist folder delete")
            let deleted: Bool
            switch mode {
            case "delete":
                deleted = plStore.deleteFolderRemovingLists(id: id)
            default:
                deleted = plStore.deleteFolderFlattening(id: id)
            }
            guard deleted else {
                throw ControlError.failed("could not delete folder \(id.uuidString)")
            }
            return [
                "ok": true,
                "id": id.uuidString,
                "deleted": true,
                "mode": mode,
            ] as [String: Any]
        case "play":
            let p = try plParse(rest, valueFlags: [])
            guard p.positionals.count == 1 else {
                throw ControlError.invalid("playlist folder play requires <uuid> [--yes]")
            }
            let id = try plFolderUUID(p.positionals[0], usage: "playlist folder play")
            // Same gate as playlist play: playFolder never replaces a live
            // queue silently; it leaves pendingFolderPlay instead, and the
            // CLI requires --yes (confirmation_required) to proceed.
            let started = await plQC.playFolder(id: id)
            if !started {
                if let pending = plQC.pendingFolderPlay {
                    // CLI has no GUI prompt to answer: clear the pending
                    // request so no stray alert appears, then either throw
                    // the same confirmation playlist play throws, or play.
                    plQC.pendingFolderPlay = nil
                    guard p.yes else {
                        throw ControlError.confirmation(
                            plQC.queue.isDirty
                                ? "the queue has unsaved edits; pass --yes to discard them and play folder"
                                : "the queue is not empty; pass --yes to replace it and play folder")
                    }
                    await plQC.confirmPlayFolder(pending)
                } else if let folder = plStore.folders.first(where: { $0.id == id }) {
                    throw ControlError.failed("folder \(folder.name) is empty")
                } else {
                    throw ControlError.notFound("folder \(id.uuidString) not found")
                }
            }
            guard let folder = plStore.folders.first(where: { $0.id == id }) else {
                throw ControlError.notFound("folder \(id.uuidString) not found")
            }
            return [
                "ok": true,
                "played": true,
                "id": id.uuidString,
                "folderId": id.uuidString,
                "name": folder.name,
                "queueCount": plQC.queue.queue.count,
                "trackIndex": plQC.queue.currentIndex.map { $0 + 1 } ?? NSNull(),
            ] as [String: Any]
        default:
            throw ControlError.invalid("unknown playlist folder subcommand \"\(sub)\"")
        }
    }

    private func plMoveToFolder(_ tokens: [String]) throws -> Any {
        let p = try plParse(tokens, valueFlags: ["folder"], boolFlags: ["root"])
        guard p.positionals.count == 1 else {
            throw ControlError.invalid(
                "playlist move-to-folder requires <playlist> --folder <uuid>|--root")
        }
        let hasFolder = p.has("folder")
        let hasRoot = p.has("root")
        guard hasFolder != hasRoot else {
            throw ControlError.invalid(
                "playlist move-to-folder requires exactly one of --folder <uuid> or --root")
        }
        var folderID: UUID? = nil
        if hasFolder {
            guard let token = p.single("folder") else {
                throw ControlError.invalid("playlist move-to-folder requires --folder <uuid>")
            }
            folderID = try plFolderUUID(token, usage: "playlist move-to-folder --folder")
        }
        let summary = try plResolve(p.positionals[0])
        guard plStore.setPlaylistParent(id: summary.id, folderID: folderID) else {
            throw ControlError.failed(
                "could not move playlist \(summary.id.uuidString) to the requested folder")
        }
        return [
            "ok": true,
            "id": summary.id.uuidString,
            "name": summary.name,
            "parentFolderID": plOpt(folderID?.uuidString),
        ] as [String: Any]
    }
}

