// SPDX-License-Identifier: GPL-3.0-or-later
// 資料夾記錄型別、index 編解碼與純幾何函式（規格 docs/PLAYLIST_FOLDERS_SPEC.md 第 2、3、5 節）。
// 本檔只有純資料與純函式：不做檔案 I/O、不碰 PlaylistStore。

import Foundation

/// 資料夾記錄（index 檔的唯一內容）。日期編解碼複製 PlaylistDocument 的
/// ISO8601 寫法：寫入含小數秒，讀入容忍無小數秒（及 timeInterval 數字）。
public struct PlaylistFolder: Sendable, Codable, Equatable, Identifiable {
    public var id: UUID
    public var name: String
    public var parentFolderID: UUID?
    public var createdAt: Date
    public var modifiedAt: Date
    /// 固定為 1（規格 I7 只約束清單檔，此處 index 記錄同樣定版 1）。
    public var schemaVersion: Int

    public init(
        id: UUID = UUID(),
        name: String,
        parentFolderID: UUID? = nil,
        createdAt: Date = Date(),
        modifiedAt: Date = Date()
    ) {
        schemaVersion = 1
        self.id = id
        self.name = name
        self.parentFolderID = parentFolderID
        self.createdAt = createdAt
        self.modifiedAt = modifiedAt
    }

    enum CodingKeys: String, CodingKey {
        case id, name, parentFolderID, createdAt, modifiedAt, schemaVersion
    }

    // 以下兩個 formatter 與 PlaylistModels.swift 的 PlaylistDocument 完全相同。
    private static var iso8601: ISO8601DateFormatter {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }

