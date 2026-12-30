// SPDX-License-Identifier: GPL-3.0-or-later
// Control layer: track commands. A track is addressed by its LibraryEntry
// UUID (`id` in library list output). `track standard` / `track source` /
// `track tempo` / `track preferences` read and write the per-song preferences
// (SongPreferencesStore, content-hash keyed); setting a preference for the
// currently loaded song also applies it live through the transport.
//
// `track standard` / `track source` additionally accept a playlist or
// queue row UUID (the `id` in playlist show / queue list output): those
// writes go through the view model's per-item routing setters (last write
// wins between the two dimensions, stored on the row itself), while a
// LibraryEntry UUID keeps the legacy per-file default, which never
// overrides a row that carries its own explicit routing.

import Foundation
import MidiEngineKit

/// What a `track <verb> ID` names: a library entry (legacy per-file
/// default) or one stored playlist/queue row (per-item routing).
enum ControlTrackTarget {
    case library(LibraryEntry)
    case row(PlaylistItem, scope: String)
}

extension PlayerControlService {

    // MARK: - track dispatch

    public func track(_ args: [String]) async throws -> Any {
        let rest = Array(args.dropFirst())
        guard let verb = rest.first else {
            throw ControlError.invalid(
                "track needs a subcommand: \(Self.trackHelp.joined(separator: "; "))")
        }
        let tail = Array(rest.dropFirst())
        switch verb {
        case "info": return try await trackInfo(tail)
        case "sequences": return try await trackSequences(tail)
        case "standard": return try await trackStandard(tail)
        case "source": return try await trackSource(tail)
        case "tempo": return try await trackTempo(tail)
        case "preferences": return try await trackPreferences(tail)
        default:
            throw ControlError.invalid("unknown track subcommand \"\(verb)\"")
        }
    }

    // MARK: - track info

    private func trackInfo(_ args: [String]) async throws -> Any {
        let parsed = try LibraryControlArgs(args, valueFlags: [])
        guard parsed.positionals.count == 1 else {
            throw ControlError.invalid("track info needs exactly one track ID")
        }
        let entry = try track(parsed.positionals[0])
        let url = controlLibraryResolvedURL(entry)
        var dict = controlLibraryEntryDict(
            entry, index: controlLibraryIndex(of: entry),
            missing: vm.library.isMissing(entry),
            override: vm.standardOverride(for: entry.item))
        if let url { dict["url"] = url.path }
        dict["fileExists"] = url != nil

        // Fresh playback-safe preflight for fields the index does not store
        // (track count, MT-32 timbre flags). Failures keep the indexed data.
        var detected = Self.libraryDetectedStandard(entry.standards, container: entry.container)
        if let url {
            do {
                let meta = try await MIDIPlayerEngine.inspectSong(url: url)
                dict["trackCount"] = meta.trackCount
                dict["allSegmentsMT32"] = meta.allSegmentsMT32
                dict["mt32CustomTimbres"] = meta.mt32CustomTimbres
                if let bank = meta.mt32SyxBankName { dict["mt32SyxBankName"] = bank }
                if let encoding = meta.encodingName { dict["encodingName"] = encoding }
                dict["detectedStandards"] = meta.standards.map(\.rawValue)
                if let fresh = MIDIStandard.priorityOrder.first(where: {
                    meta.standards.contains($0)
                }),
                    meta.container.isOPNA == false
                {
                    detected = fresh
                }
            } catch {
                dict["inspectError"] = "\(error)"
            }
        }

        if let url {
            dict["tempoScale"] = vm.songPreferences.tempoScale(for: url) ?? 1.0
            dict["tempoIsCustom"] =
                (dict["tempoScale"] as? Double).map {
                    abs($0 - 1.0) >= SongPreferencesStore.defaultTempoTolerance
                } ?? false
        }
        let savedSource = controlLibrarySavedPlaybackSource(entry, url: url)
        dict["playbackSource"] = savedSource ?? NSNull()
        dict["sources"] = controlLibraryPlaybackSourceRows(selected: savedSource)
        dict["effectiveRouting"] = controlRoutingDict(vm.cachedRouting(for: entry.item))
        let savedOverride = controlLibrarySavedStandard(entry, url: url)
        dict["standardOverride"] = Self.libraryStandardDict(savedOverride)
        dict["globalStandardLock"] = Self.libraryStandardDict(vm.transport.standardOverride)
        dict["detectedStandard"] = Self.libraryStandardDict(detected)
        dict["effectiveStandard"] = Self.libraryStandardDict(
            savedOverride ?? vm.transport.standardOverride ?? detected)
        dict["isCurrent"] = controlLibraryIsCurrent(url)
        return dict
    }

