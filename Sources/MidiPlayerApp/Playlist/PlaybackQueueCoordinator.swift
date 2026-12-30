// SPDX-License-Identifier: GPL-3.0-or-later
// queue vs saved-list coordination. Loading a list copies into the
// queue; queue edits set dirty (●) until ⌘S writes back. Shuffle uses a
// no-repeat bag; Repeat is independent from in-song Loop.

import Foundation

/// Sort key for the queue (alphabetical first; more keys can be added).
public enum QueueSortKey: Sendable, Equatable {
    case title
}

/// Load gate outcome (dirty queue must confirm before being replaced).
public enum QueueLoadGate: Sendable, Equatable {
    case loaded
    case needsConfirm
}

@MainActor
@Observable
public final class PlaybackQueueCoordinator {
    @ObservationIgnored private(set) var revision = 0
    public private(set) var queue: [PlaylistItem] = [] {
        didSet { revision &+= 1 }
    }
    public private(set) var currentIndex: Int?
    public var shuffleEnabled = false
    public var repeatMode: RepeatMode = .off
    /// ● — queue differs from its source list.
    public private(set) var isDirty = false
    public private(set) var sourceListID: UUID?
    public private(set) var sourceFolderID: UUID?
    public private(set) var sourceListName: String?

    private var bag: [Int] = []
    private var shuffleBagInitialized = false
    private var undoStack: [(item: PlaylistItem, index: Int)] = []
    private var clearBackup:
        (
            items: [PlaylistItem], index: Int?, shuffle: Bool, repeatMode: RepeatMode,
            dirty: Bool, sourceID: UUID?, sourceName: String?, sourceFolderID: UUID?
        )?

    public init() {}

    public var count: Int { queue.count }
    public var currentItem: PlaylistItem? {
        guard let i = currentIndex, queue.indices.contains(i) else { return nil }
        return queue[i]
    }

    /// Restores a saved session; the source list's name is not part of the
    /// session file, so the caller passes it when the list still exists.
    public func restore(session: QueueSession, sourceListName: String? = nil) {
        self.sourceListName = sourceListName
        // Session items are the queue's own saved copies: keep their ids (and
        // routing), uniquing only duplicates an old session may carry.
        queue = session.items.uniquingItemIDs()
        currentIndex = session.currentIndex.flatMap { queue.indices.contains($0) ? $0 : nil }
        shuffleEnabled = session.shuffleEnabled
        repeatMode = session.repeatMode
        sourceListID = session.sourceListID
        sourceFolderID = session.sourceListID == nil ? session.sourceFolderID : nil
        isDirty = false
        bag = []
        shuffleBagInitialized = false
    }

    public func snapshot(sourceListID: UUID? = nil, sourceFolderID: UUID? = nil) -> QueueSession {
        let effectiveListID = sourceListID ?? self.sourceListID
        let effectiveFolderID =
            effectiveListID == nil ? (sourceFolderID ?? self.sourceFolderID) : nil
        return QueueSession(
            items: queue, currentIndex: currentIndex,
            shuffleEnabled: shuffleEnabled, repeatMode: repeatMode,
            sourceListID: effectiveListID, sourceFolderID: effectiveFolderID)
    }

    // MARK: - Loading

    @discardableResult
    public func loadListCopy(_ doc: PlaylistDocument) -> QueueLoadGate {
        if isDirty, doc.id != sourceListID { return .needsConfirm }
        forceLoad(doc)
        return .loaded
    }

    public func forceLoad(_ doc: PlaylistDocument) {
        // Queue copies are independent of the source list items: fresh ids,
        // routing (and everything else) preserved.
        queue = doc.items.withIndependentIDs()
        currentIndex = queue.isEmpty ? nil : 0
        sourceListID = doc.id
        sourceFolderID = nil
        sourceListName = doc.name
        isDirty = false
        bag = []
        shuffleBagInitialized = false
    }

    /// Loads a folder snapshot copy: the queue mirrors the folder contents
    /// without the folder becoming a stored playlist.
    public func loadFolderCopy(items: [PlaylistItem], sourceFolderID: UUID, sourceName: String) {
        queue = items.withIndependentIDs()
        currentIndex = queue.isEmpty ? nil : 0
        sourceListID = nil
        self.sourceFolderID = sourceFolderID
        sourceListName = sourceName
        isDirty = false
        bag = []
        shuffleBagInitialized = false
    }

