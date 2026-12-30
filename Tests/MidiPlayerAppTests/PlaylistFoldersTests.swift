// SPDX-License-Identifier: GPL-3.0-or-later
// 資料夾記錄型別、index 編解碼與純幾何函式（規格 I2／I3）測例。

import Foundation
import Testing

@testable import MidiPlayerAppKit

private let fixedDate = Date(timeIntervalSince1970: 1_700_000_000)

private func makeFolder(
    _ name: String,
    id: UUID = UUID(),
    parent: UUID? = nil
) -> PlaylistFolder {
    PlaylistFolder(
        id: id, name: name, parentFolderID: parent,
        createdAt: fixedDate, modifiedAt: fixedDate)
}

@Suite struct PlaylistFoldersTests {
    @Test func encodeDecodeRoundTripPreservesParentAndNil() throws {
        let root = makeFolder("Root")
        let child = makeFolder("Child", parent: root.id)
        let folders = [root, child]

        let data = try PlaylistFoldersCodec.encode(folders)
        let result = PlaylistFoldersCodec.decode(data)

        #expect(result == .ok(folders, droppedRecords: 0))
        #expect(root.schemaVersion == 1)
        #expect(child.schemaVersion == 1)
        let encoded = String(decoding: data, as: UTF8.self)
        #expect(encoded.contains("\".000Z\"") || encoded.contains(".000"))
    }

    @Test func wholeBadJSONIsCorrupt() {
        #expect(PlaylistFoldersCodec.decode(Data("{ not json".utf8)) == .corrupt)
        #expect(PlaylistFoldersCodec.decode(Data("{}".utf8)) == .corrupt)
        #expect(PlaylistFoldersCodec.decode(Data()) == .corrupt)
    }

