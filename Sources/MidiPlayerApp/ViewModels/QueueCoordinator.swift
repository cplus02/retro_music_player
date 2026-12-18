// SPDX-License-Identifier: GPL-3.0-or-later
// Queue and playlist coordination extracted from the view model: the
// pending queue, saved-playlist CRUD and system-open handling. Song
// loading/playback itself stays with the view model and transport; this
// coordinator reaches them only through the weak closures supplied by
// the view model at composition time.

import AppKit
import Foundation
import MidiEngineKit
import UniformTypeIdentifiers

@MainActor
@Observable
public final class QueueCoordinator {
    public let queue = PlaybackQueueCoordinator()
    public internal(set) var queueIndex: Int?
    public internal(set) var queueCount: Int?
    public var pendingListDoc: PlaylistDocument?
    public var pendingPlayDoc: PlaylistDocument?
    public var pendingSystemOpenURLs: [URL]?
    public internal(set) var recentlyDeletedList: PlaylistDocument?
    public private(set) var isAutoAdvancing = false
    var queueUndoDeadline: Date?
    public var queueIndexMirrorNote = ""

    let playlistStore: PlaylistStore
    let library: LibraryStore
    let engine: MIDIPlayerEngine
    let settings: SettingsStore
    let toasts: ToastCenter

    var loadSongAction: (URL) async -> Void = { _ in }
    var playAction: () async -> Void = {}
    var hasSongProvider: () -> Bool = { false }
    var currentSongURLProvider: () -> URL? = { nil }
    var resetSongStateAction: () -> Void = {}
    var clearVoicesAction: () -> Void = {}
    var syncPlaylistStandardsAction: () -> Void = {}
    var refreshSynthCatalogAction: () -> Void = {}
    var requestSynthRefreshAction: () -> Void = {}
    var closePlaylistAction: () -> Void = {}
    var openURLsAction: ([URL]) async -> Void = { _ in }
    var playNowAction: (URL) async -> Void = { _ in }
    var onAutoAdvanceFinishedAction: (() -> Void)?
    /// Fired at the end of every `syncQueueState` (Now Playing refresh).
    var onQueueStateChanged: (() -> Void)?

    init(
        playlistStore: PlaylistStore, library: LibraryStore,
        engine: MIDIPlayerEngine, settings: SettingsStore, toasts: ToastCenter
    ) {
        self.playlistStore = playlistStore
        self.library = library
        self.engine = engine
        self.settings = settings
        self.toasts = toasts
    }

    // MARK: - Queue / playlist coordination

    /// Items already handed to the library's background duration scan
    /// (by item id): each queue item is indexed exactly once per session.
    private var durationIndexedItemIDs: Set<UUID> = []

    func syncQueueState() {
        if queue.queue.isEmpty {
            queueIndex = nil
            queueCount = nil
        } else {
            queueCount = queue.queue.count
            if let cur = queue.currentIndex {
                queueIndex = cur + 1  // 1-based display ("3 / 12")
            } else {
                queueIndex = nil
            }
        }
        indexQueueFilesForDurationScan()
        playlistStore.saveSession(queue.snapshot())
        onQueueStateChanged?()
    }

    /// Flushes any debounced queue session write immediately (e.g. on app quit).
    public func flushSessionNow() {
        playlistStore.saveSessionNow(queue.snapshot())
    }

    /// Every queue item's file enters the library's background scan
    /// exactly once. All queue-populating paths (playlist playback,
    /// session restore, drag-and-drop, system open) funnel through
    /// `syncQueueState`, so durations fill in no matter where the
    /// items came from; items the library never scanned would
    /// otherwise sit at "--:--" forever.
    private func indexQueueFilesForDurationScan() {
        let fresh = queue.queue.filter { !durationIndexedItemIDs.contains($0.id) }
        guard !fresh.isEmpty else { return }
        durationIndexedItemIDs.formUnion(fresh.map(\.id))
        let urls = fresh.compactMap { BookmarkResolver.resolve($0).url }
        guard !urls.isEmpty else { return }
        library.add(urls: urls)
    }

    public func openList(_ doc: PlaylistDocument, force: Bool = false) {
        indexDocumentFilesForDurationScan(doc)
        if force {
            queue.forceLoad(doc)
        } else if queue.loadListCopy(doc) == .needsConfirm {
            pendingListDoc = doc
            return
        }
        syncQueueState()
    }