    // MARK: - track sequences

    private func trackSequences(_ args: [String]) async throws -> Any {
        let parsed = try LibraryControlArgs(args, valueFlags: [])
        guard parsed.positionals.count == 1 else {
            throw ControlError.invalid("track sequences needs exactly one track ID")
        }
        let entry = try track(parsed.positionals[0])
        let url = controlLibraryResolvedURL(entry)

        var segmentCount = entry.segmentCount
        var trackCount: Int?
        var container = entry.container
        var format = entry.formatDescription
        if let url {
            do {
                let meta = try await MIDIPlayerEngine.inspectSong(url: url)
                segmentCount = meta.segmentCount
                trackCount = meta.trackCount
                container = meta.container
                format = meta.formatDescription
            } catch {
                guard entry.segmentCount != nil else {
                    throw ControlError.failed("cannot inspect \"\(entry.item.title)\": \(error)")
                }
            }
        }
        guard let count = segmentCount else {
            throw ControlError.failed(
                "\"\(entry.item.title)\" has not been scanned yet; run library rescan first")
        }

        // Per-segment detail only exists for the loaded song (score snapshot).
        let snapshot = controlLibraryIsCurrent(url) ? vm.scoreSnapshot : nil
        var out: [String: Any] = [
            "id": entry.id.uuidString,
            "title": entry.item.title,
            "segmentCount": count,
            "sequences": (0..<max(0, count)).map { index -> [String: Any] in
                var seq: [String: Any] = ["index": index, "sequence": index + 1]
                if let segment = snapshot?.segments.first(where: { $0.index == index }) {
                    seq["measureCount"] = max(0, segment.measures.count - 1)
                }
                return seq
            },
        ]
        if let trackCount { out["trackCount"] = trackCount }
        if let container { out["container"] = controlLibraryContainerName(container) }
        if let format { out["format"] = format }
        return out
    }

    // MARK: - track standard

    private func trackStandard(_ args: [String]) async throws -> Any {
        let parsed = try LibraryControlArgs(args, valueFlags: [])
        guard parsed.positionals.count == 1 || parsed.positionals.count == 2 else {
            throw ControlError.invalid(
                "usage: track standard ID [mt32|gs|xg|gm2|gm|gm1|auto] [--save]")
        }
        let target = try controlTrackTarget(parsed.positionals[0])

        guard parsed.positionals.count == 2 else {
            if parsed.has("save") {
                throw ControlError.invalid("track standard --save needs a standard value")
            }
            switch target {
            case .library(let entry):
                return controlLibraryStandardState(
                    entry, url: controlLibraryResolvedURL(entry))
            case .row(let item, let scope):
                return controlRowStandardState(item, scope: scope)
            }
        }

        let value = try Self.libraryParseStandard(parsed.positionals[1])
        switch target {
        case .row(let item, let scope):
            // Per-row routing: the view model writes the row (last write
            // wins over any playback-source setting on that row) and only
            // applies it live when this row is the playing one
            // (vm.activeRoutingItemID). The per-file default is untouched,
            // so rows with their own routing are never overridden by it.
            vm.setStandardOverride(value, for: [item])
            var out = controlRowStandardState(item, scope: scope)
            out["saved"] = true
            return out
        case .library(let entry):
            let url = controlLibraryResolvedURL(entry)
            guard let url else {
                throw ControlError.failed(
                    "cannot save a standard preference for missing file \"\(entry.item.fallbackPath)\"")
            }
            do {
                try vm.songPreferences.setStandardOverride(value, for: url)
                // Standard and playback source are mutually exclusive per
                // file too: this write is the last one, so any remembered
                // per-file playback source is cleared (auto clears both).
                try vm.songPreferences.setPlaybackSource(nil, for: url)
            } catch {
                throw ControlError.failed("saving the standard preference failed: \(error)")
            }
            // Keep the GUI's path-keyed override caches in step.
            let key = SynthTrackCatalog.key(for: entry.item)
            if let value {
                vm.transport.standardOverrideByPath[key] = value
            } else {
                vm.transport.standardOverrideByPath[key] = nil
            }
            vm.transport.playbackSourceByPath[key] = nil
            if controlLibraryIsCurrent(url) {
                // Complete-routing live apply: this write clears any
                // per-file source, so a source-component change must
                // reload - transport.setSongStandard alone would leave
                // the loaded song's playbackBackend winning. An explicit
                // row routing governing this load makes the per-file
                // write inapplicable live (see the helper).
                await controlApplyLibraryLiveRouting(url: url)
                vm.transport.playbackSourceByPath[key] = nil
            } else {
                vm.refreshSynthCatalog()
                vm.transport.playbackSourceByPath[key] = nil
            }
            var out = controlLibraryStandardState(entry, url: url)
            out["saved"] = true
            return out
        }
    }

