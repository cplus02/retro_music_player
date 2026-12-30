// SPDX-License-Identifier: GPL-3.0-or-later
// Playlist library + queue-session persistence. Atomic tmp+rename
// writes; corrupt JSON is preserved as .corrupt; schemaVersion > 1 reports
// needs-update instead of crashing. Metadata warms in the background without
// touching the playing engine.

import Foundation
import MidiEngineKit

/// Lightweight header metadata (title/duration/standard display string).
public struct TrackHeaderInfo: Sendable, Equatable {
    public var title: String?
    public var durationSec: Double?
    public var standard: String?

    public init(title: String? = nil, durationSec: Double? = nil, standard: String? = nil) {
        self.title = title
        self.durationSec = durationSec
        self.standard = standard
    }
}

/// 側欄節點（記憶體快照）：資料夾或清單，view 依此渲染，不自行讀檔。
public enum PlaylistSidebarNode: Identifiable, Equatable {
    case folder(PlaylistFolder)
    case playlist(PlaylistSummary)

    public var id: UUID {
        switch self {
        case .folder(let folder): return folder.id
        case .playlist(let playlist): return playlist.id
        }
    }
}

/// 側欄拖放落點：插到某節點之前，或容器尾端。
public enum SidebarDropAnchor: Equatable, Sendable {
    case before(UUID)
    case end
}

@MainActor
@Observable
public final class PlaylistStore {
    @ObservationIgnored private(set) var revision = 0
    public private(set) var summaries: [PlaylistSummary] = [] {
        didSet { revision &+= 1 }
    }
    public private(set) var corruptNames: [String] = []
    public private(set) var needsUpdateNames: [String] = []
    /// Item id -> missing flag (bookmark + fallback both failed).
    public private(set) var missingIDs: Set<UUID> = []
    public private(set) var folders: [PlaylistFolder] = []
    public private(set) var foldersIndexState: FoldersIndexState = .missing
    /// Observed in-memory copy of `playlist-order.order` so `sidebarNodes(in:)`
    /// performs zero disk I/O and SwiftUI updates when relative order changes
    /// between a folder and a playlist in the same container.
    private(set) var cachedOrder: [UUID] = []

    public let baseDirectory: URL
    private let metadataProvider: (@Sendable (URL) -> TrackHeaderInfo)?
    /// Shared persistence-failure record (see `PersistenceHealth`).
    public let health: PersistenceHealth
    private var sessionTask: Task<Void, Never>?
    /// Off-main file checks for the whole index/queue (foreground refresh).
    private var missingTask: Task<Void, Never>?
    private var metadataTasks: [UUID: Task<Void, Never>] = [:]

    public static func defaultBaseDirectory() -> URL {
        AppPaths.applicationSupportDirectory
            .appendingPathComponent("MIDIPlayer/Playlists", isDirectory: true)
    }

    public init(
        baseDirectory: URL? = nil,
        metadataProvider: (@Sendable (URL) -> TrackHeaderInfo)? = nil,
        health: PersistenceHealth = PersistenceHealth()
    ) {
        self.baseDirectory = baseDirectory ?? Self.defaultBaseDirectory()
        self.metadataProvider = metadataProvider
        self.health = health
        do {
            try FileManager.default.createDirectory(
                at: self.baseDirectory, withIntermediateDirectories: true)
        } catch {
            self.health.record(.playlists, error)
        }
        refreshLibrary()
    }

    // MARK: - Library scan

    public func refreshLibrary() {
        loadFoldersIndex()
        cachedOrder = readOrderFile()?.ids ?? []
        var sums: [PlaylistSummary] = []
        var corrupt: [String] = []
        var needsUpdate: [String] = []
        let fm = FileManager.default
        let urls =
            (try? fm.contentsOfDirectory(
                at: baseDirectory, includingPropertiesForKeys: [.contentModificationDateKey],
                options: [.skipsHiddenFiles])) ?? []
        for url in urls
        where url.pathExtension.lowercased() == "json"
            && url.lastPathComponent != "queue-session.json"
        {
            guard let data = try? Data(contentsOf: url) else {
                corrupt.append(url.deletingPathExtension().lastPathComponent)
                quarantine(url)
                continue
            }
            do {
                let doc = try JSONDecoder().decode(PlaylistDocument.self, from: data)
                if doc.schemaVersion > 1 {
                    needsUpdate.append(doc.name)
                    sums.append(
                        PlaylistSummary(
                            id: doc.id, name: doc.name, count: doc.items.count,
                            modifiedAt: doc.modifiedAt, needsUpdate: true,
                            parentFolderID: doc.parentFolderID))
                    continue
                }
                sums.append(
                    PlaylistSummary(
                        id: doc.id, name: doc.name, count: doc.items.count,
                        modifiedAt: doc.modifiedAt, parentFolderID: doc.parentFolderID))
            } catch {
                corrupt.append(url.deletingPathExtension().lastPathComponent)
                quarantine(url)
                sums.append(
                    PlaylistSummary(
                        id: UUID(), name: url.deletingPathExtension().lastPathComponent, count: 0,
                        modifiedAt: Date(), isUnreadable: true))
            }
        }
        summaries = applyingOrder(cachedOrder, to: sums)
        corruptNames = corrupt
        needsUpdateNames = needsUpdate
    }

