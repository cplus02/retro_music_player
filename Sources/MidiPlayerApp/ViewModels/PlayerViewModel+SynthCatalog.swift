// SPDX-License-Identifier: GPL-3.0-or-later
// 合成器種類: glue between the saved playlists / queueCoordinator.queue, the background
// library scan (static inspectSong preflight, playback-safe) and the sidebar.

import MidiEngineKit
import Foundation

extension PlayerViewModel {
    // MARK: - Sources

    /// Every readable saved playlist (parsed from disk).
    public func allSavedPlaylists() -> [PlaylistDocument] {
        playlistStore.summaries
            .filter { !$0.isUnreadable && !$0.needsUpdate }
            .compactMap { playlistStore.loadDocument(id: $0.id) }
    }

    /// Same as `allSavedPlaylists()` but re-reads a file only when its
    /// `modifiedAt` changed (catalog refreshes follow every scan result).
    private func cachedSavedPlaylists() -> [PlaylistDocument] {
        var live = Set<UUID>()
        var docs: [PlaylistDocument] = []
        for summary in playlistStore.summaries where !summary.isUnreadable && !summary.needsUpdate {
            live.insert(summary.id)
            if let cached = synthDocCache[summary.id], cached.modifiedAt == summary.modifiedAt {
                docs.append(cached)
            } else if let doc = playlistStore.loadDocument(id: summary.id) {
                synthDocCache[summary.id] = doc
                docs.append(doc)
            }
        }
        for stale in synthDocCache.keys where !live.contains(stale) {
            synthDocCache[stale] = nil
        }
        return docs
    }

    // MARK: - Catalog

    /// Rebuilds the grouped catalog right now (pure + in-memory after the first read).
    public func refreshSynthCatalog() {
        let playlists = cachedSavedPlaylists()
        // One JOIN over the cached fingerprints: no file reads here.
        var paths = Set<String>()
        for doc in playlists {
            for item in doc.items { paths.insert(SynthTrackCatalog.key(for: item)) }
        }
        for item in queueCoordinator.queue.queue { paths.insert(SynthTrackCatalog.key(for: item)) }
        // Join over the catalog paths plus any path already asserted
        // in the transport caches (orphan batch writes and control
        // library writes live outside the catalog): a later debounced
        // refresh must not silently drop those entries from
        // cachedRouting, and the store stays the truth for them (a
        // cleared preference drops the entry here on the next refresh).
        let overrides = songPreferences.standardOverridesByPath(
            Array(paths.union(transport.standardOverrideByPath.keys)))
        let playbackSources = songPreferences.playbackSourcesByPath(
            Array(paths.union(transport.playbackSourceByPath.keys)))
        let entries = SynthTrackCatalog.build(
            playlists: playlists, queue: queueCoordinator.queue.queue,
            inspectedByPath: library.entriesByNormalizedPath(),
            overridesByPath: overrides,
            playbackSourcesByPath: playbackSources)
        var counts: [SynthCategory: Int] = [:]
        var byPath: [String: SynthCategory] = [:]
        for entry in entries {
            counts[entry.category, default: 0] += 1
            // One file may appear as several entries (different effective
            // routing per copy); the path-keyed legacy map keeps the first
            // entry's category instead of letting a later copy overwrite
            // it. Per-item lookups go through synthCategory(for:).
            if byPath[entry.normalizedPath] == nil {
                byPath[entry.normalizedPath] = entry.category
            }
        }
        // One UUID -> effective-routing dictionary for the whole catalog,
        // built here once so cachedRouting(for:) never scans the lists
        // or hashes a file per row. Explicit item routing wins (automatic
        // included); legacy nil-routing copies resolve from the per-file
        // caches, source first — exactly like SynthTrackCatalog.build.
        var routingByID: [UUID: ItemRouting] = [:]
        func recordRouting(_ item: PlaylistItem) {
            guard routingByID[item.id] == nil else { return }
            if let routing = item.routing {
                routingByID[item.id] = routing
                return
            }
            let pathKey = SynthTrackCatalog.key(for: item)
            if let source = playbackSources[pathKey] {
                routingByID[item.id] = .source(source)
            } else if let standard = overrides[pathKey] {
                routingByID[item.id] = .standard(standard)
            } else {
                routingByID[item.id] = .automatic
            }
        }
        for doc in playlists {
            for item in doc.items { recordRouting(item) }
        }
        for item in queueCoordinator.queue.queue { recordRouting(item) }
        if entries != synthEntries { synthEntries = entries }
        if counts != synthCounts { synthCounts = counts }
        if byPath != synthCategoryByPath { synthCategoryByPath = byPath }
        if routingByID != synthRoutingByItemID { synthRoutingByItemID = routingByID }
        if overrides != transport.standardOverrideByPath { transport.standardOverrideByPath = overrides }
        if playbackSources != transport.playbackSourceByPath {
            transport.playbackSourceByPath = playbackSources
        }
    }