    private func controlLibraryStandardState(_ entry: LibraryEntry, url: URL?) -> [String: Any] {
        let detected = Self.libraryDetectedStandard(entry.standards, container: entry.container)
        let saved = controlLibrarySavedStandard(entry, url: url)
        var out: [String: Any] = [
            "id": entry.id.uuidString,
            "title": entry.item.title,
            "detectedStandards": entry.standards,
            "detectedStandard": Self.libraryStandardDict(detected),
            "standardOverride": Self.libraryStandardDict(saved),
            "globalStandardLock": Self.libraryStandardDict(vm.transport.standardOverride),
            "effectiveStandard": Self.libraryStandardDict(
                saved ?? vm.transport.standardOverride ?? detected),
            "isCurrent": controlLibraryIsCurrent(url),
        ]
        out["playbackSource"] =
            controlLibrarySavedPlaybackSource(entry, url: url) ?? NSNull()
        out["effectiveRouting"] = controlRoutingDict(vm.cachedRouting(for: entry.item))
        if let path = url?.path { out["path"] = path }
        return out
    }

    /// `track standard` state for one playlist/queue row: the row's own
    /// explicit routing plus its effective routing (legacy rows resolve
    /// through the per-file default). `isCurrent` is the playing row by
    /// `vm.activeRoutingItemID`, never a URL comparison.
    private func controlRowStandardState(_ item: PlaylistItem, scope: String) -> [String: Any] {
        let fresh = controlFreshRowItem(item.id) ?? item
        let effective = controlEffectiveRouting(for: fresh)
        var out: [String: Any] = [
            "id": fresh.id.uuidString,
            "title": fresh.title,
            "scope": scope,
            "addressing": "item",
            "standardOverride": effective.standard?.rawValue ?? NSNull(),
            "globalStandardLock": Self.libraryStandardDict(vm.transport.standardOverride),
            "isCurrent": vm.activeRoutingItemID == fresh.id,
        ]
        for (key, value) in controlRoutingFields(for: fresh) { out[key] = value }
        if let entry = vm.library.entriesByNormalizedPath()[SynthTrackCatalog.key(for: fresh)] {
            let detected = Self.libraryDetectedStandard(
                entry.standards, container: entry.container)
            out["detectedStandards"] = entry.standards
            out["detectedStandard"] = Self.libraryStandardDict(detected)
        }
        let path = BookmarkResolver.resolve(fresh).url?.path
            ?? (fresh.fallbackPath.isEmpty ? nil : fresh.fallbackPath)
        if let path { out["path"] = path }
        return out
    }

    // MARK: - track source