    public func loadSingle(_ item: PlaylistItem) {
        queue = [item.withIndependentID()]
        currentIndex = 0
        sourceListID = nil
        sourceFolderID = nil
        sourceListName = nil
        isDirty = false
        bag = []
        shuffleBagInitialized = false
    }

    // MARK: - Editing (all set dirty)

    public func appendItems(_ items: [PlaylistItem]) {
        let oldCount = queue.count
        // Each appended occurrence is an independent copy (fresh id, routing
        // preserved), so the same file/item may be queued repeatedly.
        queue.append(contentsOf: items.withIndependentIDs())
        if currentIndex == nil, !queue.isEmpty { currentIndex = 0 }
        if !items.isEmpty {
            isDirty = true
            if shuffleEnabled && shuffleBagInitialized {
                let newIndices = (oldCount..<queue.count).filter { $0 != currentIndex }
                bag.append(contentsOf: newIndices)
                bag.shuffle()
            }
        }
    }

    public func remove(at offsets: IndexSet) {
        let sorted = offsets.sorted(by: >)
        for i in sorted where queue.indices.contains(i) {
            undoStack.append((queue[i], i))
            queue.remove(at: i)
            if let cur = currentIndex {
                if i == cur {
                    currentIndex = queue.isEmpty ? nil : min(cur, queue.count - 1)
                } else if i < cur {
                    currentIndex = cur - 1
                }
            }
            bag = bag.compactMap { idx in
                if idx == i { return nil }
                return idx > i ? idx - 1 : idx
            }
        }
        if !sorted.isEmpty { isDirty = true }
    }

    public func removeMissing(resolver: (PlaylistItem) -> Bool) {
        let condemned = queue.indices.filter { resolver(queue[$0]) }
        for i in condemned.reversed() {
            undoStack.append((queue[i], i))
            queue.remove(at: i)
            bag = bag.compactMap { idx in
                if idx == i { return nil }
                return idx > i ? idx - 1 : idx
            }
        }
        if !condemned.isEmpty { isDirty = true }
        if let cur = currentIndex {
            currentIndex = queue.isEmpty ? nil : min(cur, queue.count - 1)
        }
    }

    public func undoRemove() {
        if let backup = clearBackup {
            clearBackup = nil
            queue = backup.items
            currentIndex = backup.index
            shuffleEnabled = backup.shuffle
            repeatMode = backup.repeatMode
            isDirty = backup.dirty
            sourceListID = backup.sourceID
            sourceFolderID = backup.sourceFolderID
            sourceListName = backup.sourceName
            bag = []
            shuffleBagInitialized = false
            return
        }
        guard let last = undoStack.popLast() else { return }
        let idx = min(last.index, queue.count)
        queue.insert(last.item, at: idx)
        if let cur = currentIndex, idx <= cur { currentIndex = cur + 1 }
        if currentIndex == nil { currentIndex = idx }
        bag = bag.map { $0 >= idx ? $0 + 1 : $0 }
        if shuffleEnabled && shuffleBagInitialized && idx != currentIndex {
            bag.append(idx)
            bag.shuffle()
        }
        isDirty = true
    }

    public var canUndo: Bool { !undoStack.isEmpty || clearBackup != nil }

    /// Clears the whole queue (keeps a restore snapshot so `undoRemove()`
    /// brings everything back). Resets the current index and shuffle bag.
    public func clear() {
        guard !queue.isEmpty || currentIndex != nil || shuffleEnabled || sourceFolderID != nil else { return }
        clearBackup = (
            items: queue, index: currentIndex, shuffle: shuffleEnabled,
            repeatMode: repeatMode, dirty: isDirty,
            sourceID: sourceListID, sourceName: sourceListName, sourceFolderID: sourceFolderID
        )
        queue = []
        currentIndex = nil
        shuffleEnabled = false
        bag = []
        shuffleBagInitialized = false
        sourceListID = nil
        sourceFolderID = nil
        sourceListName = nil
        isDirty = true
    }

