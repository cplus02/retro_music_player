// SPDX-License-Identifier: GPL-3.0-or-later
// `queue` control verbs (plus the top-level `repeat` / `shuffle` /
// `skip-short` verbs routed here): every mutation goes through
// QueueCoordinator, so the GUI shows exactly what the CLI did. Destructive
// verbs (remove / clear / cleanup) require `--yes` and stay undoable;
// nothing here loads a list or touches a dirty queue silently.

import Foundation

extension PlayerControlService {
    public static var queueHelp: [String] {
        [
            "queue list",
            "queue play <index|id>",
            "queue add <path...> | --track <library-uuid>...",
            "queue next <index|id>",
            "queue move <from> <to>",
            "queue remove <index|id>... --yes",
            "queue save",
            "queue save-as <name>",
            "queue clear --yes",
            "queue undo",
            "queue sort [asc|desc] [title]",
            "queue relink <index|id> <path>",
            "queue cleanup --yes",
            "repeat [off|all|one|cycle]",
            "shuffle [on|off|toggle]",
            "skip-short [on|off] [--threshold <seconds>]",
        ]
    }

    /// Entry point. `args` may still carry the leading `queue` verb (or a
    /// top-level verb when dispatched directly); both forms are accepted.
    public func queue(_ args: [String]) async throws -> Any {
        var rest = args
        if rest.first == "queue" { rest.removeFirst() }
        if let verb = rest.first, ["repeat", "shuffle", "skip-short"].contains(verb) {
            return try queueTopLevel(verb, Array(rest.dropFirst()))
        }
        guard let sub = rest.first else { return queueState() }
        let tail = Array(rest.dropFirst())
        switch sub {
        case "list":
            return queueState()
        case "play":
            guard tail.count == 1 else { throw ControlError.invalid("queue play <index|id>") }
            let index = try queueIndex(tail[0])
            guard await vm.queueCoordinator.playQueueItem(at: index) else {
                throw ControlError.failed("Cannot play queue item \(tail[0])")
            }
            return await statusDict()
        case "add":
            return try await queueAdd(tail)
        case "next":
            return try queueNext(tail)
        case "move":
            return try queueMove(tail)
        case "remove":
            return try queueRemove(tail)
        case "save":
            return try await queueSave()
        case "save-as":
            return try await queueSaveAs(tail)
        case "clear":
            return try await queueClear(tail)
        case "undo":
            return try queueUndo()
        case "sort":
            return try queueSort(tail)
        case "relink":
            return try queueRelink(tail)
        case "cleanup":
            return try queueCleanup(tail)
        default:
            throw ControlError.invalid(
                "unknown queue subcommand '\(sub)'; use one of: "
                    + "list add next move remove save save-as clear undo sort relink cleanup")
        }
    }

    // MARK: - Top-level verbs routed here

    private func queueTopLevel(_ verb: String, _ args: [String]) throws -> Any {
        let qc = vm.queueCoordinator
        let pq = qc.queue
        let tokens = args.filter { $0 != "--json" }
        switch verb {
        case "repeat":
            guard let token = tokens.first else { return ["repeatMode": pq.repeatMode.rawValue] }
            switch token.lowercased() {
            case "cycle":
                qc.cycleQueueRepeat()
            case "off", "all", "one":
                let mode = RepeatMode(rawValue: token.lowercased())!
                if pq.repeatMode != mode {
                    pq.repeatMode = mode
                    qc.syncQueueState()
                }
            default:
                throw ControlError.invalid("repeat expects off|all|one|cycle, got '\(token)'")
            }
            return ["repeatMode": pq.repeatMode.rawValue]
        case "shuffle":
            guard let token = tokens.first else {
                return ["shuffleEnabled": pq.shuffleEnabled]
            }
            switch token.lowercased() {
            case "toggle":
                qc.toggleShuffle()
            case "on", "true", "enable", "enabled":
                if !pq.shuffleEnabled {
                    pq.setShuffle(true)
                    qc.syncQueueState()
                }
            case "off", "false", "disable", "disabled":
                if pq.shuffleEnabled {
                    pq.setShuffle(false)
                    qc.syncQueueState()
                }
            default:
                throw ControlError.invalid("shuffle expects on|off|toggle, got '\(token)'")
            }
            return ["shuffleEnabled": pq.shuffleEnabled]
        case "skip-short":
            return try queueSkipShort(tokens)
        default:
            throw ControlError.invalid("unknown verb '\(verb)'")
        }
    }

