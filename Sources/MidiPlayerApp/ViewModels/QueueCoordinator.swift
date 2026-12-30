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

/// 顯式切歌（下一首／上一首）的結果，區分「成功切換」「無合格候選」與
/// 「被更新的切歌操作取代」，避免快速連按媒體鍵時被取代的舊呼叫誤觸回頭
/// 或誤彈 Toast。
public enum QueueStepOutcome: Sendable, Equatable {
    case stepped
    case noCandidate(skippedShort: Bool)
    case superseded
}

/// 待確認的資料夾播放（待播佇列非空時先扣住，同意後以 loadFolderCopy
/// 載入，不建立假清單）。
public struct PendingFolderPlay: Identifiable, Equatable {
    public var folderID: UUID
    public var folderName: String
    public var items: [PlaylistItem]

    public init(folderID: UUID, folderName: String, items: [PlaylistItem]) {
        self.folderID = folderID
        self.folderName = folderName
        self.items = items
    }

    public init(folderID: UUID, items: [PlaylistItem]) {
        self.init(folderID: folderID, folderName: "", items: items)
    }

    public var id: UUID { folderID }
    public var name: String { folderName }
}

@MainActor
@Observable
public final class QueueCoordinator {
    public let queue = PlaybackQueueCoordinator()
    public internal(set) var queueIndex: Int?
    public internal(set) var queueCount: Int?
    public var pendingListDoc: PlaylistDocument?
    public var pendingPlayDoc: PlaylistDocument?
    public var pendingFolderPlay: PendingFolderPlay?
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
    /// UUID of the queue row currently being handed to the loader.
    /// Set immediately before each candidate load and cleared after,
    /// so PlayerViewModel resolves that row's latest routing instead
    /// of the file preference (same URL in two rows must not mix).
    var pendingRoutingItemID: UUID?
    /// The row whose routing governs the loading/loaded song: the row
    /// in flight when a load is running, otherwise the queue's current
    /// row. PlayerViewModel keeps the authoritative activeRoutingItemID
    /// for the loaded song itself.
    public var activeRoutingItemID: UUID? {
        pendingRoutingItemID ?? queue.currentItem?.id
    }
    var playAction: () async -> Void = {}
    var hasSongProvider: () -> Bool = { false }
    var currentSongURLProvider: () -> URL? = { nil }
    /// 剛載入完成的實際曲長（1.0x）：未知時長曲目的載入後複檢保底用。
    var currentSongDurationProvider: () -> Double? = { nil }
    /// 一次靜態探測的結果（同一次 `inspectSong` 解析同時取得曲長與段落數；
    /// 兩者皆 nil = 探測失敗，交載入複檢保底）。無副作用：不觸碰現場引擎、
    /// 不中斷原曲、不動 Now Playing 卡片（試載會把引擎與卡片切到候選短曲
    /// 再卸載，造成停播與卡片閃跳）。預設走引擎的 static preflight。
    public struct SongProbeResult: Sendable {
        public var durationSeconds: Double?
        public var segmentCount: Int?
        public init(durationSeconds: Double? = nil, segmentCount: Int? = nil) {
            self.durationSeconds = durationSeconds
            self.segmentCount = segmentCount
        }
    }

    var inspectSongAction: (URL) async -> SongProbeResult = { url in
        guard let meta = try? await MIDIPlayerEngine.inspectSong(url: url) else {
            return SongProbeResult()
        }
        return SongProbeResult(
            durationSeconds: meta.durationSeconds, segmentCount: meta.segmentCount)
    }
    /// 剛載入完成的實際 segmentCount：載入後複檢零軌用（0 = 零軌）。
    var currentSongSegmentCountProvider: () -> Int? = { nil }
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

    /// Every queue item's file enters the library's background scan
    /// (by item id): each queue item is indexed exactly once per session.
    private var durationIndexedItemIDs: Set<UUID> = []

    struct QueueDuration {
        var knownSeconds = 0.0
        var unknownCount = 0

        var clock: String {
            DesignTokens.Copy.clockText(knownSeconds, hours: knownSeconds >= 3600)
        }
    }

    @ObservationIgnored private var durationCache: (
        queueRevision: Int, libraryRevision: Int, summary: QueueDuration
    )?

    /// Original duration of every slot, including duplicates, played and skipped tracks.
    /// Observe the array even on cache hits: queue.revision itself is observation-ignored.
    var queueDuration: QueueDuration {
        let items = queue.queue
        let revision = queue.revision
        let libraryRevision = library.revision
        if let cache = durationCache, cache.queueRevision == revision,
            cache.libraryRevision == libraryRevision
        {
            return cache.summary
        }
        var summary = QueueDuration()
        if !items.isEmpty {
            let lookup = library.durationLookup()
            for item in items {
                guard let seconds = knownDuration(of: item, lookup: lookup),
                    summary.knownSeconds + seconds < Double(Int.max)
                else {
                    summary.unknownCount += 1
                    continue
                }
                summary.knownSeconds += seconds
            }
        }
        durationCache = (revision, libraryRevision, summary)
        return summary
    }

    // MARK: - Short-track skip preference

    /// 來源清單的清單級設定（nil = 未覆寫，沿用系統級）。由
    /// `syncQueueState()` 統一刷新（單一事實來源），View body 絕不讀磁碟。
    public private(set) var sourceListSkipPreference: ShortTrackSkipPreference?
    /// 作用域標示用：來源清單名稱（清單存在時才有值）。
    public private(set) var sourceListSkipName: String?
    /// 快取的來源清單 id：同清單內切歌／排序不重複讀磁碟 JSON。
    private var cachedSourceListID: UUID?
    /// 單調遞增令牌：顯式切歌／autoAdvance／startPlaylist／playQueueItem
    /// 各遞增一次；跳過迴圈在每個 await 返回後比對，世代已變即中止舊迴圈
    /// （快速連按、中途雙擊不誤彈 Toast、不誤卸載）。
    private var navigationGeneration = 0

    /// 生效中的偏好：來源清單未覆寫時沿用系統級。
    var sessionSkip: ShortTrackSkipPreference? {
        didSet { onQueueStateChanged?() }
    }

    public var effectiveShortTrackSkip: ShortTrackSkipPreference {
        sessionSkip ?? sourceListSkipPreference ?? settings.shortTrackSkip
    }

    /// Popover 底部作用域標示：來源清單存在時回傳清單名，否則 nil（系統預設）。
    public var shortTrackSkipScopeName: String? {
        queue.sourceListID != nil ? sourceListSkipName : nil
    }

    /// 佇列項目的已知時長（1.0x 原長）：`item.durationSec`（有限且 >= 0，
    /// 0 秒檔是掃描出的真知識——純 SysEx／Reset 檔）優先，否則查曲庫掃描表
    /// （同樣收 >= 0）；兩者皆無回 nil（未知，交由靜態探測／載入複檢）。
    private func knownDuration(of item: PlaylistItem, lookup: (PlaylistItem) -> Double?) -> Double?
    {
        if let d = item.durationSec, d.isFinite, d >= 0 { return d }
        return lookup(item)
    }

    /// 已知時長 + 已解析路徑第二鍵：搬移檔案的 `fallbackPath` 未命中時，
    /// 以 bookmark 解析出的現行路徑再查一次曲庫表（同一份快取）。
    private func knownDuration(of item: PlaylistItem, url: URL, lookup: (PlaylistItem) -> Double?)
        -> Double?
    {
        if let known = knownDuration(of: item, lookup: lookup) { return known }
        if let byPath = library.duration(forPath: url.path), byPath.isFinite, byPath >= 0 {
            return byPath
        }
        return nil
    }

    // MARK: - Zero-track silent skip (segmentCount == 0)

