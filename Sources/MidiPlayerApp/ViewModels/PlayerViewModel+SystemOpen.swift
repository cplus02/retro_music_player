// SPDX-License-Identifier: GPL-3.0-or-later
// U12: single-window system open handling (Finder double-click / multi-select).
// Reuses the same PlayerViewModel + MIDIPlayerEngine; never opens a second
// window or rebuilds the engine. Dirty-queue (●) requests hit the D8
// save/discard/cancel gate instead of silently dropping edits.

import Foundation

extension PlayerViewModel {
    /// Handles Finder/LaunchServices open URLs (cold start + running).
    /// - Single supported file: replace queue with that track, load + transport.play.
    /// - Multiple: sort by path, append to queue, load + transport.play the first
    ///   playable track, skip missing/corrupt files with one toast.
    @discardableResult
    public func handleSystemOpen(urls: [URL]) async -> SystemOpenOutcome {
        let (supported, skipped) = planSystemOpen(urls: urls)
        guard !supported.isEmpty else {
            if skipped > 0 { toasts.enqueue("不支援的檔案格式，已略過 \(skipped) 個") }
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
            await load(url: url)
            if hasSong {
                await transport.play()
                if skipped > 0 { toasts.enqueue("已略過 \(skipped) 個不支援的檔案") }
                return .openedSingle(url)
            }
            toasts.enqueue("無法開啟該檔案，已略過")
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
            await load(url: entry.url)
            if hasSong {
                firstOK = entry.url
                break
            }
            failed += 1
        }
        guard let firstOK else {
            toasts.enqueue("所選檔案皆無法開啟，已略過")
            return .ignored(skipped: skipped + supported.count)
        }
        await transport.play()
        let totalSkipped = skipped + failed
        if totalSkipped > 0 { toasts.enqueue("已略過 \(totalSkipped) 個不支援或損壞的檔案") }
        return .openedQueue(start: firstOK, total: supported.count, skipped: totalSkipped)
    }
}