    public func confirmPendingList(saveFirst: Bool?) async {
        guard let doc = pendingListDoc else { return }
        pendingListDoc = nil
        if saveFirst == true {
            await saveQueue()
        }
        queue.forceLoad(doc)
        syncQueueState()
    }

    /// 載入播放清單時，把它的曲目送進曲庫背景掃描：沒掃過的檔案不會有時長，
    /// 掃描完成後佇列與清單明細都經由 durationLookup 補上顯示。
    private func indexDocumentFilesForDurationScan(_ doc: PlaylistDocument) {
        let urls = doc.items.compactMap { BookmarkResolver.resolve($0).url }
        guard !urls.isEmpty else { return }
        library.add(urls: urls)
    }

    public func playQueueItem(at index: Int) async {
        queue.play(at: index)
        syncQueueState()
        guard let item = queue.currentItem else { return }
        // 記下期望的 URL：載入失敗或缺檔時不續播舊歌（loadQueueItem 缺檔會先卸載）。
        let expected = BookmarkResolver.resolve(item).url?.standardizedFileURL
        await loadQueueItem(item)
        if hasSongProvider(), let expected, currentSongURLProvider()?.standardizedFileURL == expected {
            await playAction()
        }
    }

    public func stepNext() async {
        guard let nxt = queue.nextIndex(auto: false) else { return }
        await playQueueItem(at: nxt)
    }

    public func stepPrevious() async {
        guard let prev = queue.previousIndex() else { return }
        await playQueueItem(at: prev)
    }

    public func toggleShuffle() {
        queue.setShuffle(!queue.shuffleEnabled)
        syncQueueState()
    }

    public func cycleQueueRepeat() {
        queue.cycleRepeat()
        syncQueueState()
    }

    /// Re-sorts the queue after files were added, per the 自動排序 setting
    /// (default A → Z). 播放中的歌曲位置指標由 coordinator 追蹤。
    /// `wasEmpty`: the queue had no songs before this add (current = new first).
    func applyAutoSort(wasEmpty: Bool = false) {
        switch settings.queueAutoSort {
        case .off: return
        case .ascending: queue.sort(ascending: true, selectFirst: wasEmpty)
        case .descending: queue.sort(ascending: false, selectFirst: wasEmpty)
        }
    }

    public func appendToQueue(urls: [URL], listID: UUID? = nil) {
        library.add(urls: urls)
        let items = urls.map { playlistStore.makeItem(for: $0) }
        if let listID, playlistStore.loadDocument(id: listID) != nil {
            playlistStore.addFiles(urls, to: listID)
            if queue.sourceListID == listID {
                let wasEmpty = queue.queue.isEmpty
                queue.appendItems(items)
                applyAutoSort(wasEmpty: wasEmpty)
                syncQueueState()
            }
        } else {
            let wasEmpty = queue.queue.isEmpty
            queue.appendItems(items)
            applyAutoSort(wasEmpty: wasEmpty)
            playlistStore.refreshMissing(for: queue.queue)
            syncQueueState()
        }
        if urls.count == 1, queue.queue.count == 1 {
            closePlaylistAction()
        }
        syncPlaylistStandardsAction()
        // 不在此自動載入：載入是 latest-wins，一個 fire-and-forget 的背景載入會
        // 與隨後的 playQueueItem/transport.play() 互cancel（測試與快速連點都會遇到）。
        // 清空後加歌的情境由 transport.play() 的 fallback（awaited）負責載入目前曲目。
    }

    // MARK: - Library index playback