    /// 已知 segmentCount：曲庫查表優先，未命中以已解析路徑第二鍵再查。
    /// 與時長無關——0 秒但有段落的檔回傳 >0，不會被誤判零軌。
    private func knownSegmentCount(
        of item: PlaylistItem, url: URL?, lookup: (PlaylistItem) -> Int?
    ) -> Int? {
        if let known = lookup(item) { return known }
        if let url, let byPath = library.segmentCount(forPath: url.path) { return byPath }
        return nil
    }

    /// 該索引是否為「已知零軌」（唯讀，不探測；缺檔回 false）。
    private func isKnownZeroTrack(at index: Int, _ segmentOf: (PlaylistItem) -> Int?) -> Bool {
        guard queue.queue.indices.contains(index) else { return false }
        let item = queue.queue[index]
        if let known = segmentOf(item) { return known == 0 }
        guard !item.bookmark.isEmpty, let url = BookmarkResolver.resolve(item).url,
            let byPath = library.segmentCount(forPath: url.path)
        else { return false }
        return byPath == 0
    }

    /// 無副作用靜態探測是否為零軌（探測失敗回 false，交載入複檢）。
    private func probeIsZeroTrack(_ url: URL) async -> Bool {
        await inspectSongAction(url).segmentCount == 0
    }

    /// 載入複檢：目前已載入歌曲的 segmentCount 是否為 0。
    private func loadedIsZeroTrack() -> Bool {
        currentSongSegmentCountProvider() == 0
    }

    /// 已知或探測判定為零軌（缺檔回 false，保留既有缺檔行為）。
    func isZeroTrackCandidate(at index: Int, segmentOf: (PlaylistItem) -> Int?) async -> Bool {
        guard queue.queue.indices.contains(index) else { return false }
        let item = queue.queue[index]
        guard let url = BookmarkResolver.resolve(item).url else { return false }
        if let known = knownSegmentCount(of: item, url: url, lookup: segmentOf) {
            return known == 0
        }
        return await probeIsZeroTrack(url)
    }

    /// 直接點播檔案（尚未進佇列）是否為零軌：曲庫已知或探測判定。
    func isZeroTrackFile(_ url: URL) async -> Bool {
        if let known = library.segmentCount(forPath: url.path) { return known == 0 }
        return await probeIsZeroTrack(url)
    }

    /// 目前曲目之後第一首可播曲的索引（順序鏈含 repeat 包回；缺檔與零軌
    /// 都略過），整輪皆不可播回 nil。供直接點播零軌檔時跳轉。
    func firstPlayableIndexAfterCurrentSkippingZeroTracks() async -> Int? {
        let segmentOf = library.segmentCountLookup()
        var visited = Set<Int>()
        var cursor = queue.currentIndex
        while let candidate = nextSequentialCandidate(after: cursor) {
            guard visited.insert(candidate).inserted else { return nil }
            cursor = candidate
            let item = queue.queue[candidate]
            guard let url = BookmarkResolver.resolve(item).url else { continue }
            if let known = knownSegmentCount(of: item, url: url, lookup: segmentOf) {
                if known > 0 { return candidate }
                continue
            }
            if await !probeIsZeroTrack(url) { return candidate }
        }
        return nil
    }

    /// 該索引是否為「已知短曲」（唯讀；可用性檢查用，不做任何探測）。
    /// 先走 O(1) 記憶體查表；僅未命中且項目帶有書籤時才解析書籤補查搬移路徑，
    /// 避免輪詢時在主執行緒無謂觸碰檔案系統。
    private func isKnownShort(
        at index: Int, _ skip: ShortTrackSkipPreference, _ durationOf: (PlaylistItem) -> Double?
    ) -> Bool {
        guard queue.queue.indices.contains(index) else { return false }
        let item = queue.queue[index]
        if let known = knownDuration(of: item, lookup: durationOf) {
            return skip.shouldSkip(durationSeconds: known)
        }
        guard !item.bookmark.isEmpty, let url = BookmarkResolver.resolve(item).url else {
            return false
        }
        guard let byPath = library.duration(forPath: url.path), byPath.isFinite, byPath >= 0 else {
            return false
        }
        return skip.shouldSkip(durationSeconds: byPath)
    }

    /// 短曲跳過啟用時，該方向是否存在「非已知短曲」候選（已知長曲或未知
    /// 待探測都算有）：系統媒體鍵 3 秒規則與控制中心按鈕狀態用。唯讀，
    /// 洗牌模式走未播池，零袋消耗。
    public var canStepNextConsideringShortSkip: Bool {
        canStepConsideringShortSkip(forward: true)
    }

    public var canStepPreviousConsideringShortSkip: Bool {
        canStepConsideringShortSkip(forward: false)
    }

    private func canStepConsideringShortSkip(forward: Bool) -> Bool {
        let skip = effectiveShortTrackSkip
        let durationOf = library.durationLookup()
        let segmentOf = library.segmentCountLookup()
        // 短曲（啟用時）與已知零軌（恆排除）都不是可用候選；未知待探測算有。
        func blocked(_ index: Int) -> Bool {
            isKnownZeroTrack(at: index, segmentOf)
                || (skip.enabled && isKnownShort(at: index, skip, durationOf))
        }
        if forward, queue.shuffleEnabled {
            return queue.shuffleRemainingCandidates.contains { !blocked($0) }
        }
        var cursor = queue.currentIndex
        var visited = Set<Int>()
        while let candidate: Int = forward
            ? nextSequentialCandidate(after: cursor) : previousCandidate(after: cursor)
        {
            guard visited.insert(candidate).inserted else { break }
            cursor = candidate
            if !blocked(candidate) { return true }
        }
        return false
    }

    /// 寫入入口：來源清單存在時寫清單級（不動系統級、不標記佇列 dirty），
    /// 否則寫系統級。寫入即記憶於該層級。寫完通知 `onQueueStateChanged`，
    /// 讓系統控制中心的按鈕狀態即時反映新的跳過可用性。
    public func updateShortTrackSkip(_ preference: ShortTrackSkipPreference) {
        sessionSkip = nil
        if let sid = queue.sourceListID, playlistStore.loadDocument(id: sid) != nil {
            playlistStore.updateShortTrackSkip(preference, for: sid)
            sourceListSkipPreference = preference
        } else {
            settings.shortTrackSkip = preference
            sourceListSkipPreference = nil
        }
        onQueueStateChanged?()
    }

    public func setShortTrackSkipEnabled(_ on: Bool) {
        var preference = effectiveShortTrackSkip
        preference.enabled = on
        updateShortTrackSkip(preference)
    }

    public func setShortTrackSkipThreshold(_ seconds: Int) {
        var preference = effectiveShortTrackSkip
        preference.thresholdSeconds = ShortTrackSkipPreference.clamped(seconds)
        updateShortTrackSkip(preference)
    }

    /// 對齊快取與來源清單（清單已刪自動退回系統級）。只在 syncQueueState
    /// 呼叫：所有佇列／來源變動路徑都匯經此處。同清單內零磁碟 I/O。
    private func refreshShortTrackSkipCache() {
        guard queue.sourceListID != cachedSourceListID else { return }
        // Session override（CLI `skip-short`）只屬於設定當下的佇列來源：
        // 換來源清單時清除，讓新清單的清單級設定生效，不被舊 session 蓋過。
        if sessionSkip != nil { sessionSkip = nil }
        reloadShortTrackSkipCache()
    }

    /// 強制重讀來源清單的偏好（偏好檔被外部更新等情境）。
    func reloadShortTrackSkipCache() {
        cachedSourceListID = queue.sourceListID
        if let sid = queue.sourceListID, let doc = playlistStore.loadDocument(id: sid) {
            sourceListSkipPreference = doc.shortTrackSkip
            sourceListSkipName = doc.name
        } else {
            sourceListSkipPreference = nil
            sourceListSkipName = nil
        }
    }

    /// 試載後發現是短曲：卸載並重置，播放列回到無歌狀態。
    private func unloadTriedShortSong() async {
        resetSongStateAction()
        clearVoicesAction()
        await engine.unload()
    }

