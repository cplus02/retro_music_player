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
        let overrides = songPreferences.standardOverridesByPath(Array(paths))
        let entries = SynthTrackCatalog.build(
            playlists: playlists, queue: queueCoordinator.queue.queue,
            inspectedByPath: library.entriesByNormalizedPath(),
            overridesByPath: overrides)
        var counts: [SynthCategory: Int] = [:]
        var byPath: [String: SynthCategory] = [:]
        for entry in entries {
            counts[entry.category, default: 0] += 1
            byPath[entry.normalizedPath] = entry.category
        }
        if entries != synthEntries { synthEntries = entries }
        if counts != synthCounts { synthCounts = counts }
        if byPath != synthCategoryByPath { synthCategoryByPath = byPath }
        if overrides != transport.standardOverrideByPath { transport.standardOverrideByPath = overrides }
    }

    /// 指定音源種類（列表右鍵，可多選）。Hashes are computed off-main; the
    /// whole batch is one SQLite transaction. No song has to be loaded.
    public func setStandardOverride(_ standard: MIDIStandard?, for items: [PlaylistItem]) {
        guard !items.isEmpty else { return }
        var seen = Set<String>()
        var urls: [URL] = []
        for item in items {
            guard !item.fallbackPath.isEmpty else { continue }
            let key = SynthTrackCatalog.key(for: item)
            guard seen.insert(key).inserted else { continue }
            if let url = BookmarkResolver.resolve(item).url {
                urls.append(url)
            } else {
                urls.append(URL(fileURLWithPath: item.fallbackPath))
            }
        }
        guard !urls.isEmpty else {
            toasts.enqueue(DesignTokens.Copy.missingFile)
            return
        }
        let store = songPreferences
        let batchURLs = urls
        let batchStandard = standard
        Task { [weak self] in
            let result = await Task.detached(priority: .userInitiated) {
                writeStandardOverrides(
                    urls: batchURLs, standard: batchStandard, store: store)
            }.value
            guard let self else { return }
            if let message = result.transactionFailure {
                self.persistenceHealth.recordMessage(.songPreferences, message)
                return
            }
            if let message = result.fingerprintFailure {
                self.persistenceHealth.recordMessage(.songPreferences, message)
            }
            guard !result.written.isEmpty else { return }
            self.refreshSynthCatalog()
            self.toasts.enqueue(
                standard.map { L10n.tr("ui.09b278c5cd", Int64(result.written.count), "\(displayName(for: $0))") }
                    ?? L10n.tr("ui.c1e1b80774", Int64(result.written.count))
            )
            // The playing song follows immediately when it was in the batch.
            if let current = self.songMetadata?.url {
                let key = SynthTrackCatalog.normalizedPath(current.path)
                if urls.contains(where: { SynthTrackCatalog.normalizedPath($0.path) == key }) {
                    await self.transport.setSongStandard(standard)
                }
            }
        }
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
        synthCategoryByPath[SynthTrackCatalog.key(for: item)] ?? .unidentified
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

    /// Double-click: plays the song. A song already in the queueCoordinator.queue just jumps
    /// there (no duplicate); otherwise it plays like a library song.
    public func playSynthEntry(_ entry: SynthTrackEntry) async {
        if let idx = queueCoordinator.queue.queue.firstIndex(where: {
            SynthTrackCatalog.key(for: $0) == entry.normalizedPath
        }) {
            await queueCoordinator.playQueueItem(at: idx)
            return
        }
        guard let url = BookmarkResolver.resolve(entry.item).url else {
            toasts.enqueue(DesignTokens.Copy.missingFile)
            return
        }
        await playNow(url: url)
    }

    /// Adds songs to the end of the queueCoordinator.queue; songs already queued and missing
    /// files are skipped (and said so).
    public func appendSynthEntriesToQueue(_ entries: [SynthTrackEntry]) {
        let queued = Set(queueCoordinator.queue.queue.map { SynthTrackCatalog.key(for: $0) })
        var urls: [URL] = []
        var alreadyQueued = 0
        var missing = 0
        for entry in entries {
            if queued.contains(entry.normalizedPath) {
                alreadyQueued += 1
            } else if let url = BookmarkResolver.resolve(entry.item).url {
                urls.append(url)
            } else {
                missing += 1
            }
        }
        guard !urls.isEmpty else {
            if missing > 0 {
                toasts.enqueue(L10n.tr("ui.f71b9527f7", Int64(missing)))
            } else if alreadyQueued > 0 {
                toasts.enqueue(L10n.tr("ui.09e555447e"))
            }
            return
        }
        queueCoordinator.appendToQueue(urls: urls)
        var note = DesignTokens.Copy.addedToQueue(urls.count)
        if alreadyQueued > 0 { note += L10n.tr("ui.8bfb68e82e", Int64(alreadyQueued)) }
        if missing > 0 { note += L10n.tr("ui.89eaa1cdd5", Int64(missing)) }
        toasts.enqueue(note)
    }
}

/// Background half of the batch standard write: hash, then one transaction.
/// A free function so the detached task captures only Sendable values.
/// Failures come back as messages for the caller to record: a transaction
/// failure kills the batch; a fingerprint failure only skips that song
/// (the first one is reported).
private func writeStandardOverrides(
    urls: [URL], standard: MIDIStandard?, store: SongPreferencesStore
) -> (
    written: [(hash: String, standard: MIDIStandard?, path: String?)],
    transactionFailure: String?, fingerprintFailure: String?
) {
    var out: [(hash: String, standard: MIDIStandard?, path: String?)] = []
    var fingerprintFailure: String?
    for url in urls {
        do {
            out.append(
                (hash: try store.fingerprint(of: url), standard: standard, path: url.path))
        } catch {
            if fingerprintFailure == nil { fingerprintFailure = error.localizedDescription }
        }
    }
    do {
        try store.setStandardOverrides(out)
    } catch {
        return ([], error.localizedDescription, fingerprintFailure)
    }
    return (out, nil, fingerprintFailure)
}
