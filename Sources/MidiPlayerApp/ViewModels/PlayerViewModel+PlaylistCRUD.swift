// SPDX-License-Identifier: GPL-3.0-or-later
// Playlist CRUD (create / rename / duplicate / delete / edit items) on top of
// PlaylistStore. Every change refreshes the 合成器種類 catalog right away so
// sidebar counts and the "來源清單" names never show stale data.

import AppKit
import Foundation
import UniformTypeIdentifiers

extension PlayerViewModel {
    static let untitledPlaylistName = "未命名播放清單"

    // MARK: - Create

    @discardableResult
    public func createPlaylist(named name: String, items: [PlaylistItem] = []) -> PlaylistDocument {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalName = trimmed.isEmpty ? Self.untitledPlaylistName : trimmed
        let doc = playlistStore.createPlaylist(named: finalName, items: freshItems(items))
        playlistStore.refreshMissing(for: doc.items)
        finishPlaylistChange()
        toasts.enqueue("已新增播放清單「\(doc.name)」")
        return doc
    }

    /// Saves the current queue as a brand-new playlist (the queue keeps its state).
    @discardableResult
    public func saveQueueAsPlaylist(named name: String) -> PlaylistDocument {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalName = trimmed.isEmpty ? Self.untitledPlaylistName : trimmed
        let doc = playlistStore.createPlaylist(named: finalName, items: freshItems(queue.queue))
        finishPlaylistChange()
        toasts.enqueue("已將待播清單存成播放清單「\(doc.name)」（\(doc.items.count) 首）")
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
        toasts.enqueue("已重新命名為「\(trimmed)」")
        return true
    }

    @discardableResult
    public func duplicatePlaylist(id: UUID) -> PlaylistDocument? {
        guard let copy = playlistStore.duplicate(id: id) else { return nil }
        finishPlaylistChange()
        toasts.enqueue("已複製播放清單「\(copy.name)」")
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
            toasts.enqueue("沒有可加入的 MIDI 檔案")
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
            ? "已加入 \(result.added) 首到「\(name)」"
            : "「\(name)」沒有新增曲目"
        if result.skippedDuplicates > 0 { note += "（略過 \(result.skippedDuplicates) 首重複）" }
        toasts.enqueue(note)
    }

    public func removeItemsFromPlaylist(ids: Set<UUID>, listID: UUID) {
        guard !ids.isEmpty else { return }
        playlistStore.removeItems(ids: ids, from: listID)
        finishPlaylistChange()
        toasts.enqueue("已從播放清單移除 \(ids.count) 首（檔案仍保留在電腦上）")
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
        panel.message = "選擇要加入播放清單的 MIDI 檔案或資料夾"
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
            toasts.enqueue("已匯出 \(doc.items.count) 首")
        } catch {
            toasts.enqueue("無法匯出：\(error.localizedDescription)")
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
            toasts.enqueue("這張播放清單還沒有曲目")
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
        syncPlaylistStandardsToInspector()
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
            if missing > 0 { toasts.enqueue("找不到檔案，已略過 \(missing) 首") }
            return
        }
        appendToQueue(urls: urls)
        var note = DesignTokens.Copy.addedToQueue(urls.count)
        if missing > 0 { note += "（\(missing) 首找不到，已略過）" }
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
        syncPlaylistStandardsToInspector()
        refreshSynthCatalog()
        requestSynthRefresh()
    }
}