    /// track source ID reports the saved per-song playback source plus
    /// the currently available sources (vm.playbackSources); giving a
    /// value saves it, mirroring track standard (a value saves with or
    /// without the conventional --save; auto clears the override).
    /// Values must match an available source id exactly (backend raw
    /// value, or emu88:<model> / mt32:<machine>), so a bare emu88 /
    /// mt32 or an unavailable exact model is rejected instead of being
    /// stored to fall back silently at the next load.
    private func trackSource(_ args: [String]) async throws -> Any {
        let parsed = try LibraryControlArgs(args, valueFlags: [])
        guard parsed.positionals.count == 1 || parsed.positionals.count == 2 else {
            throw ControlError.invalid(
                "usage: track source ID [sourceID|auto] [--save]")
        }
        let target = try controlTrackTarget(parsed.positionals[0])
        let targetID: String
        switch target {
        case .library(let entry): targetID = entry.id.uuidString
        case .row(let item, _): targetID = item.id.uuidString
        }

        guard parsed.positionals.count == 2 else {
            if parsed.has("save") {
                throw ControlError.invalid("track source --save needs a sourceID|auto value")
            }
            switch target {
            case .library(let entry):
                return controlLibrarySourceState(
                    entry, url: controlLibraryResolvedURL(entry))
            case .row(let item, let scope):
                return controlRowSourceState(item, scope: scope)
            }
        }

        let value = try controlLibraryParsePlaybackSource(
            parsed.positionals[1], trackID: targetID)
        switch target {
        case .row(let item, let scope):
            // Per-row routing through the view model (last write wins over
            // any standard lock on that row; the playing row is judged by
            // vm.activeRoutingItemID inside the setter).
            vm.setPlaybackSource(value, for: [item])
            var out = controlRowSourceState(item, scope: scope)
            out["saved"] = true
            return out
        case .library(let entry):
            let url = controlLibraryResolvedURL(entry)
            guard let url else {
                throw ControlError.failed(
                    "cannot save a playback source preference for missing file \"\(entry.item.fallbackPath)\"")
            }
            // Synchronous store write (like track standard) so the reply
            // reflects the saved state; the batch setter hashes off-main and
            // cannot report failures. The GUI path-keyed cache is kept in
            // step, re-asserted after a catalog refresh (which rebuilds the
            // cache from playlist/queue paths only).
            do {
                try vm.songPreferences.setPlaybackSource(value, for: url)
                // Mutually exclusive with the standard dimension: this
                // write is the last one, so any remembered per-file
                // standard override is cleared (auto clears both).
                try vm.songPreferences.setStandardOverride(nil, for: url)
            } catch {
                throw ControlError.failed("saving the playback source preference failed: \(error)")
            }
            let key = SynthTrackCatalog.key(for: entry.item)
            func syncSourceCache() {
                if let value {
                    vm.transport.playbackSourceByPath[key] = value
                } else {
                    vm.transport.playbackSourceByPath[key] = nil
                }
                vm.transport.standardOverrideByPath[key] = nil
            }
            if controlLibraryIsCurrent(url) {
                syncSourceCache()
                // Complete-routing live apply (mirrors the batch setter):
                // this write also clears any standard lock, so auto from
                // a standard lock must clear it live (a standard-only
                // change), while a source-component change reloads.
                await controlApplyLibraryLiveRouting(url: url)
            } else {
                vm.refreshSynthCatalog()
                syncSourceCache()
            }
            var out = controlLibrarySourceState(entry, url: url)
            out["saved"] = true
            return out
        }
    }

    private func controlLibrarySourceState(_ entry: LibraryEntry, url: URL?) -> [String: Any] {
        let saved = controlLibrarySavedPlaybackSource(entry, url: url)
        let isCurrent = controlLibraryIsCurrent(url)
        var out: [String: Any] = [
            "id": entry.id.uuidString,
            "title": entry.item.title,
            "playbackSource": saved ?? NSNull(),
            "isAuto": saved == nil,
            "sources": controlLibraryPlaybackSourceRows(selected: saved),
            "backendSelection": controlLibraryBackendSelectionName(),
            "playbackSourceFellBack": isCurrent
                ? vm.transport.songPlaybackSourceFellBack : false,
            "isCurrent": isCurrent,
        ]
        out["standardOverride"] = Self.libraryStandardDict(
            controlLibrarySavedStandard(entry, url: url))
        out["effectiveRouting"] = controlRoutingDict(vm.cachedRouting(for: entry.item))
        if let path = url?.path { out["path"] = path }
        return out
    }

    /// `track source` state for one playlist/queue row (see
    /// controlRowStandardState for the explicit-vs-effective fields).
    private func controlRowSourceState(_ item: PlaylistItem, scope: String) -> [String: Any] {
        let fresh = controlFreshRowItem(item.id) ?? item
        let effective = controlEffectiveRouting(for: fresh)
        var out: [String: Any] = [
            "id": fresh.id.uuidString,
            "title": fresh.title,
            "scope": scope,
            "addressing": "item",
            "playbackSource": effective.source ?? NSNull(),
            "isAuto": effective == .automatic,
            "sources": controlLibraryPlaybackSourceRows(selected: effective.source),
            "backendSelection": controlLibraryBackendSelectionName(),
            "isCurrent": vm.activeRoutingItemID == fresh.id,
        ]
        for (key, value) in controlRoutingFields(for: fresh) { out[key] = value }
        let path = BookmarkResolver.resolve(fresh).url?.path
            ?? (fresh.fallbackPath.isEmpty ? nil : fresh.fallbackPath)
        if let path { out["path"] = path }
        return out
    }