    private func queueSkipShort(_ args: [String]) throws -> Any {
        let qc = vm.queueCoordinator
        var enabled: Bool?
        var threshold: Int?
        var i = args.startIndex
        while i < args.endIndex {
            let token = args[i]
            switch token.lowercased() {
            case "on", "true", "enable", "enabled":
                enabled = true
            case "off", "false", "disable", "disabled":
                enabled = false
            case "--threshold", "--seconds", "threshold":
                i += 1
                guard i < args.endIndex, let value = Int(args[i]) else {
                    throw ControlError.invalid("skip-short --threshold expects a number of seconds")
                }
                threshold = value
            default:
                if token.hasPrefix("--threshold=") {
                    let raw = String(token.dropFirst("--threshold=".count))
                    guard let value = Int(raw) else {
                        throw ControlError.invalid(
                            "skip-short --threshold expects a number of seconds")
                    }
                    threshold = value
                } else if let value = Int(token) {
                    threshold = value
                } else {
                    throw ControlError.invalid(
                        "skip-short expects on|off or --threshold <seconds>, got '\(token)'")
                }
            }
            i += 1
        }
        if let threshold {
            guard threshold >= ShortTrackSkipPreference.minThresholdSeconds,
                threshold <= ShortTrackSkipPreference.maxThresholdSeconds
            else {
                throw ControlError.invalid(
                    "skip-short threshold must be between "
                        + "\(ShortTrackSkipPreference.minThresholdSeconds) and "
                        + "\(ShortTrackSkipPreference.maxThresholdSeconds) seconds, got \(threshold)"
                )
            }
        }
        if enabled != nil || threshold != nil {
            var preference = qc.effectiveShortTrackSkip
            if let threshold { preference.thresholdSeconds = threshold }
            if let enabled { preference.enabled = enabled }
            qc.sessionSkip = preference
        }
        return shortSkipState()
    }

    /// Effective short-track-skip state (session > playlist > system),
    /// shared by the `skip-short` verb response and telemetry consumers.
    func shortSkipState() -> [String: Any] {
        let qc = vm.queueCoordinator
        let effective = qc.effectiveShortTrackSkip
        let inPlaylistScope = qc.queue.sourceListID != nil && qc.sourceListSkipPreference != nil
        return [
            "enabled": effective.enabled,
            "thresholdSeconds": effective.thresholdSeconds,
            "minSeconds": ShortTrackSkipPreference.minThresholdSeconds,
            "maxSeconds": ShortTrackSkipPreference.maxThresholdSeconds,
            "scope": qc.sessionSkip != nil ? "session" : (inPlaylistScope ? "playlist" : "system"),
            "sourceListID": qc.queue.sourceListID?.uuidString ?? NSNull(),
            "sourceListName": qc.sourceListSkipName ?? NSNull(),
        ] as [String: Any]
    }

    // MARK: - Subcommands

    private func queueAdd(_ args: [String]) async throws -> Any {
        var urls: [URL] = []
        var i = args.startIndex
        while i < args.endIndex {
            let token = args[i]
            if token == "--track" {
                i += 1
                guard i < args.endIndex else {
                    throw ControlError.invalid("queue add --track expects a library track id")
                }
                urls.append(try queueLibraryURL(args[i]))
            } else if token.hasPrefix("--track=") {
                urls.append(try queueLibraryURL(String(token.dropFirst("--track=".count))))
            } else if token == "--yes" || token == "--json" {
                // Tolerated no-op flags (dispatcher strips them).
            } else if UUID(uuidString: token) != nil {
                urls.append(try queueLibraryURL(token))
            } else {
                guard FileManager.default.fileExists(atPath: token) else {
                    throw ControlError.notFound("no such file: \(token)")
                }
                urls.append(URL(fileURLWithPath: token))
            }
            i += 1
        }
        guard !urls.isEmpty else {
            throw ControlError.invalid(
                "queue add expects at least one path or --track <library-uuid>")
        }
        let qc = vm.queueCoordinator
        let beforeIDs = Set(qc.queue.queue.map(\.id))
        qc.appendToQueue(urls: urls)
        let added = qc.queue.queue.filter { !beforeIDs.contains($0.id) }
        var out = queueState()
        out["addedCount"] = added.count
        let currentID = qc.queue.currentItem?.id
        let skip = qc.effectiveShortTrackSkip
        out["added"] = added.enumerated().map { offset, element in
            queueItemDict(element, at: offset, skip: skip, isCurrent: element.id == currentID)
        }
        return out
    }