    private func loadFoldersIndex() {
        let url = baseDirectory.appendingPathComponent("playlist-folders.index")
        guard FileManager.default.fileExists(atPath: url.path) else {
            folders = []
            foldersIndexState = .missing
            return
        }
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            folders = []
            foldersIndexState = .unreadable
            health.record(.playlists, error)
            return
        }
        switch PlaylistFoldersCodec.decode(data) {
        case .ok(let decoded, let droppedRecords):
            folders = decoded
            foldersIndexState = .ok
            if droppedRecords > 0 {
                health.recordMessage(
                    .playlists,
                    "playlist-folders.index: dropped \(droppedRecords) record(s)")
            }
        case .corrupt:
            folders = []
            foldersIndexState = .corrupt
            health.recordMessage(.playlists, "playlist-folders.index is corrupt")
        }
    }

    // MARK: - Folder CRUD

    private var canWriteFoldersIndex: Bool {
        foldersIndexState == .missing || foldersIndexState == .ok
    }

    private func persistFoldersIndex(_ newFolders: [PlaylistFolder]) -> Bool {
        do {
            let data = try PlaylistFoldersCodec.encode(newFolders)
            try atomicWrite(
                data, to: baseDirectory.appendingPathComponent("playlist-folders.index"))
            folders = newFolders
            foldersIndexState = .ok
            health.recordSuccess(.playlists)
            return true
        } catch {
            health.record(.playlists, error)
            return false
        }
    }

    @discardableResult
    public func createFolder(name: String, parentID: UUID? = nil) -> PlaylistFolder? {
        guard canWriteFoldersIndex, let orderState = readOrderFile() else { return nil }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let parentID {
            guard PlaylistFoldersCodec.depth(of: parentID, in: folders) == 1 else {
                return nil
            }
        }
        let existingIDs = Set(folders.map(\.id)).union(summaries.map(\.id))
        var newID = UUID()
        if existingIDs.contains(newID) {
            newID = UUID()
            guard !existingIDs.contains(newID) else { return nil }
        }
        let now = Date()
        var folder = PlaylistFolder(
            id: newID, name: trimmed, parentFolderID: parentID,
            createdAt: now, modifiedAt: now)
        folder.schemaVersion = 1
        guard persistFoldersIndex(folders + [folder]) else { return nil }
        cachedOrder = orderState.ids
        return folder
    }

    @discardableResult
    public func renameFolder(id: UUID, to name: String) -> Bool {
        guard canWriteFoldersIndex, let orderState = readOrderFile() else { return false }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        guard let index = folders.firstIndex(where: { $0.id == id }) else { return false }
        var newFolders = folders
        newFolders[index].name = trimmed
        newFolders[index].modifiedAt = Date()
        guard persistFoldersIndex(newFolders) else { return false }
        cachedOrder = orderState.ids
        return true
    }

    @discardableResult
    public func deleteEmptyFolder(id: UUID) -> Bool {
        guard canWriteFoldersIndex, let orderState = readOrderFile() else { return false }
        guard folders.contains(where: { $0.id == id }) else { return false }
        guard !folders.contains(where: { $0.parentFolderID == id }),
            !summaries.contains(where: { $0.parentFolderID == id })
        else { return false }
        guard persistFoldersIndex(folders.filter { $0.id != id }) else { return false }
        cachedOrder = orderState.ids
        return true
    }

    /// Deletes a folder and lifts its contents one level: direct child
    /// folders and child lists move to the deleted folder's parent (the
    /// root when an L1 folder is deleted). Child list files are rewritten
    /// first, changing only `parentFolderID` (`modifiedAt` untouched, never
    /// via `saveReportingResult(_:)`); any child list write failure returns
    /// false immediately without touching the folders index or the order
    /// file, and child lists already rewritten keep their new parent (no
    /// rollback). The folders index is written next; its failure also
    /// returns false (child lists already carry the new parent, the index
    /// on disk keeps the old folders). Only after the index lands is an
    /// existing order file rewritten, dropping the deleted folder id and
    /// the child list ids so those lists become unranked (they then sort
    /// ahead of ranked lists by `modifiedAt`). A corrupt or unreadable order
    /// file blocks the operation before any file is written. No list file is
    /// deleted.
    @discardableResult
    public func deleteFolderFlattening(id: UUID) -> Bool {
        guard canWriteFoldersIndex, let orderState = readOrderFile() else { return false }
        guard let folder = folders.first(where: { $0.id == id }) else { return false }
        let newParent = folder.parentFolderID
        let childSummaries = summaries.filter { $0.parentFolderID == id }
        let childListIDs = childSummaries.map(\.id)

        for child in childSummaries {
            guard var doc = loadDocument(id: child.id) else { return false }
            doc.parentFolderID = newParent
            do {
                let data = try JSONEncoder().encode(doc)
                try atomicWrite(data, to: fileURL(for: doc.id))
                health.recordSuccess(.playlists)
            } catch {
                health.record(.playlists, error)
                return false
            }
        }

        var newFolders = folders
        for index in newFolders.indices where newFolders[index].parentFolderID == id {
            newFolders[index].parentFolderID = newParent
        }
        newFolders.removeAll { $0.id == id }
        let foldersIndexURL = baseDirectory.appendingPathComponent("playlist-folders.index")
        do {
            let data = try PlaylistFoldersCodec.encode(newFolders)
            try atomicWrite(data, to: foldersIndexURL)
            folders = newFolders
            foldersIndexState = .ok
            health.recordSuccess(.playlists)
        } catch {
            health.record(.playlists, error)
            return false
        }

        var effectiveOrder = orderState.ids
        if orderState.exists {
            let removedIDs = Set(childListIDs).union([id])
            let newOrder = orderState.ids.filter { !removedIDs.contains($0) }
            do {
                let data = try JSONEncoder().encode(newOrder)
                try atomicWrite(data, to: orderFileURL)
                health.recordSuccess(.playlists)
                effectiveOrder = newOrder
            } catch {
                // 順序檔只是順序快取：寫失敗只記錄 health，不回滾已寫入的
                // 清單檔與 index，也不回 false（比照 setPlaylistParent）。
                health.record(.playlists, error)
            }
        }

        cachedOrder = effectiveOrder
        var updatedSummaries = summaries
        for index in updatedSummaries.indices where updatedSummaries[index].parentFolderID == id {
            updatedSummaries[index].parentFolderID = newParent
        }
        summaries = applyingOrder(effectiveOrder, to: updatedSummaries)
        return true
    }

    /// Deletes a folder together with its direct child folders and every
    /// playlist filed in the folder or a direct child folder. Deeper
    /// descendants are not walked. Playlist JSON files are first moved
    /// into `Playlists/.trash-<uuid>/` with `FileManager.moveItem` — the
    /// file bytes are never deleted, so a crash before the folders index
    /// lands leaves the JSON recoverable under `.trash-` (hidden from the
    /// library scan) and the music files referenced by the playlists are
    /// untouched. If any move fails, already-moved files are moved back,
    /// the folders index is left unchanged, and this returns false. Only
    /// after every move succeeds are the folder records removed from the
    /// index, the existing order file rewritten without the removed ids
    /// (a corrupt order file is left untouched), and the moved playlists
    /// dropped from the in-memory summaries. No library rescan is run.
    @discardableResult
    public func deleteFolderRemovingLists(id: UUID) -> Bool {
        guard canWriteFoldersIndex, let orderState = readOrderFile() else { return false }
        guard folders.contains(where: { $0.id == id }) else { return false }

        let childFolderIDs = folders.filter { $0.parentFolderID == id }.map(\.id)
        let removedFolderIDSet = Set([id] + childFolderIDs)
        let targetSummaries = summaries.filter { summary in
            guard let parentID = summary.parentFolderID else { return false }
            return parentID == id || childFolderIDs.contains(parentID)
        }
        let fm = FileManager.default
        var moved: [(source: URL, destination: URL)] = []

        func moveBackMoved() {
            for entry in moved.reversed() {
                do {
                    try fm.moveItem(at: entry.destination, to: entry.source)
                } catch {
                    health.record(.playlists, error)
                }
            }
        }

        if !targetSummaries.isEmpty {
            let trashURL = baseDirectory.appendingPathComponent(
                ".trash-\(UUID().uuidString)", isDirectory: true)
            do {
                try fm.createDirectory(at: trashURL, withIntermediateDirectories: true)
            } catch {
                health.record(.playlists, error)
                return false
            }
            for summary in targetSummaries {
                let source = fileURL(for: summary.id)
                let destination = trashURL.appendingPathComponent(source.lastPathComponent)
                do {
                    try fm.moveItem(at: source, to: destination)
                    moved.append((source: source, destination: destination))
                } catch {
                    health.record(.playlists, error)
                    moveBackMoved()
                    return false
                }
            }
        }

        let newFolders = folders.filter { !removedFolderIDSet.contains($0.id) }
        guard persistFoldersIndex(newFolders) else {
            moveBackMoved()
            return false
        }

        var effectiveOrder = orderState.ids
        if orderState.exists {
            let removedIDs = removedFolderIDSet.union(targetSummaries.map(\.id))
            let newOrder = orderState.ids.filter { !removedIDs.contains($0) }
            do {
                let data = try JSONEncoder().encode(newOrder)
                try atomicWrite(data, to: orderFileURL)
                health.recordSuccess(.playlists)
                effectiveOrder = newOrder
            } catch {
                health.record(.playlists, error)
            }
        }

        cachedOrder = effectiveOrder
        let removedPlaylistIDs = Set(targetSummaries.map(\.id))
        summaries.removeAll { removedPlaylistIDs.contains($0.id) }
        return true
    }

    // MARK: - Sidebar order (user drag order)

    private var orderFileURL: URL { baseDirectory.appendingPathComponent("playlist-order.order") }

    /// 單次讀取順序檔：不存在回 `([], false)`（尚無順序，允許寫入），
    /// 存在且可解碼回 `(ids, true)`，存在但讀取／解碼失敗回 `nil`（不得覆寫原檔）。
    private func readOrderFile() -> (ids: [UUID], exists: Bool)? {
        let url = orderFileURL
        guard FileManager.default.fileExists(atPath: url.path) else { return ([], false) }
        guard let data = try? Data(contentsOf: url),
            let ids = try? JSONDecoder().decode([UUID].self, from: data)
        else { return nil }
        return (ids, true)
    }

    /// 純記憶體排序：使用者排過的清單依其順序；沒排過的（例如新建）依修改時間新到舊放在最上面。
    private func applyingOrder(_ order: [UUID], to sums: [PlaylistSummary]) -> [PlaylistSummary] {
        let rank = Dictionary(
            order.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
        let unranked = sums.filter { rank[$0.id] == nil }.sorted { $0.modifiedAt > $1.modifiedAt }
        let ranked = sums.filter { rank[$0.id] != nil }.sorted { rank[$0.id]! < rank[$1.id]! }
        return unranked + ranked
    }

    private func sortSidebarNodes(
        _ members: [PlaylistSidebarNode], rank: [UUID: Int]
    ) -> [PlaylistSidebarNode] {
        func modifiedAt(of node: PlaylistSidebarNode) -> Date {
            switch node {
            case .folder(let folder): return folder.modifiedAt
            case .playlist(let playlist): return playlist.modifiedAt
            }
        }
        let unranked = members.filter { rank[$0.id] == nil }.sorted {
            let lhsDate = modifiedAt(of: $0)
            let rhsDate = modifiedAt(of: $1)
            if lhsDate != rhsDate { return lhsDate > rhsDate }
            return $0.id.uuidString < $1.id.uuidString
        }
        let ranked = members.filter { rank[$0.id] != nil }
            .sorted { rank[$0.id, default: .max] < rank[$1.id, default: .max] }
        return unranked + ranked
    }

    private func visibleSequence(
        in parentID: UUID?,
        folders: [PlaylistFolder],
        summaries: [PlaylistSummary],
        validFolderIDs: Set<UUID>,
        rank: [UUID: Int]
    ) -> [PlaylistSidebarNode] {
        if let parentID, !validFolderIDs.contains(parentID) { return [] }
        var members: [PlaylistSidebarNode] = []
        members.append(
            contentsOf: folders.filter { $0.parentFolderID == parentID }
                .map(PlaylistSidebarNode.folder))
        members.append(
            contentsOf: summaries.filter { summary in
                guard !summary.isUnreadable else { return false }
                if parentID == nil {
                    guard let pid = summary.parentFolderID else { return true }
                    return !validFolderIDs.contains(pid)
                }
                return summary.parentFolderID == parentID
            }
            .map(PlaylistSidebarNode.playlist))
        return sortSidebarNodes(members, rank: rank)
    }

    /// 依規格 W1 步驟 3 重建完整扁平順序：容器前序（DFS preorder）輸出各容器的
    /// P5 可見序列（目標容器移除被搬節點後依 anchor 插入，`.before(anchorID)` 即使
    /// anchorID 原為未入列節點也能命中），保留區原序接尾，並去重保留首次出現。
    private func rebuildOrderAfterDrop(
        movedNodeID: UUID,
        targetContainerID: UUID?,
        anchor: SidebarDropAnchor,
        existingOrder: [UUID],
        folders: [PlaylistFolder],
        summaries: [PlaylistSummary]
    ) -> [UUID] {
        let validFolderIDs = Set(folders.map(\.id))
        let rank = Dictionary(
            existingOrder.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
        let knownIDs = Set(summaries.filter { !$0.isUnreadable }.map(\.id)).union(validFolderIDs)

        var result: [UUID] = []
        var visitedFolders: Set<UUID> = []

        func emitContainer(_ containerID: UUID?) {
            var sequence = visibleSequence(
                in: containerID, folders: folders, summaries: summaries,
                validFolderIDs: validFolderIDs, rank: rank
            ).map(\.id).filter { $0 != movedNodeID }

            if containerID == targetContainerID {
                switch anchor {
                case .before(let anchorID):
                    if let idx = sequence.firstIndex(of: anchorID) {
                        sequence.insert(movedNodeID, at: idx)
                    } else {
                        sequence.append(movedNodeID)
                    }
                case .end:
                    sequence.append(movedNodeID)
                }
            }

            for id in sequence {
                result.append(id)
                if validFolderIDs.contains(id), visitedFolders.insert(id).inserted {
                    emitContainer(id)
                }
            }
        }

        emitContainer(nil)
        result.append(contentsOf: existingOrder.filter { !knownIDs.contains($0) })

        var seen: Set<UUID> = []
        return result.filter { seen.insert($0).inserted }
    }

    /// 側欄節點（純記憶體快照，零磁碟 I/O）：只讀 `cachedOrder`、`folders`、`summaries`
    /// 與 `foldersIndexState`。index 非 ok／missing 時依規格 P5：根層顯示全部可讀清單
    /// （依 modifiedAt desc、uuidString asc，不套自訂順序、不含資料夾），子層回 []。
    /// 懸空 `parentFolderID` 的清單依規格 I4 顯示於根層。
    public func sidebarNodes(in parentID: UUID?) -> [PlaylistSidebarNode] {
        guard canWriteFoldersIndex else {
            guard parentID == nil else { return [] }
            let members = summaries.filter { !$0.isUnreadable }.map(PlaylistSidebarNode.playlist)
            return sortSidebarNodes(members, rank: [:])
        }
        let validFolderIDs = Set(folders.map(\.id))
        let rank = Dictionary(
            cachedOrder.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
        return visibleSequence(
            in: parentID, folders: folders, summaries: summaries,
            validFolderIDs: validFolderIDs, rank: rank)
    }

    /// 側欄拖放搬移的單一入口（規格 §6 W1）：把清單或資料夾搬到目標容器（nil = 根層），
    /// 先完成 gate／self-anchor／容器與 I2/I3／存在性驗證，再寫清單檔（不動 modifiedAt）
    /// 或資料夾 index，最後依 W1 步驟 3 重建並 atomicWrite 順序檔（即使順序檔尚不存在
    /// 也會建立）。不呼叫 refreshLibrary()。
    @discardableResult
    public func applySidebarDrop(
        nodeID: UUID, to containerID: UUID?, anchor: SidebarDropAnchor
    ) -> Bool {
        guard canWriteFoldersIndex, let orderState = readOrderFile() else { return false }
        let existingOrder = orderState.ids
        if case .before(let anchorID) = anchor, anchorID == nodeID { return false }

        var targetDepth = 0
        if let containerID {
            guard containerID != nodeID else { return false }
            guard folders.contains(where: { $0.id == containerID }) else { return false }
            guard let depth = PlaylistFoldersCodec.depth(of: containerID, in: folders) else {
                return false
            }
            targetDepth = depth
        }

        var updatedSummaries = summaries
        var updatedFolders = folders
        if let summaryIndex = updatedSummaries.firstIndex(where: { $0.id == nodeID }) {
            guard !updatedSummaries[summaryIndex].isUnreadable else { return false }
            // 清單：level 0、高度 0；可進根層／L1／L2（見 isLegalReparent）。
            guard PlaylistFoldersCodec.isLegalReparent(
                nodeLevel: 0, subtreeHeight: 0, targetDepth: targetDepth)
            else { return false }
            guard var doc = loadDocument(id: nodeID) else { return false }
            doc.parentFolderID = containerID
            do {
                let data = try JSONEncoder().encode(doc)
                try atomicWrite(data, to: fileURL(for: doc.id))
                health.recordSuccess(.playlists)
            } catch {
                health.record(.playlists, error)
                return false
            }
            // 只改歸屬：modifiedAt／count／name 保持原值。
            updatedSummaries[summaryIndex].parentFolderID = containerID
        } else if let folderIndex = updatedFolders.firstIndex(where: { $0.id == nodeID }) {
            // 資料夾：level 1、高 subtreeFolderHeight；另擋自身與子孫（成環）。
            guard !PlaylistFoldersCodec.wouldCreateCycle(
                moving: nodeID, to: containerID, in: updatedFolders)
            else { return false }
            guard PlaylistFoldersCodec.isLegalReparent(
                nodeLevel: 1,
                subtreeHeight: PlaylistFoldersCodec.subtreeFolderHeight(
                    of: nodeID, in: updatedFolders),
                targetDepth: targetDepth)
            else { return false }
            updatedFolders[folderIndex].parentFolderID = containerID
            updatedFolders[folderIndex].modifiedAt = Date()
            guard persistFoldersIndex(updatedFolders) else { return false }
        } else {
            return false
        }

        let newOrder = rebuildOrderAfterDrop(
            movedNodeID: nodeID,
            targetContainerID: containerID,
            anchor: anchor,
            existingOrder: existingOrder,
            folders: updatedFolders,
            summaries: updatedSummaries)
        var effectiveOrder = existingOrder
        do {
            let data = try JSONEncoder().encode(newOrder)
            try atomicWrite(data, to: orderFileURL)
            health.recordSuccess(.playlists)
            effectiveOrder = newOrder
        } catch {
            // 歸屬已寫入；順序檔寫失敗只記錄 health（比照 setPlaylistParent）。
            health.record(.playlists, error)
        }
        cachedOrder = effectiveOrder
        summaries = applyingOrder(effectiveOrder, to: updatedSummaries)
        return true
    }

    /// 資料夾播放的曲目收集（不建立假清單）：依側欄順序走該資料夾一層，
    /// 清單節點直接附上其曲目；子資料夾節點再走其下一層、只附清單曲目，
    /// 不再深入孫層。曲目保留清單內的原始 id 與順序；讀不到的清單略過。
    public func folderPlaybackItems(folderID: UUID) -> [PlaylistItem] {
        var items: [PlaylistItem] = []
        for node in sidebarNodes(in: folderID) {
            switch node {
            case .playlist(let summary):
                if let doc = loadDocument(id: summary.id) {
                    items.append(contentsOf: doc.items)
                }
            case .folder(let childFolder):
                for childNode in sidebarNodes(in: childFolder.id) {
                    guard case .playlist(let summary) = childNode,
                        let doc = loadDocument(id: summary.id)
                    else { continue }
                    items.append(contentsOf: doc.items)
                }
            }
        }
        return items
    }

    /// 側欄拖拉排序：只改顯示順序（寫入順序檔），不動各清單內容與修改時間。
    /// 順序檔損壞（`readOrderFile()` 回 nil）時不覆寫原檔、只記錄 health，
    /// 但畫面移動仍生效（`summaries` 照常更新）；無檔（`([], false)`）或可解碼陣列
    /// 則維持寫回順序檔。
    public func moveSummaries(from source: IndexSet, to destination: Int) {
        var newOrder = summaries
        newOrder.move(fromOffsets: source, toOffset: destination)
        if let orderState = readOrderFile() {
            cachedOrder = rewriteOrderPreservingForeignIDs(
                newRootPlaylistOrder: newOrder.filter { $0.parentFolderID == nil }.map(\.id),
                existingOrder: orderState.ids)
        } else {
            // 順序檔存在卻解不出 [UUID]：不得覆寫原檔，只記錄 health；
            // 畫面移動仍照常套用（見下方 summaries 賦值）。
            health.record(.playlists, CocoaError(.fileReadCorruptFile))
        }
        summaries = newOrder
    }

    /// 把新的根層清單順序併回現有順序檔：舊陣列中屬於根層清單的槽位依序填入
    /// `newRootPlaylistOrder`，其他 id（資料夾 id、非根層清單 id、已不存在的 id）
    /// 原槽保留；根層槽位不足時多出的 id 依序 append 到尾端。`existingOrder`
    /// 由呼叫端先以 `readOrderFile()` 取得（不存在時為空陣列），本函式不處理
    /// 損壞檔——損壞時呼叫端根本不會進到這裡。
    private func rewriteOrderPreservingForeignIDs(
        newRootPlaylistOrder: [UUID], existingOrder: [UUID]
    ) -> [UUID] {
        let oldOrder = existingOrder
        let rootPlaylistIDs = Set(summaries.filter { $0.parentFolderID == nil }.map(\.id))
        var result: [UUID] = []
        result.reserveCapacity(max(oldOrder.count, newRootPlaylistOrder.count))
        var nextIndex = 0
        for id in oldOrder {
            if rootPlaylistIDs.contains(id) {
                // 舊檔根層槽多於新順序（例如舊檔有重複 id）時，多餘槽位沒有
                // 新 id 可填，直接省略；該清單 id 已在先前槽位填入，不遺失。
                if nextIndex < newRootPlaylistOrder.count {
                    result.append(newRootPlaylistOrder[nextIndex])
                    nextIndex += 1
                }
            } else {
                result.append(id)
            }
        }
        if nextIndex < newRootPlaylistOrder.count {
            result.append(contentsOf: newRootPlaylistOrder.dropFirst(nextIndex))
        }
        do {
            let data = try JSONEncoder().encode(result)
            try atomicWrite(data, to: orderFileURL)
            health.recordSuccess(.playlists)
            return result
        } catch {
            health.record(.playlists, error)
            return existingOrder
        }
    }

    private func quarantine(_ url: URL) {
        let dest = url.appendingPathExtension("corrupt")
        do {
            try FileManager.default.moveItem(at: url, to: dest)
        } catch {
            health.record(.playlists, error)
        }
    }

    // MARK: - CRUD

    @discardableResult
    public func createPlaylist(
        named name: String, items: [PlaylistItem] = [],
        shortTrackSkip: ShortTrackSkipPreference? = nil
    ) -> PlaylistDocument {
        var doc = PlaylistDocument(
            name: name.isEmpty ? L10n.tr("copy.untitledList") : name, items: items,
            shortTrackSkip: shortTrackSkip)
        doc.modifiedAt = Date()
        save(doc)
        return doc
    }

    /// Writes the list-level short-track-skip preference (nil clears the
    /// override so the list inherits the system default). Deliberately does
    /// NOT go through `save(_:)`: the preference is not a content edit, so
    /// `modifiedAt` (and thus the sidebar order) stays untouched.
    public func updateShortTrackSkip(
        _ preference: ShortTrackSkipPreference?, for listID: UUID
    ) {
        guard var doc = loadDocument(id: listID) else { return }
        doc.shortTrackSkip = preference
        let url = fileURL(for: doc.id)
        do {
            let data = try JSONEncoder().encode(doc)
            try atomicWrite(data, to: url)
            health.recordSuccess(.playlists)
        } catch {
            health.record(.playlists, error)
        }
        // No refreshLibrary(): the preference is not part of the summary
        // (name/count/modifiedAt all unchanged), so summaries already match
        // what a full rescan would produce.
    }

    /// Moves a list into a folder (back to the root when `folderID` is nil)
    /// by changing only its `parentFolderID` and its slot in the order file.
    /// Deliberately does NOT go through `save(_:)`: a reparent is not a
    /// content edit, so `modifiedAt` stays untouched. Returns false writing
    /// nothing when the folder index is corrupt/unreadable, the order file
    /// exists but does not decode as `[UUID]`, the folder is missing or
    /// deeper than level 2, or the list cannot be loaded. Once the list
    /// file is written, a failed order-file write only records health: the
    /// parent change stands (the order file is just a cache) and the result
    /// is true. When no order file exists yet, none is created; when one
    /// exists, the moved id lands at the tail of the regular ids (ids still
    /// in summaries or folders), before any reserved foreign ids.
    @discardableResult
    public func setPlaylistParent(id: UUID, folderID: UUID?) -> Bool {
        // 順序檔存在卻解不出 [UUID] 時整體拒絕：先驗好才寫清單檔，避免
        // 清單已搬移、順序檔卻寫不進去的半套狀態。不存在時之後不建立新檔。
        guard canWriteFoldersIndex, let orderState = readOrderFile() else { return false }
        if let folderID {
            guard folders.contains(where: { $0.id == folderID }) else { return false }
            let depth = PlaylistFoldersCodec.depth(of: folderID, in: folders)
            guard depth == 1 || depth == 2 else { return false }
        }
        guard let summaryIndex = summaries.firstIndex(where: { $0.id == id }) else {
            return false
        }
        guard var doc = loadDocument(id: id) else { return false }
        doc.parentFolderID = folderID
        do {
            let data = try JSONEncoder().encode(doc)
            try atomicWrite(data, to: fileURL(for: doc.id))
            health.recordSuccess(.playlists)
        } catch {
            health.record(.playlists, error)
            return false
        }
        // 只改這筆 summary 的歸屬：modifiedAt／count／name 保持原值。
        var updatedSummaries = summaries
        updatedSummaries[summaryIndex].parentFolderID = folderID
        var effectiveOrder = orderState.ids
        if orderState.exists {
            let summaryIDs = Set(updatedSummaries.map(\.id))
            let folderIDs = Set(folders.map(\.id))
            let remainingOrder = orderState.ids.filter { $0 != id }
            let reservedIDs = remainingOrder.filter {
                !summaryIDs.contains($0) && !folderIDs.contains($0)
            }
            let regularIDs = remainingOrder.filter {
                summaryIDs.contains($0) || folderIDs.contains($0)
            }
            let newOrder = regularIDs + [id] + reservedIDs
            do {
                let data = try JSONEncoder().encode(newOrder)
                try atomicWrite(data, to: orderFileURL)
                health.recordSuccess(.playlists)
                effectiveOrder = newOrder
            } catch {
                // 歸屬以已寫入的清單檔為準；順序檔只是順序快取，寫失敗只記錄
                // health，不回滾 summary、也不回 false。
                health.record(.playlists, error)
            }
        }
        cachedOrder = effectiveOrder
        summaries = applyingOrder(effectiveOrder, to: updatedSummaries)
        return true
    }

    public func loadDocument(id: UUID) -> PlaylistDocument? {
        let url = fileURL(for: id)
        guard let data = try? Data(contentsOf: url),
            let doc = try? JSONDecoder().decode(PlaylistDocument.self, from: data),
            doc.schemaVersion <= 1
        else { return nil }
        return doc
    }

    public func save(_ doc: PlaylistDocument) {
        _ = saveReportingResult(doc)
    }

    /// Writes one list and reports whether the bytes reached disk. Callers
    /// that keep derived state (the queue's dirty flag and source list) must
    /// branch on this result: `health` holds only the latest message per
    /// source, so a repeated failure records the identical text and looks
    /// unchanged.
    @discardableResult
    func saveReportingResult(_ doc: PlaylistDocument) -> Bool {
        var doc = doc
        doc.schemaVersion = 1
        doc.modifiedAt = Date()
        let url = fileURL(for: doc.id)
        var wrote = false
        do {
            let data = try JSONEncoder().encode(doc)
            try atomicWrite(data, to: url)
            health.recordSuccess(.playlists)
            wrote = true
        } catch {
            // Never crash on save failure; record for UI banner and keep old copy.
            health.record(.playlists, error)
        }
        // Own-change fast path: update only this list's summary (a full
        // refreshLibrary() would re-read and re-decode every other list —
        // the measured dominant cost of every mutation). On write failure
        // the on-disk copy is still the old one, so the existing summary
        // stays correct untouched.
        if wrote { upsertSummary(for: doc) }
        return wrote
    }

    /// Replaces (or inserts) one list's summary and re-applies the sidebar
    /// order — the same result `refreshLibrary()` would compute for this
    /// list, without touching any other file. A previously unreadable
    /// summary for this id (random UUID, keyed by file stem) is superseded.
    private func upsertSummary(for doc: PlaylistDocument) {
        if let orderState = readOrderFile() {
            cachedOrder = orderState.ids
        }
        var updated = summaries
        updated.removeAll { $0.isUnreadable && $0.name == doc.id.uuidString }
        corruptNames.removeAll { $0 == doc.id.uuidString }
        needsUpdateNames.removeAll { $0 == doc.name }
        let summary = PlaylistSummary(
            id: doc.id, name: doc.name, count: doc.items.count,
            modifiedAt: doc.modifiedAt, parentFolderID: doc.parentFolderID)
        if let idx = updated.firstIndex(where: { $0.id == doc.id }) {
            updated[idx] = summary
        } else {
            updated.append(summary)
        }
        summaries = applyingOrder(cachedOrder, to: updated)
    }

    /// Renames a list. Whitespace is trimmed; an empty result is ignored.
    public func rename(id: UUID, to name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, var doc = loadDocument(id: id) else { return }
        doc.name = trimmed
        save(doc)
    }

    @discardableResult
    public func duplicate(id: UUID) -> PlaylistDocument? {
        guard let doc = loadDocument(id: id) else { return nil }
        var copy = doc
        copy.id = UUID()
        copy.name = doc.name + L10n.tr("ui.544689de04")
        copy.createdAt = Date()
        save(copy)
        return loadDocument(id: copy.id) ?? copy
    }

    @discardableResult
    public func delete(id: UUID) -> PlaylistDocument? {
        guard let doc = loadDocument(id: id) else { return nil }
        var removed = false
        do {
            try FileManager.default.removeItem(at: fileURL(for: id))
            health.recordSuccess(.playlists)
            removed = true
        } catch {
            health.record(.playlists, error)
        }
        if removed { summaries.removeAll { $0.id == id } }
        return doc
    }

    public func restore(_ doc: PlaylistDocument) {
        save(doc)
    }

    // MARK: - Items

    public func addFiles(_ urls: [URL], to id: UUID) {
        guard var doc = loadDocument(id: id) else { return }
        for url in urls {
            let item = makeItem(for: url)
            doc.items.append(item)
            warmMetadata(item: item, listID: doc.id)
        }
        save(doc)
    }

    /// Appends ready-made items, skipping songs the list already holds
    /// (same normalized path). New entries get a fresh id so the same item
    /// can be added to several lists without id clashes.
    @discardableResult
    public func appendItems(
        _ items: [PlaylistItem], to listID: UUID
    ) -> (added: Int, skippedDuplicates: Int) {
        guard var doc = loadDocument(id: listID) else { return (0, 0) }
        var seen = Set(doc.items.map { SynthTrackCatalog.key(for: $0) })
        var added = 0
        var skipped = 0
        for item in items {
            let key = SynthTrackCatalog.key(for: item)
            if seen.contains(key) {
                skipped += 1
                continue
            }
            seen.insert(key)
            var copy = item
            copy.id = UUID()
            doc.items.append(copy)
            added += 1
        }
        if added > 0 { save(doc) }
        return (added, skipped)
    }

    /// Removes entries from the list only; files on disk are never touched.
    public func removeItems(ids: Set<UUID>, from listID: UUID) {
        guard !ids.isEmpty, var doc = loadDocument(id: listID) else { return }
        let before = doc.items.count
        doc.items.removeAll { ids.contains($0.id) }
        missingIDs.subtract(ids)
        guard doc.items.count != before else { return }
        save(doc)
    }

    public func moveItems(from source: IndexSet, to destination: Int, in listID: UUID) {
        guard var doc = loadDocument(id: listID) else { return }
        doc.items.move(fromOffsets: source, toOffset: destination)
        save(doc)
    }

    public func makeItem(for url: URL) -> PlaylistItem {
        let bookmark = (try? BookmarkResolver.makeBookmark(for: url)) ?? Data()
        var item = PlaylistItem(
            title: url.deletingPathExtension().lastPathComponent,
            bookmark: bookmark, fallbackPath: url.path)
        if let provider = metadataProvider {
            let info = provider(url)
            if let t = info.title, !t.isEmpty { item.title = t }
            item.durationSec = info.durationSec
            item.standard = info.standard
        } else {
            warmMetadata(item: item, listID: nil)
        }
        refreshMissing(item: item)
        return item
    }

    /// Low-priority header warm (never touches the playing engine; only
    /// fills title/duration/standard when the provider is set, else keeps
    /// filename + --:--).
    private func warmMetadata(item: PlaylistItem, listID: UUID?) {
        guard metadataProvider != nil else { return }
        // Metadata fill happens synchronously in makeItem when a provider
        // exists; this hook keeps the call site for future async parsing.
    }

    private func refreshMissing(item: PlaylistItem) {
        let r = BookmarkResolver.resolve(item)
        if r.isMissing { missingIDs.insert(item.id) } else { missingIDs.remove(item.id) }
    }

    public func refreshMissing(for items: [PlaylistItem]) {
        for item in items { refreshMissing(item: item) }
    }

    /// Foreground/deferred whole-index refresh: bookmark + file checks run
    /// off the main actor, then merge into the memory cache. View bodies only
    /// ever read `missingIDs`.
    public func refreshMissingAsync(for items: [PlaylistItem]) {
        guard !items.isEmpty else { return }
        missingTask?.cancel()
        let snapshot = items
        missingTask = Task.detached(priority: .utility) { [weak self] in
            var missing = Set<UUID>()
            for item in snapshot where BookmarkResolver.resolve(item).isMissing {
                missing.insert(item.id)
            }
            if Task.isCancelled { return }
            await MainActor.run {
                guard let self else { return }
                let ids = Set(snapshot.map(\.id))
                self.missingIDs.subtract(ids)
                self.missingIDs.formUnion(missing)
            }
        }
    }

    /// Pure memory read: never resolves a bookmark or touches the file system
    /// from a view body. Refreshed on load / add / remove / relink / foreground.
    public func isMissing(_ item: PlaylistItem) -> Bool {
        missingIDs.contains(item.id)
    }

    public func relink(_ item: PlaylistItem, in listID: UUID, to newURL: URL) {
        guard var doc = loadDocument(id: listID) else { return }
        guard let idx = doc.items.firstIndex(where: { $0.id == item.id }) else { return }
        doc.items[idx] = BookmarkResolver.relinked(item, newURL: newURL)
        missingIDs.remove(item.id)
        save(doc)
    }

    // MARK: - Queue session (500ms debounce, restores paused)

    public func saveSession(_ session: QueueSession) {
        sessionTask?.cancel()
        sessionTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(500))
            guard !Task.isCancelled else { return }
            self?.writeSession(session)
        }
    }

    public func saveSessionNow(_ session: QueueSession) {
        sessionTask?.cancel()
        writeSession(session)
    }

    private func writeSession(_ session: QueueSession) {
        var s = session
        s.schemaVersion = 1
        let url = baseDirectory.appendingPathComponent("queue-session.json")
        do {
            let data = try JSONEncoder().encode(s)
            try atomicWrite(data, to: url)
            health.recordSuccess(.playlists)
        } catch {
            health.record(.playlists, error)
        }
    }

    public func loadSession() -> QueueSession? {
        let url = baseDirectory.appendingPathComponent("queue-session.json")
        guard let data = try? Data(contentsOf: url),
            let s = try? JSONDecoder().decode(QueueSession.self, from: data)
        else { return nil }
        refreshMissing(for: s.items)
        return s
    }

    // MARK: - M3U

    public func exportM3U(listID: UUID, to url: URL) throws {
        guard let doc = loadDocument(id: listID) else { throw CocoaError.error(.fileNoSuchFile) }
        let rows = doc.items.map { item -> (path: String, title: String?, durationSec: Double?) in
            let resolved = BookmarkResolver.resolve(item)
            return (resolved.url?.path ?? item.fallbackPath, item.title, item.durationSec)
        }
        let text = M3UCodec.encode(items: rows, exportURL: url)
        guard let data = text.data(using: .utf8) else { throw CocoaError.error(.fileWriteUnknown) }
        try atomicWrite(data, to: url)
    }

    public func importM3U(from url: URL) -> (doc: PlaylistDocument, missing: Int) {
        let text: String
        if let data = try? Data(contentsOf: url) {
            text = M3UCodec.decodeText(from: data)
        } else {
            text = ""
        }
        let base = url.deletingLastPathComponent()
        let result = M3UCodec.decode(text, baseDirectory: base)
        var items: [PlaylistItem] = []
        for e in result.entries {
            let fileURL = URL(fileURLWithPath: e.path)
            var item = makeItem(for: fileURL)
            if let t = e.title, !t.isEmpty { item.title = t }
            if let d = e.durationSec { item.durationSec = d }
            items.append(item)
        }
        let name = url.deletingPathExtension().lastPathComponent
        let doc = createPlaylist(named: name, items: items)
        refreshMissing(for: items)
        return (doc, result.missingCount)
    }

    // MARK: - Paths + atomic write

    func fileURL(for id: UUID) -> URL {
        baseDirectory.appendingPathComponent("\(id.uuidString).json")
    }

    private func atomicWrite(_ data: Data, to url: URL) throws {
        let tmp = url.appendingPathExtension("tmp-\(UUID().uuidString)")
        try data.write(to: tmp, options: .atomic)
        if FileManager.default.fileExists(atPath: url.path) {
            _ = try FileManager.default.replaceItemAt(url, withItemAt: tmp)
        } else {
            try FileManager.default.moveItem(at: tmp, to: url)
        }
    }

    // MARK: - Default header probe (lightweight, off the audio path)

    /// Best-effort filename probe used when no provider is injected.
    /// Real duration/standard arrive after first load via the engine.
    public static func defaultHeader(for url: URL) -> TrackHeaderInfo {
        TrackHeaderInfo(title: url.deletingPathExtension().lastPathComponent)
    }
}