    public func move(from source: IndexSet, to destination: Int) {
        var dest = destination
        // Capture the current item's identity before mutating: after the
        // array changes, `currentIndex` may point at a different item.
        let movingCurrentID = currentItem?.id
        let moving = source.sorted().map { queue[$0] }
        for i in source.sorted(by: >) {
            queue.remove(at: i)
            if i < dest { dest -= 1 }
        }
        let insertAt = min(max(dest, 0), queue.count)
        queue.insert(contentsOf: moving, at: insertAt)
        if let movingCurrentID {
            currentIndex = queue.firstIndex(where: { $0.id == movingCurrentID })
        }
        if !moving.isEmpty { isDirty = true }
        bag = []
        shuffleBagInitialized = false
    }

    /// Reorders the whole queue by title. Natural, case/width/diacritic-
    /// insensitive compare ("track 2" < "track 10"); stable, so equal titles
    /// keep their current relative order. The playing item stays current.
    /// No-op (and not dirty) when the order would not change.
    /// `selectFirst`: the queue was empty before files were added, so "current"
    /// is only the auto-picked first slot; point it at the new first song.
    public func sort(
        by key: QueueSortKey = .title, ascending: Bool = true, selectFirst: Bool = false
    ) {
        let indexed = queue.enumerated().map { (offset: $0.offset, item: $0.element) }
        let sorted = indexed.sorted { a, b in
            let order = Self.compare(a.item, b.item, key: key)
            if order == .orderedSame { return a.offset < b.offset }
            return ascending ? order == .orderedAscending : order == .orderedDescending
        }.map(\.item)
        guard sorted.map(\.id) != queue.map(\.id) else { return }
        let currentID = currentItem?.id
        queue = sorted
        if selectFirst {
            currentIndex = queue.isEmpty ? nil : 0
        } else if let currentID {
            currentIndex = queue.firstIndex(where: { $0.id == currentID })
        }
        isDirty = true
        bag = []
        shuffleBagInitialized = false
    }