    // MARK: - track tempo

    private func trackTempo(_ args: [String]) async throws -> Any {
        let parsed = try LibraryControlArgs(args, valueFlags: [])
        guard parsed.positionals.count == 1 || parsed.positionals.count == 2 else {
            throw ControlError.invalid("usage: track tempo ID [0.25...4.0|reset]")
        }
        let entry = try track(parsed.positionals[0])
        let url = controlLibraryResolvedURL(entry)

        guard parsed.positionals.count == 2 else {
            var out: [String: Any] = [
                "id": entry.id.uuidString,
                "title": entry.item.title,
                "isCurrent": controlLibraryIsCurrent(url),
            ]
            if let url, let stored = vm.songPreferences.tempoScale(for: url) {
                out["tempoScale"] = stored
                out["isCustom"] = abs(stored - 1.0) >= SongPreferencesStore.defaultTempoTolerance
            } else {
                out["tempoScale"] = 1.0
                out["isCustom"] = false
            }
            return out
        }

        let raw = parsed.positionals[1]
        guard let url else {
            throw ControlError.failed(
                "cannot save a tempo preference for missing file \"\(entry.item.fallbackPath)\"")
        }
        let isCurrent = controlLibraryIsCurrent(url)
        if raw == "reset" || raw == "default" || raw == "1.0" || raw == "1" {
            do {
                try vm.songPreferences.clearTempo(for: url)
            } catch {
                throw ControlError.failed("clearing the tempo preference failed: \(error)")
            }
            if isCurrent {
                await vm.transport.setTempo(1.0)
                vm.transport.flushPendingTempoSave()
            }
            return ["id": entry.id.uuidString, "tempoScale": 1.0, "isCustom": false, "saved": true]
                as [String: Any]
        }
        guard let value = Double(raw), value.isFinite,
            (DesignTokens.tempoMin...DesignTokens.tempoMax).contains(value)
        else {
            throw ControlError.invalid(
                "tempo expects \(DesignTokens.tempoMin)...\(DesignTokens.tempoMax) or reset, got \"\(raw)\""
            )
        }
        do {
            try vm.songPreferences.setTempoScale(value, for: url)
        } catch {
            throw ControlError.failed("saving the tempo preference failed: \(error)")
        }
        if isCurrent {
            await vm.transport.setTempo(value)
            vm.transport.flushPendingTempoSave()
        }
        return ["id": entry.id.uuidString, "tempoScale": value, "saved": true] as [String: Any]
    }

    // MARK: - track preferences

    private func trackPreferences(_ args: [String]) async throws -> Any {
        let parsed = try LibraryControlArgs(args, valueFlags: [])
        guard parsed.positionals.count == 1 else {
            throw ControlError.invalid("usage: track preferences ID [--clear]")
        }
        let entry = try track(parsed.positionals[0])
        let url = controlLibraryResolvedURL(entry)

        if parsed.has("clear") {
            guard let url else {
                throw ControlError.failed(
                    "cannot clear preferences for missing file \"\(entry.item.fallbackPath)\"")
            }
            do {
                try vm.songPreferences.clearTempo(for: url)
                try vm.songPreferences.setStandardOverride(nil, for: url)
                try vm.songPreferences.setPlaybackSource(nil, for: url)
            } catch {
                throw ControlError.failed("clearing the song preferences failed: \(error)")
            }
            vm.transport.standardOverrideByPath[SynthTrackCatalog.key(for: entry.item)] = nil
            vm.transport.playbackSourceByPath[SynthTrackCatalog.key(for: entry.item)] = nil
            if controlLibraryIsCurrent(url) {
                await vm.transport.setTempo(1.0)
                vm.transport.flushPendingTempoSave()
                // Complete-routing live apply for the cleared routing:
                // reload when its source component governed this load,
                // apply in place when only the standard clears, and do
                // nothing live when an explicit row routing governs
                // (the cleared per-file values never governed it).
                await controlApplyLibraryLiveRouting(url: url)
            } else {
                vm.refreshSynthCatalog()
                vm.transport.playbackSourceByPath[SynthTrackCatalog.key(for: entry.item)] = nil
            }
            return [
                "id": entry.id.uuidString, "tempoScale": 1.0, "standardOverride": NSNull(),
                "playbackSource": NSNull(), "cleared": true, "saved": true,
            ] as [String: Any]
        }

        var out: [String: Any] = [
            "id": entry.id.uuidString,
            "title": entry.item.title,
            "isCurrent": controlLibraryIsCurrent(url),
        ]
        if let url {
            out["path"] = url.path
            out["tempoScale"] = vm.songPreferences.tempoScale(for: url) ?? 1.0
        } else {
            out["tempoScale"] = 1.0
        }
        out["standardOverride"] = Self.libraryStandardDict(
            controlLibrarySavedStandard(entry, url: url))
        out["playbackSource"] =
            controlLibrarySavedPlaybackSource(entry, url: url) ?? NSNull()
        out["effectiveRouting"] = controlRoutingDict(vm.cachedRouting(for: entry.item))
        return out
    }

