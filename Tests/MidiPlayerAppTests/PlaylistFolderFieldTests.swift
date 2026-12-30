// SPDX-License-Identifier: GPL-3.0-or-later
// T1a: PlaylistDocument / PlaylistSummary parentFolderID (schemaVersion 維持 1)。

import Foundation
import Testing

@testable import MidiPlayerAppKit

@Suite struct PlaylistFolderFieldTests {
    private var docID: UUID { UUID(uuidString: "11111111-1111-1111-1111-111111111111")! }
    private var folderID: UUID { UUID(uuidString: "22222222-2222-2222-2222-222222222222")! }

    private func legacyJSON() -> Data {
        Data("""
        {
          "schemaVersion": 1,
          "id": "11111111-1111-1111-1111-111111111111",
          "name": "舊清單",
          "createdAt": "2024-01-01T00:00:00Z",
          "modifiedAt": "2024-01-02T00:00:00Z",
          "items": []
        }
        """.utf8)
    }

    @Test func legacyJSONWithoutParentFolderIDDecodesAsNil() throws {
        let doc = try JSONDecoder().decode(PlaylistDocument.self, from: legacyJSON())
        #expect(doc.parentFolderID == nil)
        #expect(doc.schemaVersion == 1)
        #expect(doc.id == docID)
        #expect(doc.name == "舊清單")
    }

    @Test func jsonWithParentFolderIDDecodesValue() throws {
        let json = """
        {
          "schemaVersion": 1,
          "id": "11111111-1111-1111-1111-111111111111",
          "name": "有資料夾的清單",
          "createdAt": "2024-01-01T00:00:00Z",
          "modifiedAt": "2024-01-02T00:00:00Z",
          "items": [],
          "parentFolderID": "22222222-2222-2222-2222-222222222222"
        }
        """
        let doc = try JSONDecoder().decode(PlaylistDocument.self, from: Data(json.utf8))
        #expect(doc.parentFolderID == folderID)
    }

    @Test func encodeDecodeRoundTripKeepsParentFolderID() throws {
        let fixed = Date(timeIntervalSince1970: 1_704_067_200)
        let original = PlaylistDocument(
            id: docID, name: "測試清單", createdAt: fixed, modifiedAt: fixed,
            items: [], parentFolderID: folderID)
        let data = try JSONEncoder().encode(original)
        let decoded = try JSONDecoder().decode(PlaylistDocument.self, from: data)
        #expect(decoded == original)
        #expect(decoded.parentFolderID == folderID)
    }

    @Test func nilParentFolderIDIsNotEncoded() throws {
        let doc = PlaylistDocument(id: docID, name: "根層清單")
        let data = try JSONEncoder().encode(doc)
        let json = try #require(String(data: data, encoding: .utf8))
        #expect(!json.contains("parentFolderID"))
        let decoded = try JSONDecoder().decode(PlaylistDocument.self, from: data)
        #expect(decoded.parentFolderID == nil)
    }

    @Test func existingFieldsDecodeUnchangedWhenMissing() throws {
        let doc = try JSONDecoder().decode(PlaylistDocument.self, from: legacyJSON())
        #expect(doc.shortTrackSkip == nil)
        #expect(doc.items.isEmpty)
        #expect(doc.createdAt == Date(timeIntervalSince1970: 1_704_067_200))
        #expect(doc.modifiedAt == Date(timeIntervalSince1970: 1_704_153_600))
    }

    @Test func invalidParentFolderIDStringDecodesDocumentAsNil() throws {
        let json = """
        {
          "schemaVersion": 1,
          "id": "11111111-1111-1111-1111-111111111111",
          "name": "壞掉的父資料夾",
          "createdAt": "2024-01-01T00:00:00Z",
          "modifiedAt": "2024-01-02T00:00:00Z",
          "items": [],
          "parentFolderID": "not-a-uuid"
        }
        """
        let doc = try JSONDecoder().decode(PlaylistDocument.self, from: Data(json.utf8))
        #expect(doc.parentFolderID == nil)
        #expect(doc.id == docID)
        #expect(doc.name == "壞掉的父資料夾")
    }

    @Test func summaryParentFolderIDDefaultsToNilAndKeepsValue() {
        let fixed = Date(timeIntervalSince1970: 1_704_067_200)
        let root = PlaylistSummary(id: docID, name: "根層", count: 0, modifiedAt: fixed)
        #expect(root.parentFolderID == nil)
        let nested = PlaylistSummary(
            id: docID, name: "巢狀", count: 3, modifiedAt: fixed,
            parentFolderID: folderID)
        #expect(nested.parentFolderID == folderID)
    }
}