    private func queueLibraryURL(_ id: String) throws -> URL {
        let entry = try track(id)
        guard let url = BookmarkResolver.resolve(entry.item).url else {
            throw ControlError.failed(
                "track \(id) file is missing: \(entry.item.fallbackPath)")
        }
        return url
    }

    private func queueNext(_ args: [String]) throws -> Any {
        let tokens = args.filter { $0 != "--yes" && $0 != "--json" }
        guard let token = tokens.first else {
            throw ControlError.invalid("queue next expects an index or item id")
        }
        let qc = vm.queueCoordinator
        let index = try queueIndex(token)
        if index == qc.queue.currentIndex {
            throw ControlError.invalid("item \(tokens[0]) is already the current track")
        }
        let before = qc.queue.queue.map(\.id)
        qc.playNext(at: index)
        var out = queueState()
        out["movedToPlayNext"] = qc.queue.queue.map(\.id) != before
        return out
    }

    private func queueMove(_ args: [String]) throws -> Any {
        let tokens = args.filter { $0 != "--yes" && $0 != "--json" }
        guard tokens.count == 2 else {
            throw ControlError.invalid(
                "queue move expects <from> <to> (1-based indexes or item ids)")
        }
        let qc = vm.queueCoordinator
        let from = try queueIndex(tokens[0])
        let final = try queueIndex(tokens[1])
        if from != final {
            // PlaybackQueueCoordinator.move takes a SwiftUI-style
            // pre-removal destination: moving forward needs final + 1 so
            // the item lands exactly at the requested final position.
            let destination = from < final ? final + 1 : final
            qc.moveQueue(from: IndexSet(integer: from), to: destination)
        }
        return queueState()
    }

    private func queueRemove(_ args: [String]) throws -> Any {
        let (tokens, yes) = queueStripYes(args)
        guard yes else {
            throw ControlError.confirmation(
                "queue remove is destructive; pass --yes to confirm")
        }
        guard !tokens.isEmpty else {
            throw ControlError.invalid("queue remove expects at least one index or item id")
        }
        let qc = vm.queueCoordinator
        // Validate every token before mutating anything.
        let indexes = Set(try tokens.map { try queueIndex($0) })
        let removed = indexes.sorted().map { (index: $0, item: qc.queue.queue[$0]) }
        let skip = qc.effectiveShortTrackSkip
        let currentBefore = qc.queue.currentIndex
        qc.removeQueue(at: IndexSet(indexes))
        var out = queueState()
        out["removedCount"] = removed.count
        out["removed"] = removed.map {
            queueItemDict(
                $0.item, at: $0.index, skip: skip, isCurrent: $0.index == currentBefore)
        }
        return out
    }

    private func queueSave() async throws -> Any {
        let qc = vm.queueCoordinator
        guard !qc.queue.queue.isEmpty else {
            throw ControlError.failed("queue is empty; nothing to save")
        }
        guard qc.saveQueueReportingResult() else {
            throw ControlError.failed("saving the queue failed: \(queueWriteFailureDetail)")
        }
        var out = queueState()
        out["savedListID"] = qc.queue.sourceListID?.uuidString ?? NSNull()
        out["savedListName"] = qc.queue.sourceListName ?? NSNull()
        return out
    }