    /// 指定音源種類（列表右鍵，可多選；nil = 自動）。Routing is written
    /// per item by UUID (last setting wins); only items that match no
    /// stored playlist or queue entry (orphans) fall back to the legacy
    /// per-file preference, and the two modes never mix for one item.
    public func setStandardOverride(_ standard: MIDIStandard?, for items: [PlaylistItem]) {
        applyItemRouting(
            standard.map(ItemRouting.standard) ?? .automatic,
            for: items, toast: .standard(standard))
    }

    /// 指定逐曲音源（列表右鍵，可多選；nil = 跟隨全域／目前音源設定）。
    /// Written per item by UUID like setStandardOverride; orphans keep the
    /// legacy per-file mode. When the playing song is in the batch and its
    /// effective source changed, the song reloads in place (position, play
    /// state and per-song settings preserved; global selection untouched).
    public func setPlaybackSource(_ value: String?, for items: [PlaylistItem]) {
        let value = value?.isEmpty == true ? nil : value
        applyItemRouting(
            value.map(ItemRouting.source) ?? .automatic,
            for: items, toast: .source(value))
    }

    /// Toast wording for a routing batch (the producing menu decides the
    /// message keys; the routing value itself is what gets written).
    private enum RoutingToast {
        case standard(MIDIStandard?)
        case source(String?)
    }

    /// Effective routing for one item, as a pure cache read for list
    /// rows: the UUID dictionary rebuilt by refreshSynthCatalog()
    /// first, then the passed item's own routing, then the legacy
    /// per-file path caches (playback source before standard), then
    /// automatic. This getter never scans the saved lists and never
    /// hashes a file — ItemRouting.resolved is for load time only.
    /// An explicit automatic routing therefore never resurrects an
    /// older file value.
    public func cachedRouting(for item: PlaylistItem) -> ItemRouting {
        if let routing = synthRoutingByItemID[item.id] { return routing }
        if let routing = item.routing { return routing }
        let pathKey = SynthTrackCatalog.key(for: item)
        if let source = transport.playbackSourceByPath[pathKey] {
            return .source(source)
        }
        if let standard = transport.standardOverrideByPath[pathKey] {
            return .standard(standard)
        }
        return .automatic
    }