    // MARK: - Shared helpers

    /// Resolves a track-command ID. A LibraryEntry UUID keeps the legacy
    /// per-file behavior; otherwise the UUID must name a stored queue or
    /// playlist row, addressed precisely by that row's own UUID.
    func controlTrackTarget(_ id: String) throws -> ControlTrackTarget {
        guard let uuid = UUID(uuidString: id) else {
            throw ControlError.notFound("Unknown track: \(id)")
        }
        if let entry = vm.library.entries.first(where: { $0.id == uuid }) {
            return .library(entry)
        }
        if let item = controlFreshRowItem(uuid) {
            let inQueue = vm.queueCoordinator.queue.queue.contains { $0.id == uuid }
            return .row(item, scope: inQueue ? "queue" : "playlist")
        }
        throw ControlError.notFound("Unknown track: \(id)")
    }

    /// The freshest stored copy of a row by UUID: the live queue copy
    /// first (it is what would play), then any saved playlist row.
    func controlFreshRowItem(_ id: UUID) -> PlaylistItem? {
        if let queued = vm.queueCoordinator.queue.queue.first(where: { $0.id == id }) {
            return queued
        }
        for summary in vm.playlistStore.summaries
        where !summary.isUnreadable && !summary.needsUpdate {
            if let doc = vm.playlistStore.loadDocument(id: summary.id),
                let item = doc.items.first(where: { $0.id == id })
            {
                return item
            }
        }
        return nil
    }

    /// JSON object for one routing value: `{"kind": "automatic"}`,
    /// `{"kind": "standard", "standard": "gs"}` or
    /// `{"kind": "source", "source": "<id>"}`.
    func controlRoutingDict(_ routing: ItemRouting) -> [String: Any] {
        switch routing {
        case .automatic:
            return ["kind": "automatic"]
        case .standard(let standard):
            return ["kind": "standard", "standard": standard.rawValue]
        case .source(let source):
            return ["kind": "source", "source": source]
        }
    }

    /// Effective routing for a row as the control layer reports it: an
    /// explicit routing stored on the row itself always wins (the view
    /// model's catalog cache can lag a just-written row until its async
    /// refresh lands); only legacy nil-routing rows resolve through
    /// `vm.cachedRouting(for:)`, i.e. the per-file default.
    func controlEffectiveRouting(for item: PlaylistItem) -> ItemRouting {
        if let routing = item.routing { return routing }
        return vm.cachedRouting(for: item)
    }

    /// Explicit-vs-effective routing fields for one row's JSON: `routing`
    /// is the specified setting stored on the row (null for legacy rows),
    /// `effectiveRouting` resolves legacy rows through the per-file
    /// default via the view model. `isCurrent` follows
    /// `vm.activeRoutingItemID` (the row whose song is loaded).
    func controlRoutingFields(for item: PlaylistItem) -> [String: Any] {
        let effective = controlEffectiveRouting(for: item)
        let kind: Any
        switch item.routing {
        case .automatic: kind = "automatic"
        case .standard: kind = "standard"
        case .source: kind = "source"
        case nil: kind = NSNull()
        }
        return [
            "routing": item.routing.map { controlRoutingDict($0) } ?? NSNull(),
            "routingKind": kind,
            "specifiedStandard": item.routing?.standard?.rawValue ?? NSNull(),
            "specifiedPlaybackSource": item.routing?.source ?? NSNull(),
            "effectiveRouting": controlRoutingDict(effective),
            "effectiveStandard": effective.standard?.rawValue ?? NSNull(),
            "effectivePlaybackSource": effective.source ?? NSNull(),
            "isLegacyRouting": item.routing == nil,
            "isCurrent": vm.activeRoutingItemID == item.id,
        ]
    }