    private func queueSaveAs(_ args: [String]) async throws -> Any {
        let qc = vm.queueCoordinator
        guard !qc.queue.queue.isEmpty else {
            throw ControlError.failed("queue is empty; nothing to save")
        }
        var name = ""
        var i = args.startIndex
        var positional: [String] = []
        while i < args.endIndex {
            let token = args[i]
            if token == "--name" || token == "--title" {
                i += 1
                guard i < args.endIndex else {
                    throw ControlError.invalid("queue save-as \(token) expects a name")
                }
                name = args[i]
            } else if token.hasPrefix("--name=") {
                name = String(token.dropFirst("--name=".count))
            } else if token != "--yes" && token != "--json" {
                positional.append(token)
            }
            i += 1
        }
        if name.isEmpty { name = positional.joined(separator: " ") }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw ControlError.invalid("queue save-as expects a playlist name")
        }
        guard qc.saveQueueReportingResult(as: trimmed) else {
            throw ControlError.failed("saving the queue failed: \(queueWriteFailureDetail)")
        }
        var out = queueState()
        out["savedListID"] = qc.queue.sourceListID?.uuidString ?? NSNull()
        out["savedListName"] = qc.queue.sourceListName ?? NSNull()
        return out
    }

    /// Detail line for a failed queue write. Whether the write failed comes
    /// from the save's own result, never from comparing health snapshots:
    /// `lastErrorBySource` holds one message per source, so a repeated failure
    /// records the identical text, and a leftover message from an earlier
    /// failure would fail a write that actually succeeded.
    private var queueWriteFailureDetail: String {
        vm.playlistStore.health.lastErrorBySource[.playlists]
            ?? "the playlist file could not be written"
    }

    private func queueClear(_ args: [String]) async throws -> Any {
        let (_, yes) = queueStripYes(args)
        guard yes else {
            throw ControlError.confirmation("queue clear is destructive; pass --yes to confirm")
        }
        let qc = vm.queueCoordinator
        guard !qc.queue.queue.isEmpty else {
            throw ControlError.failed("queue is already empty")
        }
        await qc.clearQueue()
        var out = queueState()
        out["cleared"] = true
        return out
    }

    private func queueUndo() throws -> Any {
        let qc = vm.queueCoordinator
        guard qc.queue.canUndo else {
            throw ControlError.failed("nothing to undo")
        }
        qc.undoQueueRemove()
        var out = queueState()
        out["undone"] = true
        return out
    }

    private func queueSort(_ args: [String]) throws -> Any {
        var ascending = true
        var i = args.startIndex
        while i < args.endIndex {
            let token = args[i]
            switch token.lowercased() {
            case "asc", "ascending", "a-z", "--asc", "--ascending":
                ascending = true
            case "desc", "descending", "z-a", "--desc", "--descending":
                ascending = false
            case "title", "--title":
                break
            case "--key":
                i += 1
                guard i < args.endIndex else {
                    throw ControlError.invalid("queue sort --key expects a key (title)")
                }
                guard args[i].lowercased() == "title" else {
                    throw ControlError.invalid(
                        "queue sort only supports the title key, got '\(args[i])'")
                }
            case "--yes", "--json":
                break
            default:
                throw ControlError.invalid("queue sort expects [asc|desc] [title], got '\(token)'")
            }
            i += 1
        }
        vm.queueCoordinator.sortQueue(by: .title, ascending: ascending)
        return queueState()
    }

    private func queueRelink(_ args: [String]) throws -> Any {
        let tokens = args.filter { $0 != "--yes" && $0 != "--json" }
        guard tokens.count == 2 else {
            throw ControlError.invalid("queue relink expects <index|id> <path>")
        }
        guard FileManager.default.fileExists(atPath: tokens[1]) else {
            throw ControlError.notFound("no such file: \(tokens[1])")
        }
        let qc = vm.queueCoordinator
        let index = try queueIndex(tokens[0])
        let item = qc.queue.queue[index]
        qc.relinkQueueItem(item, to: URL(fileURLWithPath: tokens[1]))
        var out = queueState()
        if let updatedIndex = qc.queue.queue.firstIndex(where: { $0.id == item.id }) {
            let updated = qc.queue.queue[updatedIndex]
            out["item"] = queueItemDict(
                updated, at: updatedIndex, skip: qc.effectiveShortTrackSkip,
                isCurrent: updatedIndex == qc.queue.currentIndex)
        }
        return out
    }

    private func queueCleanup(_ args: [String]) throws -> Any {
        let (_, yes) = queueStripYes(args)
        guard yes else {
            throw ControlError.confirmation(
                "queue cleanup removes missing tracks; pass --yes to confirm")
        }
        let qc = vm.queueCoordinator
        // Refresh the missing cache synchronously so the answer is current,
        // not whatever the GUI last computed.
        vm.playlistStore.refreshMissing(for: qc.queue.queue)
        let missing = qc.queue.queue.enumerated().filter { vm.playlistStore.isMissing($0.element) }
        let skip = qc.effectiveShortTrackSkip
        let currentBefore = qc.queue.currentIndex
        qc.removeMissingTracks()
        var out = queueState()
        out["removedCount"] = missing.count
        out["removed"] = missing.map {
            queueItemDict(
                $0.element, at: $0.offset, skip: skip, isCurrent: $0.offset == currentBefore)
        }
        return out
    }

    // MARK: - Helpers

    /// Token → 0-based queue index. Accepts a 1-based human index or an
    /// item UUID; anything else is `.invalid`, a well-formed but absent
    /// reference is `.notFound`.
    private func queueIndex(_ token: String) throws -> Int {
        let queue = vm.queueCoordinator.queue.queue
        if let id = UUID(uuidString: token) {
            guard let index = queue.firstIndex(where: { $0.id == id }) else {
                throw ControlError.notFound("no queue item with id \(token)")
            }
            return index
        }
        if let human = Int(token) {
            guard human >= 1, human <= queue.count else {
                throw ControlError.notFound(
                    "queue index \(human) out of range 1...\(queue.count)")
            }
            return human - 1
        }
        throw ControlError.invalid(
            "expected a 1-based queue index or item id, got '\(token)'")
    }

    private func queueStripYes(_ args: [String]) -> (tokens: [String], yes: Bool) {
        var yes = false
        var tokens: [String] = []
        for token in args {
            if token == "--yes" {
                yes = true
            } else if token != "--json" {
                tokens.append(token)
            }
        }
        return (tokens, yes)
    }

    private func queueState() -> [String: Any] {
        let pq = vm.queueCoordinator.queue
        let skip = vm.queueCoordinator.effectiveShortTrackSkip
        let currentIndex = pq.currentIndex
        let duration = vm.queueCoordinator.queueDuration
        return [
            "knownDurationSeconds": duration.knownSeconds,
            "unknownDurationCount": duration.unknownCount,
            "items": pq.queue.enumerated().map {
                queueItemDict(
                    $0.element, at: $0.offset, skip: skip, isCurrent: $0.offset == currentIndex)
            },
            "count": pq.queue.count,
            "currentIndex": pq.currentIndex.map { $0 + 1 } ?? NSNull(),
            "currentID": pq.currentItem?.id.uuidString ?? NSNull(),
            "isDirty": pq.isDirty,
            "sourceListID": pq.sourceListID?.uuidString ?? NSNull(),
            "sourceListName": pq.sourceListName ?? NSNull(),
            "shuffleEnabled": pq.shuffleEnabled,
            "repeatMode": pq.repeatMode.rawValue,
            "canUndo": pq.canUndo,
            "upcomingIndex": pq.upcomingIndex.map { $0 + 1 } ?? NSNull(),
        ]
    }

    private func queueItemDict(
        _ item: PlaylistItem, at index: Int, skip: ShortTrackSkipPreference, isCurrent: Bool
    ) -> [String: Any] {
        let resolved = BookmarkResolver.resolve(item)
        let knownDuration =
            item.durationSec.flatMap { $0.isFinite && $0 >= 0 ? $0 : nil }
            ?? vm.library.duration(forPath: resolved.url?.path ?? item.fallbackPath)
            .flatMap { $0.isFinite && $0 >= 0 ? $0 : nil }
        var row: [String: Any] = [
            "index": index + 1,
            "id": item.id.uuidString,
            "title": item.title,
            "path": resolved.url?.path
                ?? (item.fallbackPath.isEmpty ? NSNull() : item.fallbackPath),
            "missing": resolved.isMissing,
            "durationSeconds": knownDuration ?? NSNull(),
            "standard": item.standard ?? NSNull(),
            "isSkippedShort": !isCurrent && skip.shouldSkip(durationSeconds: knownDuration),
        ]
        // Specified + effective routing for this queue row (see
        // controlRoutingFields); "id" above is the row UUID these
        // settings address.
        for (key, value) in controlRoutingFields(for: item) { row[key] = value }
        return row
    }
}