    @Test func recordMissingNameIsDropped() {
        let kept1 = UUID()
        let dropped = UUID()
        let kept2 = UUID()
        let json = """
        [
          {"id":"\(kept1)","name":"Keep 1","parentFolderID":null,"createdAt":"2023-11-14T22:13:20.000Z","modifiedAt":"2023-11-14T22:13:20.000Z","schemaVersion":1},
          {"id":"\(dropped)","createdAt":"2023-11-14T22:13:20.000Z","modifiedAt":"2023-11-14T22:13:20.000Z","schemaVersion":1},
          {"id":"\(kept2)","name":"Keep 2","createdAt":"2023-11-14T22:13:20.000Z","modifiedAt":"2023-11-14T22:13:20.000Z","schemaVersion":1}
        ]
        """
        let result = PlaylistFoldersCodec.decode(Data(json.utf8))
        #expect(result == .ok(
            [makeFolder("Keep 1", id: kept1), makeFolder("Keep 2", id: kept2)],
            droppedRecords: 1))
    }

    @Test func recordMissingIDIsDropped() {
        let kept = UUID()
        let json = """
        [
          {"name":"No ID","createdAt":"2023-11-14T22:13:20.000Z","modifiedAt":"2023-11-14T22:13:20.000Z","schemaVersion":1},
          {"id":"\(kept)","name":"Kept","createdAt":"2023-11-14T22:13:20.000Z","modifiedAt":"2023-11-14T22:13:20.000Z","schemaVersion":1}
        ]
        """
        let result = PlaylistFoldersCodec.decode(Data(json.utf8))
        #expect(result == .ok([makeFolder("Kept", id: kept)], droppedRecords: 1))
    }

    @Test func invalidParentFolderIDStringKeepsRecordWithNilParent() {
        let orphan = UUID()
        let emptyParent = UUID()
        let json = """
        [
          {"id":"\(orphan)","name":"Orphan","parentFolderID":"not-a-uuid","createdAt":"2023-11-14T22:13:20.000Z","modifiedAt":"2023-11-14T22:13:20.000Z","schemaVersion":1},
          {"id":"\(emptyParent)","name":"EmptyParent","parentFolderID":"","createdAt":"2023-11-14T22:13:20.000Z","modifiedAt":"2023-11-14T22:13:20.000Z","schemaVersion":1}
        ]
        """
        let result = PlaylistFoldersCodec.decode(Data(json.utf8))
        guard case .ok(let folders, let droppedRecords) = result else {
            Issue.record("expected .ok, got \(result)")
            return
        }
        #expect(folders == [
            makeFolder("Orphan", id: orphan),
            makeFolder("EmptyParent", id: emptyParent),
        ])
        #expect(folders.first?.parentFolderID == nil)
        #expect(droppedRecords == 0)
    }

    @Test func missingSchemaVersionDefaultsToOne() {
        let id = UUID()
        let json = """
        [{"id":"\(id)","name":"Legacy","createdAt":"2023-11-14T22:13:20.000Z","modifiedAt":"2023-11-14T22:13:20.000Z"}]
        """
        let result = PlaylistFoldersCodec.decode(Data(json.utf8))
        guard case .ok(let folders, let droppedRecords) = result else {
            Issue.record("expected .ok, got \(result)")
            return
        }
        #expect(folders == [makeFolder("Legacy", id: id)])
        #expect(folders.first?.schemaVersion == 1)
        #expect(droppedRecords == 0)
    }

    @Test func stringSchemaVersionRecordIsDropped() {
        let kept = UUID()
        let dropped = UUID()
        let json = """
        [
          {"id":"\(kept)","name":"Kept","createdAt":"2023-11-14T22:13:20.000Z","modifiedAt":"2023-11-14T22:13:20.000Z","schemaVersion":1},
          {"id":"\(dropped)","name":"Dropped","createdAt":"2023-11-14T22:13:20.000Z","modifiedAt":"2023-11-14T22:13:20.000Z","schemaVersion":"1"}
        ]
        """
        let result = PlaylistFoldersCodec.decode(Data(json.utf8))
        #expect(result == .ok([makeFolder("Kept", id: kept)], droppedRecords: 1))
    }

    @Test func missingCreatedAtRecordIsDropped() {
        let dropped = UUID()
        let kept = UUID()
        let json = """
        [
          {"id":"\(dropped)","name":"Dropped","modifiedAt":"2023-11-14T22:13:20.000Z","schemaVersion":1},
          {"id":"\(kept)","name":"Kept","createdAt":"2023-11-14T22:13:20.000Z","modifiedAt":"2023-11-14T22:13:20.000Z","schemaVersion":1}
        ]
        """
        let result = PlaylistFoldersCodec.decode(Data(json.utf8))
        #expect(result == .ok([makeFolder("Kept", id: kept)], droppedRecords: 1))
    }

    @Test func missingModifiedAtRecordIsDropped() {
        let dropped = UUID()
        let kept = UUID()
        let json = """
        [
          {"id":"\(dropped)","name":"Dropped","createdAt":"2023-11-14T22:13:20.000Z","schemaVersion":1},
          {"id":"\(kept)","name":"Kept","createdAt":"2023-11-14T22:13:20.000Z","modifiedAt":"2023-11-14T22:13:20.000Z","schemaVersion":1}
        ]
        """
        let result = PlaylistFoldersCodec.decode(Data(json.utf8))
        #expect(result == .ok([makeFolder("Kept", id: kept)], droppedRecords: 1))
    }

    @Test func unparseableCreatedAtRecordIsDropped() {
        let dropped = UUID()
        let kept = UUID()
        let json = """
        [
          {"id":"\(dropped)","name":"Dropped","createdAt":"not-a-date","modifiedAt":"2023-11-14T22:13:20.000Z","schemaVersion":1},
          {"id":"\(kept)","name":"Kept","createdAt":"2023-11-14T22:13:20.000Z","modifiedAt":"2023-11-14T22:13:20.000Z","schemaVersion":1}
        ]
        """
        let result = PlaylistFoldersCodec.decode(Data(json.utf8))
        #expect(result == .ok([makeFolder("Kept", id: kept)], droppedRecords: 1))
    }

    @Test func datesWithoutFractionalSecondsAreTolerated() {
        let id = UUID()
        let json = """
        [{"id":"\(id)","name":"Plain","createdAt":"2023-11-14T22:13:20Z","modifiedAt":"2023-11-14T22:13:20Z","schemaVersion":1}]
        """
        let result = PlaylistFoldersCodec.decode(Data(json.utf8))
        #expect(result == .ok([makeFolder("Plain", id: id)], droppedRecords: 0))
    }

    @Test func subtreeFolderHeight() {
        let alone = makeFolder("Alone")
        #expect(PlaylistFoldersCodec.subtreeFolderHeight(of: alone.id, in: [alone]) == 0)

        let root = makeFolder("Root")
        let child = makeFolder("Child", parent: root.id)
        let oneLevel = [root, child]
        #expect(PlaylistFoldersCodec.subtreeFolderHeight(of: root.id, in: oneLevel) == 1)
        #expect(PlaylistFoldersCodec.subtreeFolderHeight(of: child.id, in: oneLevel) == 0)

        let grandchild = makeFolder("Grandchild", parent: child.id)
        let twoLevels = [root, child, grandchild]
        #expect(PlaylistFoldersCodec.subtreeFolderHeight(of: root.id, in: twoLevels) == 2)
        #expect(PlaylistFoldersCodec.subtreeFolderHeight(of: child.id, in: twoLevels) == 1)
    }

    @Test func isLegalReparentBoundaries() {
        // 清單（level 0）進 L2 資料夾（depth 2）：2+0+0 <= 2，合法。
        #expect(PlaylistFoldersCodec.isLegalReparent(nodeLevel: 0, subtreeHeight: 0, targetDepth: 2))
        // 含子資料夾的資料夾進 L1：1+1+1 > 2，非法。
        #expect(!PlaylistFoldersCodec.isLegalReparent(nodeLevel: 1, subtreeHeight: 1, targetDepth: 1))
        // 無子資料夾的資料夾進 L1：1+1+0 <= 2，合法（成為 L2）。
        #expect(PlaylistFoldersCodec.isLegalReparent(nodeLevel: 1, subtreeHeight: 0, targetDepth: 1))
        // 含子資料夾的資料夾回根層：0+1+1 <= 2，合法。
        #expect(PlaylistFoldersCodec.isLegalReparent(nodeLevel: 1, subtreeHeight: 1, targetDepth: 0))
        // 資料夾進 L2：2+1+0 > 2，非法（L2 只能放清單，I1）。
        #expect(!PlaylistFoldersCodec.isLegalReparent(nodeLevel: 1, subtreeHeight: 0, targetDepth: 2))
    }

    @Test func depthOfFolderChain() {
        let root = makeFolder("Root")
        let child = makeFolder("Child", parent: root.id)
        let folders = [root, child]
        #expect(PlaylistFoldersCodec.depth(of: root.id, in: folders) == 1)
        #expect(PlaylistFoldersCodec.depth(of: child.id, in: folders) == 2)
        #expect(PlaylistFoldersCodec.depth(of: UUID(), in: folders) == nil)
    }

    @Test func wouldCreateCycleCases() {
        let root = makeFolder("Root")
        let child = makeFolder("Child", parent: root.id)
        let grandchild = makeFolder("Grandchild", parent: child.id)
        let unrelated = makeFolder("Unrelated")
        let folders = [root, child, grandchild, unrelated]

        // 搬進自己。
        #expect(PlaylistFoldersCodec.wouldCreateCycle(moving: child.id, to: child.id, in: folders))
        // 搬進自己的子孫。
        #expect(PlaylistFoldersCodec.wouldCreateCycle(moving: root.id, to: grandchild.id, in: folders))
        #expect(PlaylistFoldersCodec.wouldCreateCycle(moving: root.id, to: child.id, in: folders))
        // 搬到根層合法。
        #expect(!PlaylistFoldersCodec.wouldCreateCycle(moving: child.id, to: nil, in: folders))
        // 搬到無關資料夾合法。
        #expect(!PlaylistFoldersCodec.wouldCreateCycle(moving: child.id, to: unrelated.id, in: folders))
        // 子節點搬到祖先合法（不在自己子孫內）。
        #expect(!PlaylistFoldersCodec.wouldCreateCycle(moving: grandchild.id, to: root.id, in: folders))
    }

    @Test func cycleDoesNotLoopForever() {
        let aID = UUID()
        let bID = UUID()
        let a = makeFolder("A", id: aID, parent: bID)
        let b = makeFolder("B", id: bID, parent: aID)
        let folders = [a, b]

        #expect(PlaylistFoldersCodec.wouldCreateCycle(moving: aID, to: bID, in: folders))
        #expect(PlaylistFoldersCodec.depth(of: aID, in: folders) == nil)
        #expect(PlaylistFoldersCodec.depth(of: bID, in: folders) == nil)
        // 造訪集合擋下重訪：A 的子孫只數到 B 一層，不會無限迴圈。
        #expect(PlaylistFoldersCodec.subtreeFolderHeight(of: aID, in: folders) == 1)

        // 自我父參照同樣有界。
        let selfID = UUID()
        let selfish = makeFolder("Self", id: selfID, parent: selfID)
        #expect(PlaylistFoldersCodec.wouldCreateCycle(moving: selfID, to: selfID, in: [selfish]))
        #expect(PlaylistFoldersCodec.depth(of: selfID, in: [selfish]) == nil)
    }

    @Test func depthBeyondTraversalBoundIsNil() {
        var folders: [PlaylistFolder] = []
        var parent: UUID? = nil
        var deepest = UUID()
        for index in 0..<5 {
            let folder = makeFolder("L\(index)", parent: parent)
            folders.append(folder)
            parent = folder.id
            deepest = folder.id
        }
        // 第 5 層資料夾深度為 5，超過走訪界限 3 → nil。
        #expect(PlaylistFoldersCodec.depth(of: deepest, in: folders) == nil)
    }
}