    /// 未載入狀態的起播入口（Mini Player 拖放多檔／開檔、.m3u8 匯入、
    /// 空狀態按播放鍵共用）：從 `startIndex` 起找第一首合格曲目載入。
    /// 啟用短曲跳過時與切歌完全一致：已知短曲零載入略過、未知時長無副
    /// 作用靜態探測（探測判短零載入略過）、探測無法判定才載入複檢（短曲
    /// 卸載續找）、損毀／載入失敗續跳。關閉跳過時直接載入起點。
    /// `autoPlay` 在載入成功後接續播放。回傳是否載入並就緒合格曲目。
    @discardableResult
    public func loadFirstQualifiedTrack(
        from startIndex: Int? = nil, autoPlay: Bool = false
    ) async -> Bool {
        guard !queue.queue.isEmpty else { return false }
        navigationGeneration += 1
        let generation = navigationGeneration
        let start =
            startIndex.flatMap { queue.queue.indices.contains($0) ? $0 : nil }
            ?? queue.currentIndex ?? 0
        let skip = effectiveShortTrackSkip
        let segmentOf = library.segmentCountLookup()
        if !skip.enabled {
            // 零軌略過與短曲開關無關：起點為零軌（已知或探測）才落入下方
            // 迴圈（短曲檢查在關閉時皆不觸發）；其餘維持直接載入起點。
            let startIsZero = await isZeroTrackCandidate(at: start, segmentOf: segmentOf)
            guard generation == navigationGeneration else { return false }
            if !startIsZero {
                queue.play(at: start)
                syncQueueState()
                await loadQueueItem(queue.queue[start])
                guard generation == navigationGeneration else { return false }
                if loadedIsZeroTrack() {
                    await unloadTriedShortSong()
                    if generation != navigationGeneration { return false }
                } else {
                    if hasSongProvider(), autoPlay {
                        await playAction()
                    }
                    return hasSongProvider()
                }
            }
        }
        let durationOf = library.durationLookup()
        var skippedShort = 0
        var visited = Set<Int>()
        var candidate: Int? = start
        while let index = candidate {
            guard visited.insert(index).inserted else { break }
            guard generation == navigationGeneration else { return false }
            let item = queue.queue[index]
            let resolved = BookmarkResolver.resolve(item)
            guard let url = resolved.url else {
                candidate = nextSequentialCandidate(after: index)
                continue  // 缺檔：無法播放，略過
            }
            let known = knownDuration(of: item, url: url, lookup: durationOf)
            let knownSegments = knownSegmentCount(of: item, url: url, lookup: segmentOf)
            if knownSegments == 0 {
                candidate = nextSequentialCandidate(after: index)
                continue  // 已知零軌：靜默略過（不計數、不提示）
            }
            if let known, skip.shouldSkip(durationSeconds: known) {
                skippedShort += 1
                candidate = nextSequentialCandidate(after: index)
                continue  // 已知短曲：零載入略過
            }
            // 未知時長或段落數：一次無副作用靜態探測同時取得兩者
            // （解析檔頭，不觸碰現場引擎）。
            if knownSegments == nil || known == nil {
                let probed = await inspectSongAction(url)
                guard generation == navigationGeneration else { return false }
                if probed.segmentCount == 0 {
                    candidate = nextSequentialCandidate(after: index)
                    continue  // 探測零軌：靜默略過
                }
                if known == nil, let inspected = probed.durationSeconds,
                    skip.shouldSkip(durationSeconds: inspected)
                {
                    skippedShort += 1
                    candidate = nextSequentialCandidate(after: index)
                    continue  // 探測為短曲：零載入略過
                }
            }
            // 已知長曲或探測無法判定：載入後以實際曲長複檢保底。
            await loadCandidate(item, url: url, load: loadSongAction)
            let expected = url.standardizedFileURL
            let loadedOK =
                hasSongProvider()
                && currentSongURLProvider()?.standardizedFileURL == expected
            if loadedOK, loadedIsZeroTrack() {
                await unloadTriedShortSong()
                if generation != navigationGeneration { return false }
                candidate = nextSequentialCandidate(after: index)
                continue  // 載入複檢零軌：卸載續跳（靜默）
            }
            if loadedOK, skip.shouldSkip(durationSeconds: currentSongDurationProvider()) {
                skippedShort += 1
                await unloadTriedShortSong()  // expected 已比對：世代過期也不殘留短曲
                if generation != navigationGeneration { return false }
                candidate = nextSequentialCandidate(after: index)
                continue
            }
            guard generation == navigationGeneration else { return false }
            guard loadedOK else {
                candidate = nextSequentialCandidate(after: index)
                continue  // 損毀／載入失敗：續跳
            }
            // 合格：已載入完成，移動指標並就緒（autoPlay 接續播放）。
            queue.play(at: index)
            if resolved.isStale {
                relinkSourceCounterpart(for: item, at: index, to: url)
            }
            syncQueueState()
            guard generation == navigationGeneration else { return false }
            if autoPlay {
                await playAction()
            }
            return true
        }
        if skippedShort > 0 {
            toasts.enqueue(L10n.tr("shortSkip.noneLonger", Int64(skip.thresholdSeconds)))
        }
        syncQueueState()
        return false
    }

    func restoreSession() {
        guard let session = playlistStore.loadSession(), !session.items.isEmpty else { return }
        let sourceName = session.sourceListID.flatMap { playlistStore.loadDocument(id: $0)?.name }
        queue.restore(session: session, sourceListName: sourceName)
        syncQueueState()
    }

    /// Direct playback inserts after the current track rather than replacing the list.
    func enqueueAndPlay(_ url: URL, load: (URL) async -> Void) async {
        library.add(urls: [url])
        let item = playlistStore.makeItem(for: url)
        if queue.queue.isEmpty {
            queue.loadSingle(item)
            syncQueueState()
            // Tag with the copy actually in the queue (loadSingle may
            // have rebuilt its UUID), not the item handed in.
            await loadCandidate(queue.queue.first ?? item, url: url, load: load)
            if hasSongProvider() { await playAction() }
            return
        }
        let appendedIndex = queue.queue.count
        queue.appendItems([item])
        // appendItems may rebuild UUIDs: capture the copy now in the
        // queue (before the move) and find it by that id afterwards —
        // never look the incoming item's id up in the queue.
        guard queue.queue.indices.contains(appendedIndex) else { return }
        let copyID = queue.queue[appendedIndex].id
        queue.moveToPlayNext(from: appendedIndex)
        guard let index = queue.queue.firstIndex(where: { $0.id == copyID }) else { return }
        _ = await playQueueItem(at: index, load: load)
    }

    // MARK: - Queue-copy identity

    /// Index of `item` in `items` without assuming a shared UUID.
    /// Queue copies of a saved list get fresh UUIDs, so a list item and
    /// its queue copy usually differ. Fallbacks, in order: the item's
    /// own id, a unique fallbackPath match, then the mirror index
    /// (valid only when the counterpart is the row at the same position
    /// in a list the queue was copied from — only trusted when the
    /// paths also agree, so duplicate files never cross-wire).
    private func matchingIndex(
        in items: [PlaylistItem], for item: PlaylistItem, mirrorIndex: Int?
    ) -> Int? {
        if let i = items.firstIndex(where: { $0.id == item.id }) { return i }
        if !item.fallbackPath.isEmpty {
            let pathMatches = items.indices.filter { items[$0].fallbackPath == item.fallbackPath }
            if pathMatches.count == 1 { return pathMatches[0] }
            if let mirrorIndex, items.indices.contains(mirrorIndex),
                items[mirrorIndex].fallbackPath == item.fallbackPath
            {
                return mirrorIndex
            }
        }
        return nil
    }

