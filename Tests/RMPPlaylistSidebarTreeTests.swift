// SPDX-License-Identifier: GPL-3.0-or-later
// Standalone: rmp is an executable, not a dependency of MidiPlayerAppTests,
// and Package.swift has no rmp test target. After a debug build, run from
// the repo root (same recipe as Tests/RMPTrackRoutingTests.swift):
// dir=$(mktemp -d)
// swiftc -parse-as-library -I .build/debug -I Sources/CRMPConsole .build/debug/RMPWire.o \
//   -emit-library -emit-module -module-name rmp -enable-testing Sources/rmp/*.swift -o "$dir/librmp.dylib"
// swiftc -parse-as-library -I .build/debug -I Sources/CRMPConsole -I "$dir" -L "$dir" -lrmp \
//   Tests/RMPPlaylistSidebarTreeTests.swift -o "$dir/check" && "$dir/check"
import Foundation

@testable import rmp

@main
struct RMPPlaylistSidebarTreeTests {
    // Rows mirror the Control JSON shapes: playlist list summaries carry
    // id/name/count/parentFolderID (NSNull at the root), and playlist
    // folder list rows carry id/name/parentFolderID in "folders".
    static func playlist(_ id: String, _ name: String, count: Int = 0, parent: Any? = nil) -> Row {
        var row: Row = ["id": id, "name": name, "count": count]
        if let parent { row["parentFolderID"] = parent }
        return row
    }

    static func folder(_ id: String, _ name: String, parent: Any? = nil) -> Row {
        var row: Row = ["id": id, "name": name]
        if let parent { row["parentFolderID"] = parent }
        return row
    }

    static func main() {
        // MARK: Root playlists only (no folders)

        let rootOnly = PlaylistSidebarTree.build(
            playlists: [
                playlist("pl1", "甲", count: 3, parent: NSNull()),
                playlist("pl2", "乙"),
                ["id": "pl3", "title": "僅標題", "count": 5] as Row,
                ["id": "pl4"] as Row,
            ],
            folders: [],
            collapsedFolderIDs: [])
        precondition(
            rootOnly == [
                .playlist(id: "pl1", name: "甲", trackCount: 3, depth: 0),
                .playlist(id: "pl2", name: "乙", trackCount: 0, depth: 0),
                .playlist(id: "pl3", name: "僅標題", trackCount: 5, depth: 0),
                .playlist(id: "pl4", name: "(未命名)", trackCount: 0, depth: 0),
            ], "root playlists keep order, name fallbacks apply")

        // MARK: Folder expanded by default, collapsed on request

        let folderRows = [folder("f1", "搖滾")]
        let grouped: [Row] = [
            playlist("root1", "根層", count: 1, parent: NSNull()),
            playlist("in1", "甲", count: 2, parent: "f1"),
            playlist("in2", "乙", count: 4, parent: "f1"),
        ]
        let expanded = PlaylistSidebarTree.build(
            playlists: grouped, folders: folderRows, collapsedFolderIDs: [])
        precondition(
            expanded == [
                .folder(id: "f1", name: "搖滾", depth: 0, playlistCount: 2, isCollapsed: false),
                .playlist(id: "in1", name: "甲", trackCount: 2, depth: 1),
                .playlist(id: "in2", name: "乙", trackCount: 4, depth: 1),
                .playlist(id: "root1", name: "根層", trackCount: 1, depth: 0),
            ], "expanded folder groups its playlists ahead of root playlists")

        // Collapsed: only the folder row (with its playlist count) shows,
        // and the root playlist after it is not hidden.
        let collapsed = PlaylistSidebarTree.build(
            playlists: grouped, folders: folderRows, collapsedFolderIDs: ["f1"])
        precondition(
            collapsed == [
                .folder(id: "f1", name: "搖滾", depth: 0, playlistCount: 2, isCollapsed: true),
                .playlist(id: "root1", name: "根層", trackCount: 1, depth: 0),
            ], "collapsed folder hides its playlists but keeps the count")

        // MARK: Dangling parentFolderID stays at the root

        let dangling = PlaylistSidebarTree.build(
            playlists: [
                playlist("orphan", "懸空", count: 1, parent: "no-such-folder"),
                playlist("inside", "內含", count: 1, parent: "f1"),
            ],
            folders: [folder("f1", "搖滾", parent: "no-such-folder")],
            collapsedFolderIDs: [])
        precondition(
            dangling == [
                .folder(id: "f1", name: "搖滾", depth: 0, playlistCount: 1, isCollapsed: false),
                .playlist(id: "inside", name: "內含", trackCount: 1, depth: 1),
                .playlist(id: "orphan", name: "懸空", trackCount: 1, depth: 0),
            ], "dangling playlist and folder parents fall back to the root")

        // MARK: Nested folders and subtree playlist counts

        let nestedFolders = [
            folder("f1", "外層"),
            folder("f2", "內層", parent: "f1"),
        ]
        let nestedPlaylists: [Row] = [
            playlist("deep1", "深一", parent: "f2"),
            playlist("direct", "直屬", parent: "f1"),
            playlist("deep2", "深二", parent: "f2"),
            playlist("root1", "根層", parent: NSNull()),
        ]
        let nested = PlaylistSidebarTree.build(
            playlists: nestedPlaylists, folders: nestedFolders, collapsedFolderIDs: [])
        precondition(
            nested == [
                .folder(id: "f1", name: "外層", depth: 0, playlistCount: 3, isCollapsed: false),
                .folder(id: "f2", name: "內層", depth: 1, playlistCount: 2, isCollapsed: false),
                .playlist(id: "deep1", name: "深一", trackCount: 0, depth: 2),
                .playlist(id: "deep2", name: "深二", trackCount: 0, depth: 2),
                .playlist(id: "direct", name: "直屬", trackCount: 0, depth: 1),
                .playlist(id: "root1", name: "根層", trackCount: 0, depth: 0),
            ], "subfolder nests inside its folder; counts cover the subtree")

        // Collapsing the outer folder hides the inner folder and every
        // playlist under it, while its subtree count stays visible.
        let nestedCollapsed = PlaylistSidebarTree.build(
            playlists: nestedPlaylists, folders: nestedFolders, collapsedFolderIDs: ["f1"])
        precondition(
            nestedCollapsed == [
                .folder(id: "f1", name: "外層", depth: 0, playlistCount: 3, isCollapsed: true),
                .playlist(id: "root1", name: "根層", trackCount: 0, depth: 0),
            ], "collapsed outer folder hides the whole subtree")

        // MARK: Empty inputs

        precondition(
            PlaylistSidebarTree.build(playlists: [], folders: [], collapsedFolderIDs: [])
                == [], "no playlists and no folders")
        precondition(
            PlaylistSidebarTree.build(
                playlists: [], folders: [folder("f0", "空資料夾")], collapsedFolderIDs: [])
                == [
                    .folder(
                        id: "f0", name: "空資料夾", depth: 0, playlistCount: 0,
                        isCollapsed: false)
                ], "empty folder still shows with a zero count")
        // Rows without an id are skipped, as the flat sidebar did before.
        let noIDs = PlaylistSidebarTree.build(
            playlists: [["id": "", "name": "無ID"] as Row, playlist("pl1", "甲")],
            folders: [["id": "", "name": "無ID資料夾"] as Row],
            collapsedFolderIDs: [])
        precondition(
            noIDs == [.playlist(id: "pl1", name: "甲", trackCount: 0, depth: 0)],
            "id-less rows are skipped")

        print("RMPPlaylistSidebarTreeTests: OK")
    }
}