    /// Shared batch write behind setStandardOverride / setPlaybackSource.
    /// Items are deduplicated by UUID and written per item: the playlist
    /// store and the playback queue each report which UUIDs they matched,
    /// matched items are written there only, and unmatched orphans use
    /// the legacy per-file preference (both dimensions together, so the
    /// last setting wins there too). The queue state (session included)
    /// and the catalog are refreshed afterwards; only the currently
    /// playing item (same UUID, or an orphan file match) is applied live.
    private func applyItemRouting(
        _ routing: ItemRouting, for items: [PlaylistItem], toast: RoutingToast
    ) {
        guard !items.isEmpty else { return }
        var seenIDs = Set<UUID>()
        let deduped = items.filter { seenIDs.insert($0.id).inserted }
        let ids = Set(deduped.map(\.id))
        let playlistMatched = playlistStore.setItemRouting(routing, ids: ids)
        let queueMatched = queueCoordinator.queue.setItemRouting(routing, ids: ids)
        let matched = playlistMatched.union(queueMatched)

        // Orphans (no UUID match anywhere): one file write per distinct file.
        var orphanURLs: [URL] = []
        var seenPaths = Set<String>()
        for item in deduped where !matched.contains(item.id) {
            let url = BookmarkResolver.resolve(item).url
                ?? (item.fallbackPath.isEmpty ? nil : URL(fileURLWithPath: item.fallbackPath))
            guard let url else { continue }
            guard seenPaths.insert(SynthTrackCatalog.normalizedPath(url.path)).inserted
            else { continue }
            orphanURLs.append(url)
        }

        let store = songPreferences
        let batchURLs = orphanURLs
        let batchRouting = routing
        let matchedCount = matched.count
        let touchedPlaylist = !playlistMatched.isEmpty
        Task { [weak self] in
            var orphanWrittenPaths: [String] = []
            if !batchURLs.isEmpty {
                let result = await Task.detached(priority: .userInitiated) {
                    writeFileRouting(urls: batchURLs, routing: batchRouting, store: store)
                }.value
                guard let self else { return }
                if let message = result.transactionFailure {
                    self.persistenceHealth.recordMessage(.songPreferences, message)
                } else {
                    orphanWrittenPaths = result.writtenPaths
                }
                if let message = result.fingerprintFailure {
                    self.persistenceHealth.recordMessage(.songPreferences, message)
                }
            }
            guard let self else { return }
            let totalWritten = matchedCount + orphanWrittenPaths.count
            guard totalWritten > 0 else {
                self.toasts.enqueue(DesignTokens.Copy.missingFile)
                return
            }
            self.queueCoordinator.syncQueueState()
            if touchedPlaylist {
                // A routing write need not bump a document's modifiedAt;
                // drop the catalog cache so it re-reads the lists.
                self.synthDocCache.removeAll()
            }
            self.refreshSynthCatalog()
            // Reflect orphan file writes in the path caches even outside
            // catalog paths, and let an unavailable-source warning for
            // them prompt again. Matched items never enter these caches:
            // their routing lives on the item.
            for path in orphanWrittenPaths {
                let pathKey = SynthTrackCatalog.normalizedPath(path)
                self.transport.standardOverrideByPath[pathKey] = batchRouting.standard
                self.transport.playbackSourceByPath[pathKey] = batchRouting.source
                self.warnedInvalidPlaybackSources =
                    self.warnedInvalidPlaybackSources.filter {
                        !$0.hasPrefix(pathKey + "|")
                    }
            }
            let count = Int64(totalWritten)
            let toastText: String
            switch toast {
            case .standard(let standard):
                toastText =
                    standard.map {
                        L10n.tr("ui.09b278c5cd", count, "\(displayName(for: $0))")
                    } ?? L10n.tr("ui.c1e1b80774", count)
            case .source(let source):
                toastText =
                    source.map {
                        L10n.tr(
                            "ui.09b278c5cd", count,
                            self.playbackSourceDisplayName(for: $0))
                    } ?? L10n.tr("ui.f4a653321000", count)
            }
            self.toasts.enqueue(toastText)
            // The playing song follows immediately only when this batch
            // named it: same UUID for matched items. An orphan file match
            // counts only when no queue row governs the load
            // (activeRoutingItemID == nil); once a row governs it, an
            // orphan copy of the same file is a different, independently
            // routed item and must not match the playing row by URL.
            let liveMatched = activeRoutingItemID.map { matched.contains($0) } ?? false
            let liveOrphan =
                activeRoutingItemID == nil
                && (songMetadata?.url.map { current in
                    batchURLs.contains {
                        SynthTrackCatalog.normalizedPath($0.path)
                            == SynthTrackCatalog.normalizedPath(current.path)
                    }
                } ?? false)
            guard (liveMatched || liveOrphan), let current = songMetadata?.url else { return }
            // Decide by the complete old/new routing difference, never
            // by which menu (toast) produced this batch:
            // - First compare against the latest routing stored for the
            //   playing row/file (resolved by UUID exactly like a load).
            //   Rapid consecutive presses spawn one batch task each; a
            //   stale batch whose routing a newer press already
            //   overwrote backs off here instead of applying its older
            //   setting over the live song.
            // - Then compare against the routing actually loaded live
            //   (transport.liveRouting). Any source-component change -
            //   source to standard, source to explicit automatic,
            //   standard to source (including an unavailable source id,
            //   which must not collapse to no change), source to
            //   other source - reloads in place, because the loaded
            //   song's playbackBackend otherwise wins every rebuild
            //   and engine.setSongStandard alone would never take
            //   effect. Only an unchanged source with a changed
            //   standard applies in place.
            let activeID = activeRoutingItemID
            guard resolvedRouting(for: current, routingItemID: activeID) == batchRouting
            else { return }
            let oldRouting = transport.liveRouting
            guard batchRouting != oldRouting else { return }
            if batchRouting.source != oldRouting.source {
                await reloadCurrentSongPreservingState(url: current)
            } else if liveMatched {
                // Engine only: transport.setSongStandard would debounce
                // a per-file standard save, which a matched item must
                // never do (its routing lives on the item).
                do {
                    try await engine.setSongStandard(batchRouting.standard)
                    transport.songStandardOverride = batchRouting.standard
                } catch {
                    report(error)
                }
            } else {
                await transport.setSongStandard(batchRouting.standard)
            }
        }
    }