    /// The queue row for `item`, whether the caller holds the queue
    /// copy itself or the saved-list row it was copied from.
    private func queueIndex(for item: PlaylistItem) -> Int? {
        if let i = queue.queue.firstIndex(where: { $0.id == item.id }) { return i }
        guard let sid = queue.sourceListID, let doc = playlistStore.loadDocument(id: sid),
            let listIndex = doc.items.firstIndex(where: { $0.id == item.id })
        else { return nil }
        return matchingIndex(in: queue.queue, for: item, mirrorIndex: listIndex)
    }

    /// The saved-list counterpart of a queue row (by id when the copy
    /// kept it, else by unique path / mirror position).
    private func sourceListItem(for queueItem: PlaylistItem, at queueIndex: Int?) -> PlaylistItem? {
        guard let sid = queue.sourceListID, let doc = playlistStore.loadDocument(id: sid)
        else { return nil }
        if let i = doc.items.firstIndex(where: { $0.id == queueItem.id }) { return doc.items[i] }
        if let i = matchingIndex(in: doc.items, for: queueItem, mirrorIndex: queueIndex) {
            return doc.items[i]
        }
        return nil
    }

    /// Rewrites the source list counterpart's bookmark/path. The store
    /// relink matches by item id, so the counterpart row we found — not
    /// the queue copy, whose UUID differs — is what gets passed.
    private func relinkSourceCounterpart(
        for queueItem: PlaylistItem, at queueIndex: Int?, to url: URL
    ) {
        guard let sid = queue.sourceListID,
            let listItem = sourceListItem(for: queueItem, at: queueIndex)
        else { return }
        playlistStore.relink(listItem, in: sid, to: url)
    }

    /// Hands one candidate row to the loader, tagging the load with
    /// the row's real queue UUID (re-resolved here, so a list-side id
    /// or a snapshot taken before the queue rebuilt its UUIDs still
    /// lands on the actual queue copy). PlayerViewModel reads the tag
    /// and resolves the latest copy of that row at load time.
    private func loadCandidate(_ item: PlaylistItem, url: URL, load: (URL) async -> Void) async {
        let rowID = queueIndex(for: item).map { queue.queue[$0].id } ?? item.id
        pendingRoutingItemID = rowID
        defer {
            if pendingRoutingItemID == rowID { pendingRoutingItemID = nil }
        }
        await load(url)
    }

    /// A saved document copied into the queue: fresh item UUIDs with
    /// every row's own routing kept, so list and queue copies are
    /// independent rows. (PlaybackQueueCoordinator may rebuild UUIDs
    /// again on the way in; copying twice is harmless.)
    private func queueCopyDoc(_ doc: PlaylistDocument) -> PlaylistDocument {
        PlaylistDocument(
            id: doc.id, name: doc.name, createdAt: doc.createdAt, modifiedAt: doc.modifiedAt,
            items: freshItems(doc.items), shortTrackSkip: doc.shortTrackSkip,
            parentFolderID: doc.parentFolderID)
    }

    func syncQueueState() {
        refreshShortTrackSkipCache()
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
        // Queue copies get fresh UUIDs (routing kept); the pending doc
        // stays the saved-list document so a later confirm re-copies it.
        let copy = queueCopyDoc(doc)
        if force {
            queue.forceLoad(copy)
        } else if queue.loadListCopy(copy) == .needsConfirm {
            pendingListDoc = doc
            return
        }
        syncQueueState()
    }

    public func confirmPendingList(saveFirst: Bool?) async {
        guard let doc = pendingListDoc else { return }
        // 存檔失敗就不能用新清單蓋掉還沒寫進去的佇列：保留 pending，
        // 使用者修正後可以再按一次儲存／不儲存。
        if saveFirst == true, !saveQueueReportingResult() { return }
        pendingListDoc = nil
        queue.forceLoad(queueCopyDoc(doc))
        syncQueueState()
    }

    /// 載入播放清單時，把它的曲目送進曲庫背景掃描：沒掃過的檔案不會有時長，
    /// 掃描完成後佇列與清單明細都經由 durationLookup 補上顯示。
    private func indexDocumentFilesForDurationScan(_ doc: PlaylistDocument) {
        let urls = doc.items.compactMap { BookmarkResolver.resolve($0).url }
        guard !urls.isEmpty else { return }
        library.add(urls: urls)
    }

    /// 直接點播佇列項目：零軌項目靜默改播其後第一首可播曲（順序鏈）；
    /// 全為零軌時不動 currentIndex、不卸載、不提示（原本播放不受影響）。
    /// 缺檔沿用既有行為（loadQueueItem 提示並卸載）。回傳是否真的開始播放。
    @discardableResult
    public func playQueueItem(at index: Int) async -> Bool {
        await playQueueItem(at: index, load: loadSongAction)
    }

    private func playQueueItem(at index: Int, load: (URL) async -> Void) async -> Bool {
        navigationGeneration += 1
        let generation = navigationGeneration
        guard queue.queue.indices.contains(index) else { return false }
        let originalIndex = queue.currentIndex
        let segmentOf = library.segmentCountLookup()
        var visited = Set<Int>()
        var candidate: Int? = index
        var movedPlayhead = false
        while let idx = candidate {
            guard visited.insert(idx).inserted, queue.queue.indices.contains(idx) else { break }
            guard generation == navigationGeneration else { return false }
            let item = queue.queue[idx]
            guard let url = BookmarkResolver.resolve(item).url else {
                queue.play(at: idx)
                syncQueueState()
                await loadQueueItem(item, load: load)
                return false
            }
            let knownSegments = knownSegmentCount(of: item, url: url, lookup: segmentOf)
            if knownSegments == 0 {
                candidate = nextSequentialCandidate(after: idx)
                continue
            }
            if knownSegments == nil {
                let zero = await probeIsZeroTrack(url)
                guard generation == navigationGeneration else { return false }
                if zero {
                    candidate = nextSequentialCandidate(after: idx)
                    continue
                }
            }
            queue.play(at: idx)
            movedPlayhead = true
            syncQueueState()
            let expected = url.standardizedFileURL
            await loadQueueItem(item, load: load)
            guard generation == navigationGeneration else { return false }
            if hasSongProvider(), currentSongURLProvider()?.standardizedFileURL == expected {
                if loadedIsZeroTrack() {
                    await unloadTriedShortSong()
                    guard generation == navigationGeneration else { return false }
                    candidate = nextSequentialCandidate(after: idx)
                    continue
                }
                await playAction()
                return true
            }
            return false
        }
        if movedPlayhead, let originalIndex {
            queue.play(at: originalIndex)
            syncQueueState()
        }
        return false
    }

    /// 媒體鍵／按鈕共用的「下一首」。實際切到合格曲目回傳 true。
    @discardableResult
    public func stepNext() async -> Bool {
        navigationGeneration += 1
        let generation = navigationGeneration
        if effectiveShortTrackSkip.enabled {
            return await stepSkippingShort(forward: true, generation: generation) == .stepped
        }
        // 短曲跳過關閉：候選逐顆排除零軌（洗牌消耗袋、順序走序鏈），
        // 命中可播才切；全零軌靜默停在原處。
        let segmentOf = library.segmentCountLookup()
        var visited = Set<Int>()
        var cursor = queue.currentIndex
        while true {
            let candidate: Int? =
                queue.shuffleEnabled
                ? queue.nextIndex(auto: false) : nextSequentialCandidate(after: cursor)
            guard let candidate, visited.insert(candidate).inserted else { return false }
            guard generation == navigationGeneration else { return false }
            cursor = candidate
            let zero = await isZeroTrackCandidate(at: candidate, segmentOf: segmentOf)
            guard generation == navigationGeneration else { return false }
            if zero { continue }
            return await playQueueItem(at: candidate)
        }
    }

    public func stepPrevious() async {
        _ = await stepPreviousOutcome(toastIfNoCandidate: true)
    }