    /// Opens the file/folder picker from a library page; picked songs join
    /// the queue (single file plays now) and are indexed automatically.
    public func addLibraryFiles() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = true
        panel.allowedContentTypes = MIDIFileIntake.contentTypes(includePlaylists: false)
        guard panel.runModal() == .OK else { return }
        Task { await openURLsAction(panel.urls) }
    }

    /// Double-click in the library: plays now, stays in the index.
    public func playLibraryEntry(_ entry: LibraryEntry) async {
        guard let url = BookmarkResolver.resolve(entry.item).url else {
            toasts.enqueue(DesignTokens.Copy.missingFile)
            return
        }
        await playNowAction(url)
    }

    /// Adds indexed songs to the end of the queue (missing files skipped).
    public func appendLibraryEntriesToQueue(_ entries: [LibraryEntry]) {
        let urls = entries.compactMap { BookmarkResolver.resolve($0.item).url }
        let missing = entries.count - urls.count
        guard !urls.isEmpty else {
            toasts.enqueue(missing > 0 ? L10n.tr("ui.f71b9527f7", Int64(missing)) : DesignTokens.Copy.noMIDIFound)
            return
        }
        appendToQueue(urls: urls)
        var note = DesignTokens.Copy.addedToQueue(urls.count)
        if missing > 0 { note += L10n.tr("ui.89eaa1cdd5", Int64(missing)) }
        toasts.enqueue(note)
    }

    public func saveQueue() async {
        defer { syncPlaylistStandardsAction() }
        if let sid = queue.sourceListID,
            var doc = playlistStore.loadDocument(id: sid)
        {
            doc.items = queue.queue
            playlistStore.save(doc)
            queue.markSaved(sourceID: doc.id, name: doc.name)
        } else {
            let doc = playlistStore.createPlaylist(
                named: queue.sourceListName ?? L10n.tr("copy.untitledList"), items: queue.queue)
            queue.markSaved(sourceID: doc.id, name: doc.name)
        }
        syncQueueState()
    }

    public func saveQueueAs(name: String) async {
        defer { syncPlaylistStandardsAction() }
        let doc = playlistStore.createPlaylist(named: name, items: queue.queue)
        queue.markSaved(sourceID: doc.id, name: doc.name)
        syncQueueState()
    }

    public func playNext(at index: Int) {
        queue.moveToPlayNext(from: index)
        syncQueueState()
    }

    public func moveQueue(from source: IndexSet, to destination: Int) {
        queue.move(from: source, to: destination)
        syncQueueState()
    }

    /// Sets the auto-sort applied whenever files are added (A→Z by default).
    public func setQueueAutoSort(_ mode: QueueAutoSort) {
        settings.queueAutoSort = mode
        // 切換到 A→Z／Z→A 時立刻套用一次，讓畫面與選擇一致。
        if mode != .off {
            applyAutoSort()
            syncQueueState()
        }
    }

    /// Sorts the whole queue (alphabetical by title). The playing song keeps
    /// playing; only its position in the list changes.
    public func sortQueue(by key: QueueSortKey = .title, ascending: Bool = true) {
        guard queue.queue.count > 1 else { return }
        queue.sort(by: key, ascending: ascending)
        syncQueueState()
    }

    /// Relinks one queue track to a new file, keeping its place and title
    /// (same as the saved list's relink). When the source list holds the
    /// track it is fixed there too, so the queue stays clean.
    public func relinkQueueItem(_ item: PlaylistItem, to url: URL) {
        guard let idx = queue.queue.firstIndex(where: { $0.id == item.id }) else { return }
        let fixed = BookmarkResolver.relinked(item, newURL: url)
        var syncedToSource = false
        if let sid = queue.sourceListID {
            let inList =
                playlistStore.loadDocument(id: sid)?.items.contains { $0.id == item.id } == true
            playlistStore.relink(item, in: sid, to: url)  // no-op when not in the list
            syncedToSource = inList && !queue.isDirty
        }
        queue.replaceItem(at: idx, with: fixed, markDirty: !syncedToSource)
        playlistStore.refreshMissing(for: [fixed])
        syncQueueState()
        toasts.enqueue(DesignTokens.Copy.relinked)
    }

    /// Appends a saved list's tracks to the end of the queue (no replace).
    public func appendListToQueue(id: UUID) {
        guard let doc = playlistStore.loadDocument(id: id) else {
            toasts.enqueue(DesignTokens.Copy.listUnreadable)
            return
        }
        let wasEmpty = queue.queue.isEmpty
        queue.appendItems(doc.items)
        applyAutoSort(wasEmpty: wasEmpty)
        playlistStore.refreshMissing(for: doc.items)
        syncQueueState()
        syncPlaylistStandardsAction()
        toasts.enqueue(DesignTokens.Copy.addedToQueue(doc.items.count))
    }

    /// Deletes a saved list; the toast offers 復原 (restores the same file).
    public func deleteList(id: UUID) {
        guard let doc = playlistStore.delete(id: id) else { return }
        recentlyDeletedList = doc
        toasts.enqueue(DesignTokens.Copy.deletedList(doc.name), action: .undoDeleteList)
    }

    public func restoreDeletedList() {
        guard let doc = recentlyDeletedList else { return }
        playlistStore.restore(doc)
        recentlyDeletedList = nil
        toasts.enqueue(DesignTokens.Copy.restoredList(doc.name))
    }

    public func removeQueue(at offsets: IndexSet) {
        queue.remove(at: offsets)
        queueUndoDeadline = Date().addingTimeInterval(10)
        syncQueueState()
        // 全刪成空佇列時比照清空：卸載引擎、清除殘留歌曲，避免播放鍵續播舊歌。
        // Task 內再檢查一次 isEmpty：若使用者已緊接著加入新歌，就不再卸載。
        if queue.queue.isEmpty {
            resetSongStateAction()
            clearVoicesAction()
            Task { [weak self] in
                guard let self else { return }
                guard self.queue.queue.isEmpty else { return }
                await self.engine.unload()
            }
        }
    }

    public func undoQueueRemove() {
        queue.undoRemove()
        syncQueueState()
        // 不在此自動載入（同 appendToQueue 的 latest-wins 考量）；
        // 復原後按播放會由 transport.play() fallback 載入目前曲目。
    }

    /// Clears the whole pending queue: keeps an undo snapshot, saves the
    /// empty session, stops/unloads the current song (so nothing keeps
    /// sounding in the background), and shows an undoable toast.
    public func clearQueue() async {
        guard !queue.queue.isEmpty else {
            toasts.enqueue(L10n.tr("ui.39445e0016"))
            return
        }
        queue.clear()
        syncQueueState()
        await engine.unload()
        resetSongStateAction()
        clearVoicesAction()
        toasts.enqueue(L10n.tr("ui.6ff730c452"), action: .undoQueue)
    }

    public func removeMissingTracks() {
        queue.removeMissing { playlistStore.isMissing($0) }
        syncQueueState()
        if queue.queue.isEmpty {
            resetSongStateAction()
            clearVoicesAction()
            Task { [weak self] in
                guard let self else { return }
                guard self.queue.queue.isEmpty else { return }
                await self.engine.unload()
            }
        }
    }

    func loadQueueItem(_ item: PlaylistItem) async {
        let resolved = BookmarkResolver.resolve(item)
        guard let url = resolved.url else {
            toasts.enqueue(L10n.tr("format.label", DesignTokens.Copy.missingFile, item.title))
            // 缺檔時卸載舊歌：否則佇列已指到新歌，播放鍵卻續播舊歌。
            await engine.unload()
            resetSongStateAction()
            clearVoicesAction()
            return
        }
        await loadSongAction(url)
        // Refresh stale bookmark silently (path fallback hit).
        if resolved.isStale, let sid = queue.sourceListID {
            playlistStore.relink(item, in: sid, to: url)
        }
    }

    /// Ended auto-advance: skips missing/corrupt files (one toast), wraps
    /// only when Repeat all/one; otherwise stops at the tail.
    func autoAdvance() async {
        isAutoAdvancing = true
        defer {
            isAutoAdvancing = false
            onAutoAdvanceFinishedAction?()
        }
        var skipped = 0
        var visited = Set<Int>()
        while let nxt = queue.nextIndex(auto: skipped == 0), visited.insert(nxt).inserted {
            queue.play(at: nxt)
            syncQueueState()
            guard let item = queue.currentItem else { return }
            let resolved = BookmarkResolver.resolve(item)
            guard let url = resolved.url else {
                skipped += 1
                continue
            }
            await loadSongAction(url)
            let expected = url.standardizedFileURL
            guard hasSongProvider(), currentSongURLProvider()?.standardizedFileURL == expected else {
                skipped += 1
                continue
            }
            await playAction()
            if skipped > 0 {
                toasts.enqueue(L10n.tr("ui.2c0b4ea9bd", Int64(skipped)))
            }
            return
        }
        if skipped > 0 { toasts.enqueue(L10n.tr("ui.2c0b4ea9bd", Int64(skipped))) }
        // Tail with Repeat off: stay at the end (engine already ended).
        syncQueueState()
    }

    static var untitledPlaylistName: String { L10n.tr("copy.untitledPlaylistName") }

    // MARK: - Create

    @discardableResult
    public func createPlaylist(named name: String, items: [PlaylistItem] = []) -> PlaylistDocument {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalName = trimmed.isEmpty ? Self.untitledPlaylistName : trimmed
        let doc = playlistStore.createPlaylist(named: finalName, items: freshItems(items))
        playlistStore.refreshMissing(for: doc.items)
        finishPlaylistChange()
        toasts.enqueue(L10n.tr("ui.5792e3fabc", "\(doc.name)"))
        return doc
    }

    /// Saves the current queue as a brand-new playlist (the queue keeps its state).
    @discardableResult
    public func saveQueueAsPlaylist(named name: String) -> PlaylistDocument {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalName = trimmed.isEmpty ? Self.untitledPlaylistName : trimmed
        let doc = playlistStore.createPlaylist(named: finalName, items: freshItems(queue.queue))
        finishPlaylistChange()
        toasts.enqueue(L10n.tr("ui.02392001d8", "\(doc.name)", Int64(doc.items.count)))
        return doc
    }

    // MARK: - Rename / duplicate / delete

    /// Returns false (and changes nothing) when the new name is blank or the list is unknown.
    @discardableResult
    public func renamePlaylist(id: UUID, to name: String) -> Bool {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, playlistStore.loadDocument(id: id) != nil else { return false }
        playlistStore.rename(id: id, to: trimmed)
        if queue.sourceListID == id {
            queue.updateSourceName(trimmed)
            syncQueueState()
        }
        finishPlaylistChange()
        toasts.enqueue(L10n.tr("ui.f74d85423b", "\(trimmed)"))
        return true
    }

    @discardableResult
    public func duplicatePlaylist(id: UUID) -> PlaylistDocument? {
        guard let copy = playlistStore.duplicate(id: id) else { return nil }
        finishPlaylistChange()
        toasts.enqueue(L10n.tr("ui.d934e9f3eb", "\(copy.name)"))
        return copy
    }

    /// Deletes the list file only (never the MIDI files). The toast offers 復原.
    /// If the queue was loaded from it, the queue keeps playing but is unlinked.
    public func deletePlaylist(id: UUID) {
        let wasSource = queue.sourceListID == id
        deleteList(id: id)
        if wasSource {
            queue.detachSource()
            syncQueueState()
        }
        finishPlaylistChange()
    }

    // MARK: - Items

    /// Adds MIDI files / folders (folders are expanded). Duplicates are skipped.
    public func addFilesToPlaylist(_ urls: [URL], listID: UUID) {
        let files = MIDIFileIntake.midiFiles(in: urls)
        guard !files.isEmpty else {
            toasts.enqueue(L10n.tr("ui.957c600f66"))
            return
        }
        library.add(urls: files)
        addItemsToPlaylist(files.map { playlistStore.makeItem(for: $0) }, listID: listID)
    }

    public func addItemsToPlaylist(_ items: [PlaylistItem], listID: UUID) {
        guard let before = playlistStore.loadDocument(id: listID) else {
            toasts.enqueue(DesignTokens.Copy.listUnreadable)
            return
        }
        let result = playlistStore.appendItems(items, to: listID)
        // The queue is a copy of its source list: keep both in step so a later
        // 儲存 cannot overwrite the new songs.
        if result.added > 0, queue.sourceListID == listID,
            let after = playlistStore.loadDocument(id: listID)
        {
            let known = Set(before.items.map(\.id))
            let fresh = after.items.filter { !known.contains($0.id) }
            if !fresh.isEmpty {
                let wasEmpty = queue.queue.isEmpty
                queue.appendItems(fresh)
                applyAutoSort(wasEmpty: wasEmpty)
                syncQueueState()
            }
        }
        finishPlaylistChange()
        let name = before.name
        var note =
            result.added > 0
            ? L10n.tr("ui.1eae86ee47", Int64(result.added), "\(name)")
            : L10n.tr("ui.7458eaefa5", "\(name)")
        if result.skippedDuplicates > 0 { note += L10n.tr("ui.6b811356ea", Int64(result.skippedDuplicates)) }
        toasts.enqueue(note)
    }

    public func removeItemsFromPlaylist(ids: Set<UUID>, listID: UUID) {
        guard !ids.isEmpty else { return }
        playlistStore.removeItems(ids: ids, from: listID)
        finishPlaylistChange()
        toasts.enqueue(L10n.tr("ui.418af505d1", Int64(ids.count)))
    }

    public func movePlaylistItems(from source: IndexSet, to destination: Int, in listID: UUID) {
        playlistStore.moveItems(from: source, to: destination, in: listID)
        finishPlaylistChange()
    }

    // MARK: - Panels / playback shortcuts

    /// 新增曲目…: pick MIDI files and/or folders for one playlist.
    public func pickFilesForPlaylist(listID: UUID) {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.message = L10n.tr("ui.45889b9e5c")
        panel.allowedContentTypes = MIDIFileIntake.contentTypes(includePlaylists: false)
        guard panel.runModal() == .OK else { return }
        addFilesToPlaylist(panel.urls, listID: listID)
    }

    /// 匯出清單為 M3U…: save panel + the store's exporter.
    public func exportPlaylistM3U(id: UUID) {
        guard let doc = playlistStore.loadDocument(id: id) else {
            toasts.enqueue(DesignTokens.Copy.listUnreadable)
            return
        }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [UTType(filenameExtension: "m3u8") ?? .data]
        panel.nameFieldStringValue = "\(doc.name).m3u8"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try playlistStore.exportM3U(listID: id, to: url)
            toasts.enqueue(L10n.tr("ui.73c15b7070", Int64(doc.items.count)))
        } catch {
            toasts.enqueue(L10n.tr("ui.580041f4d1", "\(error.localizedDescription)"))
        }
    }

    /// 播放此清單: 待播清單有曲目時先請使用者確認清空（見 `pendingPlayDoc`），
    /// 同意後以此清單取代並從第一首開始播；待播清單為空則直接加入並播放。
    /// 回傳 true 代表已直接開始播放（視窗據此切到「正在播放」）；
    /// false 代表在等使用者確認，或清單讀不到／沒有曲目。
    @discardableResult
    public func playPlaylist(id: UUID) -> Bool {
        guard let doc = playlistStore.loadDocument(id: id) else {
            toasts.enqueue(DesignTokens.Copy.listUnreadable)
            return false
        }
        guard !doc.items.isEmpty else {
            toasts.enqueue(L10n.tr("ui.78a369a902"))
            return false
        }
        if queue.queue.isEmpty {
            Task { await startPlaylist(doc) }
            return true
        }
        pendingPlayDoc = doc
        return false
    }

    /// 使用者在確認視窗按「清空並播放」。清單由視窗的 `presenting` 傳入：
    /// 按鈕觸發時 SwiftUI 會先把 `pendingPlayDoc` 設回 nil，不能再從它讀。
    public func confirmPlayPlaylist(_ doc: PlaylistDocument) async {
        pendingPlayDoc = nil
        await startPlaylist(doc)
    }

    private func startPlaylist(_ doc: PlaylistDocument) async {
        queue.forceLoad(doc)
        syncQueueState()
        syncPlaylistStandardsAction()
        await playQueueItem(at: 0)
    }

    /// 在播放清單明細雙擊曲目：待播清單有內容時要先問使用者（加入／取代並播放／取消），
    /// 空的則直接取代並播放（沒有東西會被覆蓋，不必詢問）。
    /// 回傳 true 代表需要詢問，由視窗跳出選項；false 代表已直接處理。
    @discardableResult
    public func requestPlayPlaylistTrack(_ doc: PlaylistDocument, at index: Int) -> Bool {
        if queue.queue.isEmpty {
            Task { await replaceQueueAndPlay(doc, at: index) }
            return false
        }
        return true
    }

    /// 「取代並播放」：以此清單取代待播清單，並立即播放被雙擊的曲目。
    public func replaceQueueAndPlay(_ doc: PlaylistDocument, at index: Int) async {
        openList(doc, force: true)
        guard !queue.queue.isEmpty else { return }
        await playQueueItem(at: min(max(index, 0), queue.queue.count - 1))
    }

    /// 「加入待播清單」：只把該曲目附加到尾端，不動目前播放。
    public func appendPlaylistTrackToQueue(_ item: PlaylistItem) {
        appendItemsToQueue([item])
    }

    /// 加入待播清單 for playlist rows: missing files are skipped (and said so).
    public func appendItemsToQueue(_ items: [PlaylistItem]) {
        var urls: [URL] = []
        var missing = 0
        for item in items {
            if let url = BookmarkResolver.resolve(item).url {
                urls.append(url)
            } else {
                missing += 1
            }
        }
        guard !urls.isEmpty else {
            if missing > 0 { toasts.enqueue(L10n.tr("ui.f71b9527f7", Int64(missing))) }
            return
        }
        appendToQueue(urls: urls)
        var note = DesignTokens.Copy.addedToQueue(urls.count)
        if missing > 0 { note += L10n.tr("ui.89eaa1cdd5", Int64(missing)) }
        toasts.enqueue(note)
    }

    // MARK: - Helpers

    /// Copies with new ids so one song can live in several lists.
    private func freshItems(_ items: [PlaylistItem]) -> [PlaylistItem] {
        items.map { item in
            var copy = item
            copy.id = UUID()
            return copy
        }
    }

    private func finishPlaylistChange() {
        syncPlaylistStandardsAction()
        refreshSynthCatalogAction()
        requestSynthRefreshAction()
    }
    /// Handles Finder/LaunchServices open URLs (cold start + running).
    /// - Single supported file: replace queue with that track, load + transport.play.
    /// - Multiple: sort by path, append to queue, load + transport.play the first
    ///   playable track, skip missing/corrupt files with one toast.
    @discardableResult
    public func handleSystemOpen(urls: [URL]) async -> SystemOpenOutcome {
        let (supported, skipped) = planSystemOpen(urls: urls)
        guard !supported.isEmpty else {
            if skipped > 0 { toasts.enqueue(L10n.tr("ui.fb27b30b4b", Int64(skipped))) }
            return .ignored(skipped: skipped)
        }
        if queue.isDirty {
            pendingSystemOpenURLs = supported
            return .needsConfirm(supported)
        }
        return await performSystemOpen(supported: supported, skipped: skipped)
    }

    /// Resolves a pending dirty-queue confirmation for system open.
    /// - saveFirst true: save queue, then open. false: discard, then open.
    ///   nil: cancel (keep queue, clear pending).
    @discardableResult
    public func confirmPendingSystemOpen(saveFirst: Bool?) async -> SystemOpenOutcome? {
        guard let pending = pendingSystemOpenURLs else { return nil }
        guard let saveFirst else {
            pendingSystemOpenURLs = nil
            return nil
        }
        if saveFirst { await saveQueue() }
        pendingSystemOpenURLs = nil
        // Discard path: force-clear the dirty flag by resetting via loadSingle
        // / append flow below (both reset dirty through coordinator loads).
        return await performSystemOpen(supported: pending, skipped: 0)
    }

    private func performSystemOpen(supported: [URL], skipped: Int) async -> SystemOpenOutcome {
        library.add(urls: supported)
        if supported.count == 1, let url = supported.first {
            let item = playlistStore.makeItem(for: url)
            queue.loadSingle(item)
            syncQueueState()
            await loadSongAction(url)
            if hasSongProvider() {
                await playAction()
                if skipped > 0 { toasts.enqueue(L10n.tr("ui.4a8b5a6272", Int64(skipped))) }
                return .openedSingle(url)
            }
            toasts.enqueue(L10n.tr("ui.eb66ad9089"))
            return .ignored(skipped: skipped + 1)
        }
        // Multi-file: append (then auto-sort) and start from the first
        // playable track so existing queue content is preserved.
        let items = supported.map { playlistStore.makeItem(for: $0) }
        let wasEmpty = queue.queue.isEmpty
        queue.appendItems(items)
        applyAutoSort(wasEmpty: wasEmpty)
        syncQueueState()
        // 排序後新檔案的位置會變：依它們在佇列中的實際順序，從第一個可播的開始。
        let ordered = zip(supported, items)
            .compactMap { url, item in
                queue.queue.firstIndex(where: { $0.id == item.id }).map { (index: $0, url: url) }
            }
            .sorted { $0.index < $1.index }
        var firstOK: URL?
        var failed = 0
        for entry in ordered {
            queue.play(at: entry.index)
            syncQueueState()
            await loadSongAction(entry.url)
            if hasSongProvider() {
                firstOK = entry.url
                break
            }
            failed += 1
        }
        guard let firstOK else {
            toasts.enqueue(L10n.tr("ui.8e43881879"))
            return .ignored(skipped: skipped + supported.count)
        }
        await playAction()
        let totalSkipped = skipped + failed
        if totalSkipped > 0 { toasts.enqueue(L10n.tr("ui.d96942643f", Int64(totalSkipped))) }
        return .openedQueue(start: firstOK, total: supported.count, skipped: totalSkipped)
    }
}