    private func playbackSourceDisplayName(for sourceID: String) -> String {
        playbackSources.first(where: { $0.id == sourceID })?.name ?? sourceID
    }

    /// Coalesced refresh for UI triggers (scan results arrive in bursts).
    public func requestSynthRefresh() {
        guard synthRefreshTask == nil else { return }
        synthRefreshTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(200))
            guard let self else { return }
            self.synthRefreshTask = nil
            self.refreshSynthCatalog()
        }
    }

    public func synthEntries(for category: SynthCategory) -> [SynthTrackEntry] {
        synthEntries.filter { $0.category == category }
    }

    public func synthCount(for category: SynthCategory) -> Int {
        synthCounts[category] ?? 0
    }

    public func synthCategory(for item: PlaylistItem) -> SynthCategory {
        // Entries are split per effective routing, so a path-keyed answer
        // can belong to a differently-routed copy of the same file. An
        // entry that names this very item wins; otherwise fall back to
        // the path map (merged copies share its category).
        if let entry = synthEntries.first(where: { $0.id == item.id }) {
            return entry.category
        }
        return synthCategoryByPath[SynthTrackCatalog.key(for: item)] ?? .unidentified
    }

    // MARK: - Background detection

    /// Hands every playlist / queueCoordinator.queue song the index does not know yet to the
    /// library's background scanner (static preflight: no synth, no audio, the
    /// playing song is never touched). Cheap when nothing is new.
    /// Foreground refresh for the memory-only missing-file caches. Runs the
    /// bookmark/file checks off-main inside the stores.
    func refreshMissingCaches() {
        var seen = Set<UUID>()
        var items: [PlaylistItem] = []
        for item in queueCoordinator.queue.queue where seen.insert(item.id).inserted {
            items.append(item)
        }
        for doc in cachedSavedPlaylists() {
            for item in doc.items where seen.insert(item.id).inserted {
                items.append(item)
            }
        }
        playlistStore.refreshMissingAsync(for: items)
        library.refreshMissingAsync()
    }

    public func syncPlaylistStandardsToInspector() {
        let urls = unindexedSynthURLs()
        guard !urls.isEmpty else { return }
        // Synchronous on purpose: this used to hop through a cancellable
        // Task, and repeated triggers (every playlist mutation) could
        // cancel it before it ever ran — files then never reached the
        // inspector, so durations and synth categories stayed missing.
        // library.add only registers paths + bookmarks and schedules
        // the background scan itself.
        library.add(urls: urls)
        let known = library.entriesByNormalizedPath()
        for url in urls where known[SynthTrackCatalog.normalizedPath(url.path)] == nil {
            synthSyncSkipped.insert(SynthTrackCatalog.normalizedPath(url.path))
        }
    }

    /// Files of all saved playlists + the queueCoordinator.queue that are not in the index yet.
    func unindexedSynthURLs() -> [URL] {
        let known = library.entriesByNormalizedPath()
        var seen = Set<String>()
        var urls: [URL] = []
        func consider(_ item: PlaylistItem) {
            guard !item.fallbackPath.isEmpty else { return }
            let key = SynthTrackCatalog.normalizedPath(item.fallbackPath)
            guard known[key] == nil, !synthSyncSkipped.contains(key), seen.insert(key).inserted
            else { return }
            let resolved = BookmarkResolver.resolve(item)
            if let url = resolved.url {
                urls.append(url)
            } else {
                synthSyncSkipped.insert(key)  // missing file: nothing to scan
            }
        }
        for doc in cachedSavedPlaylists() { doc.items.forEach(consider) }
        queueCoordinator.queue.queue.forEach(consider)
        return urls
    }

    /// 重新偵測: scans these songs again (updates the category when the
    /// detector or the file changed). Missing files stay 待辨識.
    public func reinspectSynthTracks(_ entries: [SynthTrackEntry]) {
        let urls = entries.map { entry in
            BookmarkResolver.resolve(entry.item).url
                ?? URL(fileURLWithPath: entry.item.fallbackPath)
        }
        guard !urls.isEmpty else { return }
        synthSyncSkipped.subtract(entries.map(\.normalizedPath))
        library.reinspect(urls: urls)
        toasts.enqueue(L10n.tr("ui.dd99caa065", Int64(urls.count)))
        requestSynthRefresh()
    }

    // MARK: - Playback / queueCoordinator.queue actions

    /// Queue row representing a catalog entry, matched by identity
    /// first (exact item UUID), then by file plus effective routing —
    /// queue copies carry fresh UUIDs, so a same-file copy queued with
    /// a different routing is a different row and must not match, while
    /// the same file with the same routing is the row already queued.
    private func synthEntryQueueIndex(_ entry: SynthTrackEntry) -> Int? {
        let queue = queueCoordinator.queue.queue
        if let idx = queue.firstIndex(where: { $0.id == entry.id }) { return idx }
        let wanted = cachedRouting(for: entry.item)
        let entryPath = BookmarkResolver.resolve(entry.item).url
            .map { SynthTrackCatalog.normalizedPath($0.path) }
        return queue.firstIndex { item in
            guard cachedRouting(for: item) == wanted else { return false }
            if SynthTrackCatalog.key(for: item) == entry.normalizedPath { return true }
            guard let entryPath,
                let itemPath = BookmarkResolver.resolve(item).url
                    .map({ SynthTrackCatalog.normalizedPath($0.path) })
            else { return false }
            return itemPath == entryPath
        }
    }

    private func routingKey(_ routing: ItemRouting) -> String {
        switch routing {
        case .automatic: return "automatic"
        case .standard(let standard): return "standard:" + standard.rawValue
        case .source(let source): return "source:" + source
        }
    }

    /// Double-click: plays the song. A song already in the queue just jumps
    /// there (no duplicate); otherwise the entry's own row is appended to
    /// the queue (keeping its routing) and played — never round-tripped
    /// through a URL, which would drop the row's setting.
    public func playSynthEntry(_ entry: SynthTrackEntry) async {
        if let idx = synthEntryQueueIndex(entry) {
            await queueCoordinator.playQueueItem(at: idx)
            return
        }
        guard BookmarkResolver.resolve(entry.item).url != nil else {
            toasts.enqueue(DesignTokens.Copy.missingFile)
            return
        }
        queueCoordinator.appendItemsToQueue([entry.item])
        if let idx = synthEntryQueueIndex(entry) {
            await queueCoordinator.playQueueItem(at: idx)
        }
    }

    /// Adds catalog rows to the end of the queue as rows (fresh copies
    /// keeping each entry's routing, via appendItemsToQueue). A row whose
    /// file+routing is already queued is skipped (and said so); the same
    /// file with a different routing appends as its own row.
    public func appendSynthEntriesToQueue(_ entries: [SynthTrackEntry]) {
        var toAppend: [PlaylistItem] = []
        var alreadyQueued = 0
        var seen = Set<String>()
        for entry in entries {
            let routing = cachedRouting(for: entry.item)
            guard seen.insert(entry.id.uuidString + "|" + routingKey(routing)).inserted
            else { continue }
            if synthEntryQueueIndex(entry) != nil {
                alreadyQueued += 1
            } else {
                toAppend.append(entry.item)
            }
        }
        guard !toAppend.isEmpty else {
            if alreadyQueued > 0 {
                toasts.enqueue(L10n.tr("ui.09e555447e"))
            }
            return
        }
        // appendItemsToQueue toasts the added/missing counts itself.
        queueCoordinator.appendItemsToQueue(toAppend)
        if alreadyQueued > 0 {
            toasts.enqueue(L10n.tr("ui.8bfb68e82e", Int64(alreadyQueued)))
        }
    }
}