    /// 媒體鍵／按鈕共用的「上一首」。`toastIfNoCandidate: false` 供媒體鍵
    /// 使用：3 秒規則會在無候選時回退到「重播本曲開頭」，誤彈 Toast 反而
    /// 干擾。實際切到合格曲目回傳 true。
    @discardableResult
    public func stepPrevious(toastIfNoCandidate: Bool) async -> Bool {
        await stepPreviousOutcome(toastIfNoCandidate: toastIfNoCandidate) == .stepped
    }

    /// 區分 `.stepped`／`.noCandidate(skippedShort:)`／`.superseded` 的上一首入口，
    /// 供媒體鍵在「無候選」與「被連按取代」間精準收尾。
    public func stepPreviousOutcome(toastIfNoCandidate: Bool) async -> QueueStepOutcome {
        navigationGeneration += 1
        let generation = navigationGeneration
        if effectiveShortTrackSkip.enabled {
            return await stepSkippingShort(
                forward: false, generation: generation, toastIfNoCandidate: toastIfNoCandidate)
        }
        let segmentOf = library.segmentCountLookup()
        guard var candidate = queue.previousIndex() else {
            return .noCandidate(skippedShort: false)
        }
        var visited = Set<Int>()
        while true {
            guard generation == navigationGeneration else { return .superseded }
            guard visited.insert(candidate).inserted else {
                return .noCandidate(skippedShort: false)
            }
            let zero = await isZeroTrackCandidate(at: candidate, segmentOf: segmentOf)
            guard generation == navigationGeneration else { return .superseded }
            if zero {
                guard let prev = previousCandidate(after: candidate) else {
                    return .noCandidate(skippedShort: false)
                }
                candidate = prev
                continue
            }
            let played = await playQueueItem(at: candidate)
            return played ? .stepped : .noCandidate(skippedShort: false)
        }
    }

    /// 跳過短曲的顯式切歌：往後／往前找第一首合格曲目。已知時長零載入
    /// 略過；未知時長先做無副作用靜態探測（不中斷原曲、不動卡片），探測
    /// 仍無法判定才載入複檢；損毀／載入失敗續跳。命中合格曲直接切過去
    /// （已載入，不重載）。
    /// - 迭代：僅「往後＋洗牌」走 `nextIndex(auto:false)`（bag 消耗即推進）；
    ///   其餘（含洗牌模式的上一首）以候選位置自行推進，不動 currentIndex，
    ///   洗牌袋零消耗。
    /// - 收尾：只有確實跳過過短曲（`skippedShort > 0`）才彈一行短 Toast；
    ///   單純首尾無候選（Repeat off）與關閉跳過短曲行為一致，靜默不動作。
    private func stepSkippingShort(
        forward: Bool, generation: Int, toastIfNoCandidate: Bool = true
    ) async -> QueueStepOutcome {
        guard !queue.queue.isEmpty else { return .noCandidate(skippedShort: false) }
        let skip = effectiveShortTrackSkip
        let durationOf = library.durationLookup()
        let segmentOf = library.segmentCountLookup()
        var visited = Set<Int>()
        var cursor = queue.currentIndex
        var skippedShort = 0
        while let candidate: Int = (forward && queue.shuffleEnabled)
            ? queue.nextIndex(auto: false)
            : (forward
                ? nextSequentialCandidate(after: cursor)
                : previousCandidate(after: cursor))
        {
            guard visited.insert(candidate).inserted else { break }
            guard generation == navigationGeneration else { return .superseded }
            guard queue.queue.indices.contains(candidate) else { break }
            cursor = candidate
            let item = queue.queue[candidate]
            let resolved = BookmarkResolver.resolve(item)
            guard let url = resolved.url else {
                continue  // 缺檔：無法播放，略過
            }
            let known = knownDuration(of: item, url: url, lookup: durationOf)
            let knownSegments = knownSegmentCount(of: item, url: url, lookup: segmentOf)
            if knownSegments == 0 { continue }  // 已知零軌：靜默略過（不計數）
            if let known, skip.shouldSkip(durationSeconds: known) {
                skippedShort += 1
                continue  // 已知短曲：零載入略過
            }
            // 未知時長：無副作用靜態探測（解析檔頭，不觸碰現場引擎）。
            if knownSegments == nil || known == nil {
                let probed = await inspectSongAction(url)
                guard generation == navigationGeneration else { return .superseded }
                if probed.segmentCount == 0 { continue }  // 探測零軌：靜默略過
                if known == nil, let inspected = probed.durationSeconds,
                    skip.shouldSkip(durationSeconds: inspected)
                {
                    skippedShort += 1
                    continue  // 探測為短曲：零載入略過，原曲不受打擾
                }
            }
            // 已知長曲或探測無法判定：載入後以實際曲長複檢保底。
            await loadCandidate(item, url: url, load: loadSongAction)
            let expected = url.standardizedFileURL
            let loadedOK =
                hasSongProvider()
                && currentSongURLProvider()?.standardizedFileURL == expected
            if loadedOK, loadedIsZeroTrack() {
                await unloadTriedShortSong()
                if generation != navigationGeneration { return .superseded }
                continue  // 載入複檢零軌：卸載續跳（靜默）
            }
            if loadedOK, skip.shouldSkip(durationSeconds: currentSongDurationProvider()) {
                skippedShort += 1
                await unloadTriedShortSong()  // expected 已比對：世代過期也不殘留短曲
                if generation != navigationGeneration { return .superseded }
                continue
            }
            guard generation == navigationGeneration else { return .superseded }
            guard loadedOK else { continue }  // 損毀／載入失敗：續跳
            // 合格：已載入完成，直接切過去（不重載同一首歌）。
            queue.play(at: candidate)
            if resolved.isStale {
                relinkSourceCounterpart(for: item, at: candidate, to: url)
            }
            syncQueueState()
            guard generation == navigationGeneration else { return .superseded }
            await playAction()
            return .stepped
        }
        guard generation == navigationGeneration else { return .superseded }
        if skippedShort > 0, toastIfNoCandidate {
            toasts.enqueue(L10n.tr("shortSkip.noneLonger", Int64(skip.thresholdSeconds)))
        }
        syncQueueState()
        return .noCandidate(skippedShort: skippedShort > 0)
    }

    /// 順序模式往後的候選（不動 currentIndex）：index+1，Repeat all 包回首。
    private func nextSequentialCandidate(after index: Int?) -> Int? {
        guard !queue.queue.isEmpty else { return nil }
        let nxt = (index ?? -1) + 1
        if queue.queue.indices.contains(nxt) { return nxt }
        return queue.repeatMode == .all ? queue.queue.startIndex : nil
    }