    private static var iso8601Fallback: ISO8601DateFormatter {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        // id 與 name 是必要欄位：缺失或型別錯誤時拋錯，由 codec 隔離該筆。
        id = try c.decode(UUID.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        // parentFolderID 先以 String 解：nil／空字串／非 UUID 一律視為無父層，
        // 保留該筆記錄（不經 decodeIfPresent(UUID.self)，避免整筆被隔離）。
        let parentString = try? c.decodeIfPresent(String.self, forKey: .parentFolderID)
        if let parentString, !parentString.isEmpty {
            parentFolderID = UUID(uuidString: parentString)
        } else {
            parentFolderID = nil
        }
        // schemaVersion 缺鍵（或 null）→ 1；能解成 Int 則保留；型別不是 Int
        // （例如字串）時 decodeIfPresent 拋錯，由 codec 隔離該筆並計數。
        schemaVersion = try c.decodeIfPresent(Int.self, forKey: .schemaVersion) ?? 1
        // Dates are ISO8601 strings per p.10 (tolerate timeInterval too).
        if let s = try? c.decode(String.self, forKey: .createdAt),
            let d = Self.iso8601.date(from: s) ?? Self.iso8601Fallback.date(from: s)
        {
            createdAt = d
        } else if let t = try? c.decode(Double.self, forKey: .createdAt) {
            createdAt = Date(timeIntervalSince1970: t)
        } else {
            // 缺失或字串無法以任一 ISO8601 格式解析 → 拋錯隔離該筆，禁止以 Date() 填補。
            throw DecodingError.dataCorruptedError(
                forKey: .createdAt, in: c,
                debugDescription: "createdAt missing or unparseable")
        }
        if let s = try? c.decode(String.self, forKey: .modifiedAt),
            let d = Self.iso8601.date(from: s) ?? Self.iso8601Fallback.date(from: s)
        {
            modifiedAt = d
        } else if let t = try? c.decode(Double.self, forKey: .modifiedAt) {
            modifiedAt = Date(timeIntervalSince1970: t)
        } else {
            // 缺失或字串無法以任一 ISO8601 格式解析 → 拋錯隔離該筆，禁止以 Date() 填補。
            throw DecodingError.dataCorruptedError(
                forKey: .modifiedAt, in: c,
                debugDescription: "modifiedAt missing or unparseable")
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(schemaVersion, forKey: .schemaVersion)
        try c.encode(id, forKey: .id)
        try c.encode(name, forKey: .name)
        try c.encodeIfPresent(parentFolderID, forKey: .parentFolderID)
        try c.encode(Self.iso8601.string(from: createdAt), forKey: .createdAt)
        try c.encode(Self.iso8601.string(from: modifiedAt), forKey: .modifiedAt)
    }
}

/// index 檔案狀態（規格第 4 節狀態機）。
public enum FoldersIndexState: String, Sendable {
    case ok
    case missing
    case unreadable
    case corrupt
}

/// index 解碼結果：整份損壞為 .corrupt；陣列中單筆異常只隔離該筆並計數。
public enum FoldersIndexDecodeResult: Equatable {
    case ok([PlaylistFolder], droppedRecords: Int)
    case corrupt
}

/// index 編解碼與純幾何函式（規格 I2／I3）。所有走訪都有界：
/// 節點數上限 10000、深度上限 3，超出視為環並拒絕（見各函式說明）。
public enum PlaylistFoldersCodec {
    private static let maxTraversalNodes = 10_000
    private static let maxTraversalDepth = 3

    public static func encode(_ folders: [PlaylistFolder]) throws -> Data {
        try JSONEncoder().encode(folders)
    }

    /// 整份 JSON 解不開或不是陣列 → .corrupt；能解成陣列但個別元素缺必要欄位
    /// （id 或 name，包括 UUID 格式錯誤）→ 丟棄該筆並計入 droppedRecords。
    public static func decode(_ data: Data) -> FoldersIndexDecodeResult {
        guard let raw = try? JSONSerialization.jsonObject(with: data),
            let elements = raw as? [Any]
        else {
            return .corrupt
        }
        var folders: [PlaylistFolder] = []
        var droppedRecords = 0
        let decoder = JSONDecoder()
        for element in elements {
            do {
                // 包成單元素陣列再解，元素本身是標量（如數字、null）也能走同一路徑。
                let elementData = try JSONSerialization.data(withJSONObject: [element])
                let decoded = try decoder.decode([PlaylistFolder].self, from: elementData)
                folders.append(contentsOf: decoded)
            } catch {
                droppedRecords += 1
            }
        }
        return .ok(folders, droppedRecords: droppedRecords)
    }

    /// 資料夾節點深度（D0）：根層資料夾 = 1，其子資料夾 = 2。
    /// 節點不在 folders、父鏈懸空、成環或深度超過 3（走訪界限）→ nil。
    /// 清單不在 folders 內，呼叫端需自行給清單深度（容器深度 + 0）。
    public static func depth(of nodeID: UUID, in folders: [PlaylistFolder]) -> Int? {
        var byID: [UUID: PlaylistFolder] = [:]
        for folder in folders where byID[folder.id] == nil {
            byID[folder.id] = folder
        }
        guard var current = byID[nodeID] else { return nil }
        var visited: Set<UUID> = [current.id]
        var result = 1
        while let parentID = current.parentFolderID {
            if visited.contains(parentID) { return nil }
            guard let parent = byID[parentID] else { return nil }
            result += 1
            if result > maxTraversalDepth { return nil }
            visited.insert(parentID)
            current = parent
        }
        return result
    }

    /// 子孫中資料夾節點的最大相對層級（h，I2）：沒有子資料夾 = 0；
    /// 有一層子資料夾 = 1。節點不在 folders 時視為無子資料夾，回傳 0。
    /// 走訪超出界限（相對深度 > 3 或節點 > 10000，含成環造成的異常結構）
    /// 時回傳 Int.max 哨兵值，確保任何 I2 判定都拒絕（isLegalReparent 已避免溢位）。
    /// 已造訪集合保證成環時必終止：重訪的節點不再計入高度。
    public static func subtreeFolderHeight(of folderID: UUID, in folders: [PlaylistFolder]) -> Int {
        var childrenByParent: [UUID: [UUID]] = [:]
        for folder in folders {
            if let parentID = folder.parentFolderID {
                childrenByParent[parentID, default: []].append(folder.id)
            }
        }
        guard folders.contains(where: { $0.id == folderID }) else { return 0 }
        var visited: Set<UUID> = [folderID]
        var frontier: [UUID] = [folderID]
        var height = 0
        var relativeDepth = 0
        while !frontier.isEmpty {
            var nextFrontier: [UUID] = []
            for parentID in frontier {
                for childID in childrenByParent[parentID, default: []] {
                    if visited.contains(childID) { continue }
                    visited.insert(childID)
                    if visited.count > maxTraversalNodes { return Int.max }
                    nextFrontier.append(childID)
                }
            }
            if nextFrontier.isEmpty { break }
            relativeDepth += 1
            if relativeDepth > maxTraversalDepth { return Int.max }
            height = relativeDepth
            frontier = nextFrontier
        }
        return height
    }

    /// I2：移入後 targetDepth + nodeLevel + subtreeHeight <= 2。
    /// nodeLevel：清單 = 0、資料夾 = 1；targetDepth：根容器 = 0、L1 資料夾 = 1、L2 資料夾 = 2。
    /// 改寫為減法比較，讓 subtreeHeight 為 Int.max 哨兵值時也不溢位。
    public static func isLegalReparent(nodeLevel: Int, subtreeHeight: Int, targetDepth: Int) -> Bool {
        subtreeHeight <= 2 - targetDepth - nodeLevel
    }

    /// I3：目標是被搬節點自身或其子孫時成環。由目標沿父鏈上走，碰到被搬節點即成環。
    /// 目標為 nil（根層）→ false。目標不在 folders 中 → false（存在性由呼叫端驗）。
    /// 父鏈成環、或走訪深度超過 3（鏈式走訪的深度界限先觸發）→ true（視為環，拒絕）。
    public static func wouldCreateCycle(
        moving folderID: UUID, to targetFolderID: UUID?, in folders: [PlaylistFolder]
    ) -> Bool {
        guard let targetFolderID else { return false }
        if targetFolderID == folderID { return true }
        var byID: [UUID: PlaylistFolder] = [:]
        for folder in folders where byID[folder.id] == nil {
            byID[folder.id] = folder
        }
        guard var current = byID[targetFolderID] else { return false }
        var visited: Set<UUID> = [targetFolderID]
        while let parentID = current.parentFolderID {
            if parentID == folderID { return true }
            if visited.contains(parentID) { return true }
            guard let parent = byID[parentID] else { return false }
            visited.insert(parentID)
            if visited.count > maxTraversalDepth { return true }
            current = parent
        }
        return false
    }
}