/// Background half of the orphan routing write: hash, then write both
/// per-file dimensions so the last routing wins there too (a standard
/// clears any remembered source, a source clears any remembered
/// standard, automatic clears both). A free function so the detached
/// task captures only Sendable values. Failures come back as messages
/// for the caller to record: a transaction failure kills the batch; a
/// fingerprint failure only skips that song (the first one reported).
private func writeFileRouting(
    urls: [URL], routing: ItemRouting, store: SongPreferencesStore
) -> (writtenPaths: [String], transactionFailure: String?, fingerprintFailure: String?) {
    var entries: [(hash: String, path: String)] = []
    var fingerprintFailure: String?
    for url in urls {
        do {
            entries.append((hash: try store.fingerprint(of: url), path: url.path))
        } catch {
            if fingerprintFailure == nil { fingerprintFailure = error.localizedDescription }
        }
    }
    guard !entries.isEmpty else { return ([], nil, fingerprintFailure) }
    do {
        try store.setStandardOverrides(
            entries.map { (hash: $0.hash, standard: routing.standard, path: $0.path) })
        try store.setPlaybackSources(
            entries.map { (hash: $0.hash, playbackSource: routing.source, path: $0.path) })
    } catch {
        return ([], error.localizedDescription, fingerprintFailure)
    }
    return (entries.map(\.path), nil, fingerprintFailure)
}