    /// 往前的候選位置（不動 queue 狀態）：index 的前一個，Repeat all 包到尾。
    private func previousCandidate(after index: Int?) -> Int? {
        guard !queue.queue.isEmpty else { return nil }
        var prev = (index ?? queue.queue.count) - 1
        if prev < 0 {
            guard queue.repeatMode == .all else { return nil }
            prev = queue.queue.count - 1
        }
        return prev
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
            toasts.enqueue(
                missing > 0
                    ? L10n.tr("ui.f71b9527f7", Int64(missing)) : DesignTokens.Copy.noMIDIFound)
            return
        }
        appendToQueue(urls: urls)
        var note = DesignTokens.Copy.addedToQueue(urls.count)
        if missing > 0 { note += L10n.tr("ui.89eaa1cdd5", Int64(missing)) }
        toasts.enqueue(note)
    }

    /// Writes the queue back to its source list (or into a new list when the
    /// queue has none).
    public func saveQueue() async {
        _ = saveQueueReportingResult()
    }

    /// Saves the current queue as a brand-new list.
    public func saveQueueAs(name: String) async {
        _ = saveQueueReportingResult(as: name)
    }

    /// Commit the source and clean flag only after this specific write succeeds.
    func saveQueueReportingResult(as newName: String? = nil) -> Bool {
        var doc: PlaylistDocument
        // The saved rows are independent copies: fresh UUIDs, each
        // row's routing kept, so the list never shares a row UUID
        // with the queue it was written from.
        if newName == nil, let id = queue.sourceListID,
            let existing = playlistStore.loadDocument(id: id)
        {
            doc = existing
            doc.items = freshItems(queue.queue)
        } else {
            let name = newName ?? queue.sourceListName ?? ""
            doc = PlaylistDocument(
                name: name.isEmpty ? L10n.tr("copy.untitledList") : name,
                items: freshItems(queue.queue), shortTrackSkip: effectiveShortTrackSkip)
        }
        guard playlistStore.saveReportingResult(doc) else { return false }
        queue.markSaved(sourceID: doc.id, name: doc.name)
        syncQueueState()
        syncPlaylistStandardsAction()
        return true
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
        // The caller may hold the queue copy or the saved-list row it
        // was copied from (fresh UUIDs make those differ): find the
        // actual queue row first, and build the fix from it so its id
        // and per-row routing survive the relink.
        guard let idx = queueIndex(for: item) else { return }
        let queueItem = queue.queue[idx]
        let fixed = BookmarkResolver.relinked(queueItem, newURL: url)
        var syncedToSource = false
        if let listItem = sourceListItem(for: queueItem, at: idx), let sid = queue.sourceListID {
            playlistStore.relink(listItem, in: sid, to: url)
            syncedToSource = !queue.isDirty
        }
        queue.replaceItem(at: idx, with: fixed, markDirty: !syncedToSource)
        playlistStore.refreshMissing(for: [fixed])
        syncQueueState()
        toasts.enqueue(DesignTokens.Copy.relinked)
    }

    /// Appends a saved list's tracks to the end of the queue (no replace).
    /// Every appended row is an independent queue copy (fresh UUID,
    /// routing kept), so the same list — or the same file — can be
    /// appended any number of times without rows colliding.
    public func appendListToQueue(id: UUID) {
        guard let doc = playlistStore.loadDocument(id: id) else {
            toasts.enqueue(DesignTokens.Copy.listUnreadable)
            return
        }
        let wasEmpty = queue.queue.isEmpty
        let oldCount = queue.queue.count
        queue.appendItems(freshItems(doc.items))
        // refreshMissing tracks by item id: pass the copies actually
        // in the queue, not the list rows they were copied from.
        let appended = Array(queue.queue[oldCount..<queue.queue.count])
        applyAutoSort(wasEmpty: wasEmpty)
        playlistStore.refreshMissing(for: appended)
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
        resetSongStateAction()
        clearVoicesAction()
        await engine.unload()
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
        await loadQueueItem(item, load: loadSongAction)
    }

    private func loadQueueItem(_ item: PlaylistItem, load: (URL) async -> Void) async {
        // Work from the actual queue copy (the caller may hold a list
        // row or a pre-rebuild snapshot): its latest bookmark and
        // routing are what govern this load.
        let rowIndex = queueIndex(for: item)
        let rowItem = rowIndex.map { queue.queue[$0] } ?? item
        let resolved = BookmarkResolver.resolve(rowItem)
        guard let url = resolved.url else {
            toasts.enqueue(L10n.tr("format.label", DesignTokens.Copy.missingFile, rowItem.title))
            // 缺檔時卸載舊歌：否則佇列已指到新歌，播放鍵卻續播舊歌。
            resetSongStateAction()
            clearVoicesAction()
            await engine.unload()
            return
        }
        await loadCandidate(rowItem, url: url, load: load)
        // Refresh stale bookmark silently (path fallback hit) on the
        // source-list counterpart (the store relink matches by id).
        if resolved.isStale {
            relinkSourceCounterpart(for: rowItem, at: rowIndex, to: url)
        }
    }

    /// Ended auto-advance: skips missing/corrupt files (one toast), wraps
    /// only when Repeat all/one; otherwise stops at the tail. With short-
    /// track skip enabled: known-short candidates are skipped without a
    /// load; unknown-duration ones go through the side-effect-free static
    /// probe first (the engine and the Now Playing card stay untouched),
    /// and only unresolvable ones fall back to load-then-recheck; Repeat
    /// One never skips the current track (explicit intent). `currentIndex`
    /// moves only after a candidate is confirmed qualified — a tail of
    /// short tracks under Repeat off leaves the selection where it is.
    func autoAdvance() async {
        isAutoAdvancing = true
        defer {
            isAutoAdvancing = false
            onAutoAdvanceFinishedAction?()
        }
        navigationGeneration += 1
        let generation = navigationGeneration
        let skip = effectiveShortTrackSkip
        let durationOf = library.durationLookup()
        let segmentOf = library.segmentCountLookup()
        var skipped = 0
        var skippedShort = 0
        var visited = Set<Int>()
        var cursor = queue.currentIndex
        let nextAutoCandidate: () -> Int? = {
            if self.queue.shuffleEnabled {
                return self.queue.nextIndex(auto: skipped == 0)
            }
            if self.queue.repeatMode == .one, skipped == 0, visited.isEmpty,
                let cur = self.queue.currentIndex
            {
                return cur
            }
            return self.nextSequentialCandidate(after: cursor)
        }
        while let nxt = nextAutoCandidate(), visited.insert(nxt).inserted {
            guard generation == navigationGeneration else { return }
            guard queue.queue.indices.contains(nxt) else { break }
            cursor = nxt
            let repeatOneReplay = queue.repeatMode == .one && nxt == queue.currentIndex
            let item = queue.queue[nxt]
            let resolved = BookmarkResolver.resolve(item)
            guard let url = resolved.url else {
                skipped += 1
                continue
            }
            let known = knownDuration(of: item, url: url, lookup: durationOf)
            // 已知短曲零載入略過（單曲循環重播目前曲目除外）。
            let knownSegments = knownSegmentCount(of: item, url: url, lookup: segmentOf)
            if knownSegments == 0 { continue }  // 已知零軌：靜默略過（不計 skipped 任何計數）
            if !repeatOneReplay, let known, skip.shouldSkip(durationSeconds: known) {
                skippedShort += 1
                continue
            }
            // 未知時長：無副作用靜態探測（不重啟已結束的現場、不閃卡片）。
            if knownSegments == nil || (!repeatOneReplay && skip.enabled && known == nil) {
                let probed = await inspectSongAction(url)
                guard generation == navigationGeneration else { return }
                if probed.segmentCount == 0 { continue }  // 探測零軌：靜默略過
                if !repeatOneReplay, skip.enabled, known == nil,
                    let inspected = probed.durationSeconds,
                    skip.shouldSkip(durationSeconds: inspected)
                {
                    skippedShort += 1
                    continue
                }
            }
            await loadCandidate(item, url: url, load: loadSongAction)
            let expected = url.standardizedFileURL
            let loadedOK =
                hasSongProvider()
                && currentSongURLProvider()?.standardizedFileURL == expected
            // 未知時長載入複檢保底（僅探測無法判定時抵達）：實際曲長仍是
            // 短曲 → 不播，卸載重置續跳；expected 已比對，世代過期也不殘留。
            if loadedOK, loadedIsZeroTrack() {
                await unloadTriedShortSong()
                if generation != navigationGeneration { return }
                continue  // 載入複檢零軌：卸載續跳（靜默）
            }
            if loadedOK, !repeatOneReplay,
                skip.shouldSkip(durationSeconds: currentSongDurationProvider())
            {
                skippedShort += 1
                await unloadTriedShortSong()
                if generation != navigationGeneration { return }
                continue
            }
            guard generation == navigationGeneration else { return }
            guard loadedOK else {
                skipped += 1
                continue
            }
            // 確認這首合格且載入成功才移動 currentIndex（尾端全短曲／保底卸載不錯停在短曲上）。
            queue.play(at: nxt)
            if resolved.isStale {
                relinkSourceCounterpart(for: item, at: nxt, to: url)
            }
            syncQueueState()
            guard generation == navigationGeneration else { return }
            await playAction()
            if skipped > 0 {
                toasts.enqueue(L10n.tr("ui.2c0b4ea9bd", Int64(skipped)))
            }
            return
        }
        // 掃描一輪無合格曲目：確實跳過過短曲才報「沒有超過 N 秒」；缺檔
        // 另有自己的 Toast。currentIndex 留在原處（未提前 play）。
        if skippedShort > 0 {
            toasts.enqueue(L10n.tr("shortSkip.noneLonger", Int64(skip.thresholdSeconds)))
        }
        if skipped > 0 { toasts.enqueue(L10n.tr("ui.2c0b4ea9bd", Int64(skipped))) }
        // Tail with Repeat off: stay where the ended song is.
        syncQueueState()
    }

    static var untitledPlaylistName: String { L10n.tr("copy.untitledPlaylistName") }

    // MARK: - Create

    @discardableResult
    public func createPlaylist(named name: String, items: [PlaylistItem] = []) -> PlaylistDocument {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalName = trimmed.isEmpty ? Self.untitledPlaylistName : trimmed
        let doc = PlaylistDocument(name: finalName, items: freshItems(items))
        guard playlistStore.saveReportingResult(doc) else { return doc }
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
        let doc = PlaylistDocument(
            name: finalName, items: freshItems(queue.queue),
            shortTrackSkip: effectiveShortTrackSkip)
        guard playlistStore.saveReportingResult(doc) else { return doc }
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
            sourceListSkipName = trimmed  // 作用域標示同步（快取零磁碟 I/O）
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

    /// Adds MIDI files / folders (folders are expanded). The same
    /// file may be added any number of times; each row keeps its own
    /// routing.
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
                // Independent queue copies of the new list rows (fresh
                // UUIDs, routing kept) — not the list rows themselves.
                queue.appendItems(freshItems(fresh))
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
        if result.skippedDuplicates > 0 {
            note += L10n.tr("ui.6b811356ea", Int64(result.skippedDuplicates))
        }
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

    /// 播放此資料夾（含子資料夾一層的清單，不建立假清單）：以
    /// folderPlaybackItems 依側欄順序收集曲目。待播佇列為空就直接以
    /// 資料夾副本載入並從第一首開始播；非空時扣在 pendingFolderPlay
    /// 等使用者在確認視窗同意，不動現場佇列、不設定 pendingPlayDoc。
    /// 回傳 true 代表已直接開始播放（視窗據此切到「正在播放」）；
    /// false 代表在等確認，或資料夾讀不到／沒有曲目（沿用清單為空時的
    /// 同一提示）。
    @discardableResult
    public func playFolder(id: UUID) async -> Bool {
        guard let folder = playlistStore.folders.first(where: { $0.id == id }) else {
            toasts.enqueue(L10n.tr("ui.78a369a902"))
            return false
        }
        let items = playlistStore.folderPlaybackItems(folderID: id)
        guard !items.isEmpty else {
            toasts.enqueue(L10n.tr("ui.78a369a902"))
            return false
        }
        if queue.queue.isEmpty {
            queue.loadFolderCopy(items: freshItems(items), sourceFolderID: folder.id, sourceName: folder.name)
            syncQueueState()
            syncPlaylistStandardsAction()
            _ = await playQueueItem(at: 0)
            return true
        }
        pendingFolderPlay = PendingFolderPlay(
            folderID: folder.id, folderName: folder.name, items: items)
        return false
    }

    /// 使用者在確認視窗按「清空並播放」資料夾。資料由視窗的 presenting
    /// 傳入：按鈕觸發時 SwiftUI 會先把 pendingFolderPlay 設回 nil，
    /// 不能再從它讀。
    public func confirmPlayFolder(_ pending: PendingFolderPlay) async {
        pendingFolderPlay = nil
        let name =
            playlistStore.folders.first(where: { $0.id == pending.folderID })?.name
            ?? pending.folderName
        queue.loadFolderCopy(
            items: freshItems(pending.items), sourceFolderID: pending.folderID, sourceName: name)
        syncQueueState()
        syncPlaylistStandardsAction()
        _ = await playQueueItem(at: 0)
    }

    /// 無參重載：直接讀取目前扣住的 pendingFolderPlay 並確認播放。
    public func confirmPlayFolder() async {
        guard let pending = pendingFolderPlay else { return }
        await confirmPlayFolder(pending)
    }

    @discardableResult
    func startPlaylist(_ doc: PlaylistDocument) async -> Bool {
        queue.forceLoad(queueCopyDoc(doc))
        syncQueueState()
        syncPlaylistStandardsAction()
        let skip = effectiveShortTrackSkip
        guard skip.enabled else {
            return await playQueueItem(at: 0)
        }
        // 啟用短曲跳過：從頭找第一首合格曲目起播。已知短曲零載入略過、
        // 未知時長先無副作用靜態探測（不觸碰現場引擎、不動卡片），探測
        // 無法判定才載入複檢（短曲卸載續找）、損毀／載入失敗續跳。命中
        // 合格曲直接切過去（已載入，不重載）。全缺檔不誤報短曲 Toast。
        navigationGeneration += 1
        let generation = navigationGeneration
        let durationOf = library.durationLookup()
        let segmentOf = library.segmentCountLookup()
        var skippedShort = 0
        for index in queue.queue.indices {
            guard generation == navigationGeneration else { return false }
            let item = queue.queue[index]
            let resolved = BookmarkResolver.resolve(item)
            guard let url = resolved.url else {
                continue
            }
            let known = knownDuration(of: item, url: url, lookup: durationOf)
            let knownSegments = knownSegmentCount(of: item, url: url, lookup: segmentOf)
            if knownSegments == 0 { continue }  // 已知零軌：靜默略過
            if let known, skip.shouldSkip(durationSeconds: known) {
                skippedShort += 1
                continue
            }
            if knownSegments == nil || known == nil {
                let probed = await inspectSongAction(url)
                guard generation == navigationGeneration else { return false }
                if probed.segmentCount == 0 { continue }  // 探測零軌：靜默略過
                if known == nil, let inspected = probed.durationSeconds,
                    skip.shouldSkip(durationSeconds: inspected)
                {
                    skippedShort += 1
                    continue
                }
            }
            await loadCandidate(item, url: url, load: loadSongAction)
            let expected = url.standardizedFileURL
            let loadedOK =
                hasSongProvider()
                && currentSongURLProvider()?.standardizedFileURL == expected
            if loadedOK, loadedIsZeroTrack() {
                await unloadTriedShortSong()
                if generation != navigationGeneration { return false }
                continue  // 載入複檢零軌：卸載續跳（靜默）
            }
            if loadedOK, skip.shouldSkip(durationSeconds: currentSongDurationProvider()) {
                skippedShort += 1
                await unloadTriedShortSong()  // expected 已比對：世代過期也不殘留
                if generation != navigationGeneration { return false }
                continue
            }
            guard generation == navigationGeneration else { return false }
            guard loadedOK else { continue }
            queue.play(at: index)
            if resolved.isStale {
                relinkSourceCounterpart(for: item, at: index, to: url)
            }
            syncQueueState()
            guard generation == navigationGeneration else { return false }
            await playAction()
            return true
        }
        if skippedShort > 0 {
            toasts.enqueue(L10n.tr("shortSkip.noneLonger", Int64(skip.thresholdSeconds)))
        }
        syncQueueState()
        return false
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
    /// The rows themselves are appended (fresh UUIDs, per-row routing
    /// kept) — never round-tripped through URLs, which would drop each
    /// row's setting and re-resolve it from the file. The same file in
    /// several rows stays several rows.
    public func appendItemsToQueue(_ items: [PlaylistItem]) {
        var copies: [PlaylistItem] = []
        var urls: [URL] = []
        var missing = 0
        for item in items {
            let resolved = BookmarkResolver.resolve(item)
            guard let url = resolved.url else {
                missing += 1
                continue
            }
            urls.append(url)
            // Stale bookmark (path fallback hit): store the resolved
            // location on the copy, keeping its routing and title.
            copies.append(resolved.isStale ? BookmarkResolver.relinked(item, newURL: url) : item)
        }
        guard !copies.isEmpty else {
            if missing > 0 { toasts.enqueue(L10n.tr("ui.f71b9527f7", Int64(missing))) }
            return
        }
        library.add(urls: urls)
        let wasEmpty = queue.queue.isEmpty
        let oldCount = queue.queue.count
        queue.appendItems(freshItems(copies))
        let appended = Array(queue.queue[oldCount..<queue.queue.count])
        applyAutoSort(wasEmpty: wasEmpty)
        playlistStore.refreshMissing(for: appended)
        syncQueueState()
        if copies.count == 1, queue.queue.count == 1 {
            closePlaylistAction()
        }
        syncPlaylistStandardsAction()
        var note = DesignTokens.Copy.addedToQueue(copies.count)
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
        // 存檔失敗不開檔（開檔會換掉佇列）：保留 pending 供重試。
        if saveFirst, !saveQueueReportingResult() { return nil }
        pendingSystemOpenURLs = nil
        // Discard path: force-clear the dirty flag by resetting via loadSingle
        // / append flow below (both reset dirty through coordinator loads).
        return await performSystemOpen(supported: pending, skipped: 0)
    }

    private func performSystemOpen(supported: [URL], skipped: Int) async -> SystemOpenOutcome {
        library.add(urls: supported)
        if supported.count == 1, let url = supported.first {
            // 零軌單檔：靜默剔除，不入佇列、不載入、不提示、不計 skipped。
            // 世代累加/捕捉在探測之後：開檔事件一律生效（探測期間的較新
            // 導覽不使本次開檔過期；舊碼在載入前本就是同步取得世代）。
            if await isZeroTrackFile(url) {
                return .ignored(skipped: skipped)
            }
            navigationGeneration += 1
            let generation = navigationGeneration
            let item = playlistStore.makeItem(for: url)
            queue.loadSingle(item)
            syncQueueState()
            await loadCandidate(queue.queue.first ?? item, url: url, load: loadSongAction)
            guard generation == navigationGeneration else { return .openedSingle(url) }
            if hasSongProvider(), loadedIsZeroTrack() {
                await unloadTriedShortSong()
                return .ignored(skipped: skipped)
            }
            if hasSongProvider() {
                await playAction()
                if skipped > 0 { toasts.enqueue(L10n.tr("ui.4a8b5a6272", Int64(skipped))) }
                return .openedSingle(url)
            }
            toasts.enqueue(L10n.tr("ui.eb66ad9089"))
            return .ignored(skipped: skipped + 1)
        }
        navigationGeneration += 1
        let generation = navigationGeneration
        // Multi-file: append (then auto-sort) and start from the first
        // playable track so existing queue content is preserved. With
        // short-track skip enabled, known-short tracks are skipped without
        // a load; unknown ones go through the side-effect-free static probe
        // first (engine and card untouched), and only unresolvable ones
        // fall back to load-then-recheck. `currentIndex` moves only after
        // the target is confirmed qualified.
        let items = supported.map { playlistStore.makeItem(for: $0) }
        let wasEmpty = queue.queue.isEmpty
        let oldCount = queue.queue.count
        queue.appendItems(items)
        // appendItems may rebuild UUIDs: capture the copies actually
        // in the queue (in append order, paired with their URLs)
        // instead of looking the incoming items' ids up afterwards.
        let appendedCopies = Array(queue.queue[oldCount..<queue.queue.count])
        applyAutoSort(wasEmpty: wasEmpty)
        syncQueueState()
        // 排序後新檔案的位置會變：依它們在佇列中的實際順序，從第一個可播的開始。
        let ordered = zip(supported, appendedCopies)
            .compactMap { url, copy in
                queue.queue.firstIndex(where: { $0.id == copy.id }).map { (index: $0, url: url) }
            }
            .sorted { $0.index < $1.index }
        let skip = effectiveShortTrackSkip
        let durationOf = library.durationLookup()
        let segmentOf = library.segmentCountLookup()
        var firstOK: URL?
        var firstOKIndex: Int?
        var failed = 0
        var skippedShort = 0
        for entry in ordered {
            guard generation == navigationGeneration else {
                return .ignored(skipped: skipped + failed + skippedShort)
            }
            guard queue.queue.indices.contains(entry.index) else { continue }
            let item = queue.queue[entry.index]
            let resolved = BookmarkResolver.resolve(item)
            let url = resolved.url ?? entry.url
            let known = knownDuration(of: item, url: url, lookup: durationOf)
            let knownSegments = knownSegmentCount(of: item, url: url, lookup: segmentOf)
            if knownSegments == 0 { continue }  // 已知零軌：靜默剔除（不計數）
            if skip.enabled, let known, skip.shouldSkip(durationSeconds: known) {
                skippedShort += 1
                continue
            }
            if knownSegments == nil || (skip.enabled && known == nil) {
                let probed = await inspectSongAction(url)
                guard generation == navigationGeneration else {
                    return .ignored(skipped: skipped + failed + skippedShort)
                }
                if probed.segmentCount == 0 { continue }  // 探測零軌：靜默剔除
                if skip.enabled, known == nil, let inspected = probed.durationSeconds,
                    skip.shouldSkip(durationSeconds: inspected)
                {
                    skippedShort += 1
                    continue
                }
            }
            await loadCandidate(item, url: url, load: loadSongAction)
            let expected = url.standardizedFileURL
            let loadedOK =
                hasSongProvider()
                && currentSongURLProvider()?.standardizedFileURL == expected
            if loadedOK {
                if loadedIsZeroTrack() {
                    await unloadTriedShortSong()
                    if generation != navigationGeneration {
                        return .ignored(skipped: skipped + failed + skippedShort)
                    }
                    continue  // 載入複檢零軌：卸載續找（靜默）
                }
                if skip.enabled,
                    skip.shouldSkip(durationSeconds: currentSongDurationProvider())
                {
                    skippedShort += 1
                    await unloadTriedShortSong()
                    if generation != navigationGeneration {
                        return .ignored(skipped: skipped + failed + skippedShort)
                    }
                    continue
                }
                guard generation == navigationGeneration else {
                    return .ignored(skipped: skipped + failed + skippedShort)
                }
                firstOK = entry.url
                firstOKIndex = entry.index
                break
            }
            guard generation == navigationGeneration else {
                return .ignored(skipped: skipped + failed + skippedShort)
            }
            failed += 1
        }
        guard let firstOK, let firstOKIndex else {
            if skippedShort > 0 {
                toasts.enqueue(L10n.tr("shortSkip.noneLonger", Int64(skip.thresholdSeconds)))
            } else if failed > 0 || skipped > 0 {
                toasts.enqueue(L10n.tr("ui.8e43881879"))
            }
            // 全數零軌：靜默結束，不提示也不計入 skipped。
            return .ignored(skipped: skipped + failed)
        }
        queue.play(at: firstOKIndex)
        syncQueueState()
        await playAction()
        let totalSkipped = skipped + failed + skippedShort
        if totalSkipped > 0 { toasts.enqueue(L10n.tr("ui.d96942643f", Int64(totalSkipped))) }
        return .openedQueue(start: firstOK, total: supported.count, skipped: totalSkipped)
    }

    /// 媒體鍵上一首的收尾：沒有歌且啟用短曲跳過時，補一行「沒有超過 N 秒」
    /// （3 秒規則回退不到重播：無歌可回，改以一行短提示說明佇列全為短曲）。
    public func enqueueNoneLongerToastIfSkipEnabled() {
        let skip = effectiveShortTrackSkip
        guard skip.enabled, !hasSongProvider() else { return }
        toasts.enqueue(L10n.tr("shortSkip.noneLonger", Int64(skip.thresholdSeconds)))
    }
}