    private static func compare(_ a: PlaylistItem, _ b: PlaylistItem, key: QueueSortKey)
        -> ComparisonResult
    {
        switch key {
        case .title:
            return a.title.compare(
                b.title,
                options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive, .numeric],
                range: nil, locale: .current)
        }
    }

    /// "下一首播放": moves one item right after the current one, keeping the
    /// source list identity and the current item (marks dirty).
    public func moveToPlayNext(from index: Int) {
        guard queue.indices.contains(index), index != currentIndex else { return }
        let target = (currentIndex ?? -1) + 1
        guard index != target else { return }
        move(from: IndexSet(integer: index), to: target)
    }

    /// Swaps one item in place (relink). Marks dirty unless the caller has
    /// already written the same change back to the source list.
    public func replaceItem(at index: Int, with item: PlaylistItem, markDirty: Bool = true) {
        guard queue.indices.contains(index) else { return }
        queue[index] = item
        if markDirty { isDirty = true }
    }

    /// Writes `routing` onto the queue items with the given ids (last write
    /// wins; `.automatic` is stored explicitly so it does not fall back to
    /// older per-file preferences). Ids and `currentIndex` are untouched, so
    /// selection and the playing position survive. The change lives only in
    /// the queue (and its saved session) — the source list is not written.
    /// Returns the ids that matched a queue item.
    @discardableResult
    public func setItemRouting(_ routing: ItemRouting, ids: Set<UUID>) -> Set<UUID> {
        guard !ids.isEmpty else { return [] }
        var matched = Set<UUID>()
        for index in queue.indices where ids.contains(queue[index].id) {
            queue[index].routing = routing
            matched.insert(queue[index].id)
        }
        if !matched.isEmpty { isDirty = true }
        return matched
    }

    /// Next index without consuming the shuffle bag (display only).
    public var upcomingIndex: Int? {
        guard !queue.isEmpty else { return nil }
        if shuffleEnabled { return bag.last }
        if repeatMode == .one { return currentIndex }
        let nxt = (currentIndex ?? -1) + 1
        if queue.indices.contains(nxt) { return nxt }
        return repeatMode == .all ? queue.startIndex : nil
    }

    /// Whether `nextIndex(auto: false)` would find a track. Read-only:
    /// never consumes or initializes the shuffle bag (system media keys
    /// poll this on every queue change).
    public var canStepNext: Bool {
        guard !queue.isEmpty else { return false }
        if shuffleEnabled {
            if !shuffleBagInitialized {
                var pool = queue.indices.filter { $0 != currentIndex }
                if pool.isEmpty, repeatMode == .all { pool = Array(queue.indices) }
                return !pool.isEmpty
            }
            return !bag.isEmpty || repeatMode == .all
        }
        let nxt = (currentIndex ?? -1) + 1
        if queue.indices.contains(nxt) { return true }
        return repeatMode == .all
    }

    /// Mirror of `previousIndex() != nil` (pure; repeat-all wraps).
    public var canStepPrevious: Bool { previousIndex() != nil }

    /// Read-only shuffle candidate pool: the indices `nextIndex(auto:false)`
    /// could still draw from across successive calls (while `currentIndex`
    /// stays fixed). Never touches `bag` or `shuffleBagInitialized` (system
    /// media keys and button states poll this). Mirrors `nextIndex(auto:false)`
    /// exactly: under repeat-all, draining `bag` refills with every index but
    /// `currentIndex` (falling back to all indices only when the queue has a
    /// single item).
    public var shuffleRemainingCandidates: [Int] {
        guard !queue.isEmpty else { return [] }
        let refill: () -> [Int] = {
            var pool = self.queue.indices.filter { $0 != self.currentIndex }
            if pool.isEmpty { pool = Array(self.queue.indices) }
            return pool
        }
        if !shuffleBagInitialized {
            return repeatMode == .all ? refill() : queue.indices.filter { $0 != currentIndex }
        }
        guard repeatMode == .all else { return bag }
        if bag.isEmpty { return refill() }
        var seen = Set(bag)
        var combined = bag
        for idx in refill() where seen.insert(idx).inserted {
            combined.append(idx)
        }
        return combined
    }

    public func play(at index: Int) {
        guard queue.indices.contains(index) else { return }
        currentIndex = index
    }

    /// The source list was renamed: follow it without touching the dirty flag.
    public func updateSourceName(_ name: String) {
        guard sourceListID != nil else { return }
        sourceListName = name
    }

    /// The source list was deleted: keep the songs (and what is playing), drop the link.
    public func detachSource() {
        sourceListID = nil
        sourceFolderID = nil
        sourceListName = nil
    }

    public func markSaved(sourceID: UUID?, name: String?) {
        isDirty = false
        sourceListID = sourceID
        sourceFolderID = nil
        sourceListName = name
    }

    // MARK: - Shuffle / repeat

    public func setShuffle(_ on: Bool) {
        shuffleEnabled = on
        bag = []
        shuffleBagInitialized = false
    }

    public func cycleRepeat() {
        repeatMode =
            switch repeatMode {
            case .off: .all
            case .all: .one
            case .one: .off
            }
    }

    /// Next index for manual (button) or auto (ended) advance. Auto skips
    /// nothing by itself; the caller skips missing files and toasts once.
    public func nextIndex(auto: Bool) -> Int? {
        guard !queue.isEmpty else { return nil }
        if repeatMode == .one, auto, let cur = currentIndex { return cur }
        if shuffleEnabled {
            if !shuffleBagInitialized {
                var pool = queue.indices.filter({ $0 != currentIndex })
                if pool.isEmpty, repeatMode == .all { pool = Array(queue.indices) }
                shuffleBagInitialized = true
                bag = pool.shuffled()
            } else if bag.isEmpty {
                guard repeatMode == .all else { return nil }
                var pool = queue.indices.filter({ $0 != currentIndex })
                if pool.isEmpty { pool = Array(queue.indices) }
                bag = pool.shuffled()
            }
            return bag.popLast()
        }
        let cur = currentIndex ?? -1
        let nxt = cur + 1
        if queue.indices.contains(nxt) { return nxt }
        if repeatMode == .all { return queue.startIndex }
        return nil
    }

    public func previousIndex() -> Int? {
        guard !queue.isEmpty else { return nil }
        let cur = currentIndex ?? queue.count
        let prev = cur - 1
        if queue.indices.contains(prev) { return prev }
        if repeatMode == .all { return queue.index(before: queue.endIndex) }
        return nil
    }
}