    /// Saved per-song standard. Reads the content-hash store when the file
    /// is present; falls back to the GUI's path-keyed cache otherwise.
    func controlLibrarySavedStandard(_ entry: LibraryEntry, url: URL?) -> MIDIStandard? {
        if let url, let saved = vm.songPreferences.standardOverride(for: url) {
            return saved
        }
        return vm.standardOverride(for: entry.item)
    }

    /// Global/session backend selection as status reports it.
    func controlLibraryBackendSelectionName() -> String {
        switch vm.backendSelection {
        case .automatic: return "automatic"
        case .fixed(let id): return id.rawValue
        }
    }

    /// Saved per-song playback source. Reads the content-hash store when
    /// the file is present; falls back to the GUI path-keyed cache
    /// otherwise (mirrors controlLibrarySavedStandard).
    func controlLibrarySavedPlaybackSource(_ entry: LibraryEntry, url: URL?) -> String? {
        if let url, let saved = vm.songPreferences.playbackSource(for: url) {
            return saved
        }
        return vm.playbackSource(for: entry.item)
    }

    /// Available-source rows for JSON: the view model catalog in order,
    /// with the saved source (nil = auto) marked selected.
    func controlLibraryPlaybackSourceRows(selected saved: String?) -> [[String: Any]] {
        vm.playbackSources.map { option in
            ["id": option.id, "name": option.name, "selected": option.id == saved]
                as [String: Any]
        }
    }

    /// Parses a CLI playback-source value: an available source id
    /// (backend raw value or emu88:<model> / mt32:<machine>; matched
    /// case-insensitively, stored in catalog-canonical form), plus
    /// auto|automatic|clear|none|default meaning no per-song override.
    func controlLibraryParsePlaybackSource(_ raw: String, trackID: String) throws -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        switch trimmed.lowercased() {
        case "auto", "automatic", "clear", "none", "default":
            return nil
        default:
            break
        }
        if let match = vm.playbackSources.first(where: {
            $0.id.lowercased() == trimmed.lowercased()
        }) {
            return match.id
        }
        throw ControlError.invalid(
            "unknown playback source \"\(raw)\" (run track source \(trackID) for available sources)")
    }

    /// Live-apply decision for a library (per-file) routing write on
    /// the currently loaded song, mirroring the batch setter in
    /// PlayerViewModel+SynthCatalog: compare the complete routing now
    /// in effect for this load (resolved exactly like a load, so an
    /// explicit queue-row routing governs and makes a per-file write
    /// inapplicable live) against the routing actually loaded
    /// (transport.liveRouting). A source-component change - to/from a
    /// standard, explicit automatic, a fallen-back source - reloads in
    /// place, because the loaded song's playbackBackend otherwise wins
    /// every rebuild and a standard-only transport call would never
    /// take effect; a standard-only change applies through the
    /// transport (per-file storage, flushed immediately). Callers invoke
    /// this right after their synchronous store write for the current
    /// song, so both routings read here are the latest settings.
    func controlApplyLibraryLiveRouting(url: URL) async {
        let oldRouting = vm.transport.liveRouting
        let latestRouting = vm.resolvedRouting(
            for: url, routingItemID: vm.activeRoutingItemID)
        guard latestRouting != oldRouting else { return }
        if latestRouting.source != oldRouting.source {
            await vm.reloadCurrentSongPreservingState(url: url)
        } else {
            await vm.transport.setSongStandard(latestRouting.standard)
            vm.transport.flushPendingStandardSave()
        }
    }

    func controlLibraryIsCurrent(_ url: URL?) -> Bool {
        guard let url, let current = vm.songMetadata?.url else { return false }
        return url.standardizedFileURL.path == current.standardizedFileURL.path
    }

    func controlLibraryIndex(of entry: LibraryEntry) -> Int {
        vm.library.entries.firstIndex(where: { $0.id == entry.id }).map { $0 + 1 } ?? 0
    }
}
