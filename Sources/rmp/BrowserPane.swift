// SPDX-License-Identifier: GPL-3.0-or-later
// Left navigation + track table + queue pane for the btop-style TUI.
// Read-only browsing: this file never edits the saved library or saved
// playlists. It only opens them and plays / queues tracks by safe ID.
// Playing a playlist or folder (or a track from one) replaces the queue, so it goes
// through Session.confirm (the dirty-queue "--yes" gate on the server side
// stays in force); plain library play goes through "play --id".
import Foundation

/// Pure assembly of the playlist section of the nav sidebar from the
/// `playlist list` rows and the `playlist folder list` rows.
///
/// Ordering within each container is subfolders first (folder-list
/// order), then the playlists filed directly in that container
/// (playlist-list order) — the two Control calls carry no shared
/// interleaving order, so that grouping is the TUI's stable choice.
/// Folders nest (a folder may hold a subfolder, whose own playlists
/// sit one level deeper; valid data tops out at that second level),
/// default to expanded, and report playlistCount as the total number
/// of playlists in their subtree — the same scope `playlist folder
/// play` plays. A playlist whose parentFolderID names no known folder
/// stays at the root rather than disappearing, and a folder in the
/// same situation (or locked in a parent cycle) is likewise promoted
/// to the root so nothing is ever hidden.
enum PlaylistSidebarTree {
    enum Item: Equatable {
        case folder(id: String, name: String, depth: Int, playlistCount: Int, isCollapsed: Bool)
        case playlist(id: String, name: String, trackCount: Int, depth: Int)
    }

    static func build(
        playlists: [Row], folders: [Row], collapsedFolderIDs: Set<String>
    ) -> [Item] {
        struct PlaylistRec {
            let id: String
            let name: String
            let trackCount: Int
            let parentID: String?
        }
        struct FolderRec {
            let id: String
            let name: String
            let parentID: String?
        }

        func nonEmpty(_ raw: String) -> String? {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }

        var playlistRecs: [PlaylistRec] = []
        for row in playlists {
            guard let id = nonEmpty(str(row, "id")) else { continue }
            var name = str(row, "name")
            if name.isEmpty { name = str(row, "title") }
            if name.isEmpty { name = "(未命名)" }
            playlistRecs.append(
                PlaylistRec(
                    id: id, name: name, trackCount: Int(num(row, "count")),
                    parentID: nonEmpty(str(row, "parentFolderID"))))
        }

        var folderRecs: [FolderRec] = []
        var seenFolderIDs = Set<String>()
        for row in folders {
            guard let id = nonEmpty(str(row, "id")), seenFolderIDs.insert(id).inserted
            else { continue }
            let rawName = str(row, "name")
            folderRecs.append(
                FolderRec(
                    id: id, name: rawName.isEmpty ? "(未命名資料夾)" : rawName,
                    parentID: nonEmpty(str(row, "parentFolderID"))))
        }
        let folderIDs = Set(folderRecs.map(\.id))

        var childFolders: [String: [FolderRec]] = [:]
        var rootFolders: [FolderRec] = []
        for folder in folderRecs {
            if let parentID = folder.parentID, parentID != folder.id,
                folderIDs.contains(parentID)
            {
                childFolders[parentID, default: []].append(folder)
            } else {
                rootFolders.append(folder)
            }
        }

        var playlistsByFolder: [String: [PlaylistRec]] = [:]
        var rootPlaylists: [PlaylistRec] = []
        for playlist in playlistRecs {
            if let parentID = playlist.parentID, folderIDs.contains(parentID) {
                playlistsByFolder[parentID, default: []].append(playlist)
            } else {
                rootPlaylists.append(playlist)
            }
        }

        func subtreePlaylistCount(of folderID: String) -> Int {
            var seen: Set<String> = [folderID]
            var stack = [folderID]
            var total = 0
            while let current = stack.popLast() {
                total += playlistsByFolder[current]?.count ?? 0
                for child in childFolders[current] ?? []
                where seen.insert(child.id).inserted {
                    stack.append(child.id)
                }
            }
            return total
        }

        // Folders reachable from a root folder (ignoring collapse) are
        // emitted there; anything left over sits in a parent cycle and
        // is promoted below so its playlists are not lost.
        var reachableFromRoot = Set<String>()
        var reachableStack = rootFolders.map(\.id)
        while let current = reachableStack.popLast() {
            guard reachableFromRoot.insert(current).inserted else { continue }
            reachableStack.append(contentsOf: (childFolders[current] ?? []).map(\.id))
        }

        var items: [Item] = []
        var emitted = Set<String>()
        func emitPlaylists(_ recs: [PlaylistRec], depth: Int) {
            for rec in recs {
                items.append(
                    .playlist(
                        id: rec.id, name: rec.name, trackCount: rec.trackCount, depth: depth))
            }
        }
        func emitFolder(_ folder: FolderRec, depth: Int) {
            guard emitted.insert(folder.id).inserted else { return }
            let collapsed = collapsedFolderIDs.contains(folder.id)
            items.append(
                .folder(
                    id: folder.id, name: folder.name, depth: depth,
                    playlistCount: subtreePlaylistCount(of: folder.id),
                    isCollapsed: collapsed))
            guard !collapsed else { return }
            for child in childFolders[folder.id] ?? [] {
                emitFolder(child, depth: depth + 1)
            }
            emitPlaylists(playlistsByFolder[folder.id] ?? [], depth: depth + 1)
        }

        for folder in rootFolders { emitFolder(folder, depth: 0) }
        for folder in folderRecs where !reachableFromRoot.contains(folder.id) {
            emitFolder(folder, depth: 0)
        }
        emitPlaylists(rootPlaylists, depth: 0)
        return items
    }
}

/// Extra state owned by the browser pane; Session carries one instance
/// (`var browser = BrowserState()`).
struct BrowserState {
    var counts: [String: Int] = [:]
    var filter: (category: String, query: String, rows: [Row])?
    var librarySelectedID: String?
    var playlistSelectedID: String?
    var playlistFolderRows: [Row] = []
    /// Folders the user collapsed in this session (absent = expanded).
    var collapsedPlaylistFolderIDs: Set<String> = []
    var queueSelectedID: String?
    var navSelectedKey = ""
    var navScroll = 0
    var trackScroll = 0
    var queueScroll = 0
    var navVisible = 10
    var trackVisible = 10
    var queueVisible = 10
    var queuePosition = ""
    var queueDuration = ""
    var lastClickAt: Date = .distantPast
    var lastClickRow = -1
    var lastClickContext = ""
}

@MainActor
extension Session {

    // MARK: - Nav model

    private struct NavItem {
        enum Kind {
            case nowPlaying
            case allTracks
            case category(String)  // raw synth category ("mt32", "gm", ...)
            case playlist(id: String, name: String)
            case folder(id: String, name: String, isCollapsed: Bool)
            case header  // section label, never selectable
        }
        var kind: Kind
        var title: String
        var count: Int? = nil
        /// Sidebar indent level (0 = flush); folder children sit deeper.
        var depth = 0
        var isHeader: Bool {
            if case .header = kind { return true }
            return false
        }
        var key: String {
            switch kind {
            case .nowPlaying: return "now"
            case .allTracks: return "all"
            case .category(let raw): return "cat:\(raw)"
            case .playlist(let id, _): return "pl:\(id)"
            case .folder(let id, _, _): return "fld:\(id)"
            case .header: return "hdr:\(title)"
            }
        }
    }

    /// Fixed synth order (mirrors SynthCategory.primaryCategories + 未辨識).
    private static var browseCategoryRaws: [String] {
        ["mt32", "gs", "xg", "gm2", "gm", "play5", "unidentified"]
    }

    private func browseCategoryDisplay(_ raw: String) -> String {
        TrackRouting.categoryDisplay(raw)
    }

    private func browseCategoryCounts() -> [String: Int] {
        var counts: [String: Int] = [:]
        for row in libraryRows {
            let raw = str(row, "category").lowercased()
            let normalized = raw == "gm1" ? "gm" : raw
            counts[normalized, default: 0] += 1
        }
        return counts
    }

    private func browseNavItems() -> [NavItem] {
        var items: [NavItem] = [
            NavItem(kind: .nowPlaying, title: "正在播放", count: queueRows.count),
            NavItem(kind: .allTracks, title: "全部曲目", count: libraryRows.count),
            NavItem(kind: .header, title: "合成器"),
        ]
        let counts = browser.counts
        for raw in Self.browseCategoryRaws {
            items.append(
                NavItem(
                    kind: .category(raw),
                    title: browseCategoryDisplay(raw),
                    count: counts[raw, default: 0]))
        }
        items.append(NavItem(kind: .header, title: "播放清單"))
        let tree = PlaylistSidebarTree.build(
            playlists: playlistRows, folders: browser.playlistFolderRows,
            collapsedFolderIDs: browser.collapsedPlaylistFolderIDs)
        if tree.isEmpty {
            items.append(NavItem(kind: .header, title: "(無播放清單)"))
        } else {
            for item in tree {
                switch item {
                case .folder(let id, let name, let depth, let playlistCount, let isCollapsed):
                    items.append(
                        NavItem(
                            kind: .folder(id: id, name: name, isCollapsed: isCollapsed),
                            title: name, count: playlistCount, depth: depth))
                case .playlist(let id, let name, let trackCount, let depth):
                    items.append(
                        NavItem(
                            kind: .playlist(id: id, name: name),
                            title: name, count: trackCount, depth: depth))
                }
            }
        }
        return items
    }

    private func browseActiveNavKey() -> String {
        switch screen {
        case .monitor: return "now"
        case .library: return category.isEmpty ? "all" : "cat:\(category.lowercased())"
        case .playlist:
            if let id = openPlaylistID, !id.isEmpty { return "pl:\(id)" }
            return "all"
        }
    }

    private func browseSelectNav(_ index: Int, in items: [NavItem]) {
        guard !items.isEmpty else {
            navIndex = 0
            return
        }
        var i = min(max(index, 0), items.count - 1)
        if items[i].isHeader {
            // Nearest selectable neighbour, forward first.
            var j = i
            while j < items.count, items[j].isHeader { j += 1 }
            if j < items.count {
                i = j
            } else {
                while i >= 0, items[i].isHeader { i -= 1 }
                if i < 0 { i = 0 }
            }
        }
        navIndex = i
        browser.navSelectedKey = items[i].key
    }

    // MARK: - Loading

    /// Loads all playlists + the whole library (paged, 1000/page) and
    /// reloads the open playlist if any. Selections are preserved by ID.
    func loadBrowser() async {
        catalogRefreshPending = false
        defer { lastCatalogRefresh = .now }
        var prevNavKey =
            browser.navSelectedKey.isEmpty
            ? browseNavItems().indices.contains(navIndex) ? browseNavItems()[navIndex].key : ""
            : browser.navSelectedKey
        let prevTrackID = browseCurrentTrackID()
        let prevQueueID = browseQueueSelectedID()

        // Library: every page, so category/search filtering stays local.
        var all: [Row] = []
        var offset = 0
        let pageSize = 1000
        do {
            while true {
                let value = try await RMP.call(
                    ["library", "list", "--limit", "\(pageSize)", "--offset", "\(offset)"])
                guard let dict = value as? Row else { break }
                let entries = dict["entries"] as? [Row] ?? []
                all.append(contentsOf: entries)
                if entries.isEmpty { break }
                offset += entries.count
                let total = Int(num(dict, "count"))
                if entries.count < pageSize { break }
                if total > 0 && offset >= total { break }
            }
            libraryRows = all
            browser.counts = browseCategoryCounts()
            browser.filter = nil
        } catch {
            setMessage("曲庫載入失敗：\(error.localizedDescription)", error: true)
        }

        do {
            let value = try await RMP.call(["playlist", "list"])
            if let dict = value as? Row {
                playlistRows = dict["playlists"] as? [Row] ?? []
                // Keep open playlist's display name in sync when present.
                if let pid = openPlaylistID,
                    let row = playlistRows.first(where: { str($0, "id") == pid })
                {
                    let name = str(row, "name")
                    if !name.isEmpty { openPlaylistName = name }
                } else if openPlaylistID != nil {
                    openPlaylistID = nil
                    openPlaylistName = ""
                    playlistItemRows = []
                    if screen == .playlist {
                        screen = .library
                        category = ""
                        prevNavKey = "all"
                    }
                }
            }
        } catch {
            setMessage("播放清單載入失敗：\(error.localizedDescription)", error: true)
        }

        do {
            let value = try await RMP.call(["playlist", "folder", "list"])
            if let dict = value as? Row {
                browser.playlistFolderRows = dict["folders"] as? [Row] ?? []
            }
        } catch {
            // Without the folder rows every playlist falls back to the
            // root level in the sidebar; nothing is hidden.
            browser.playlistFolderRows = []
            setMessage("播放清單資料夾載入失敗：\(error.localizedDescription)", error: true)
        }

        if screen == .playlist, openPlaylistID != nil {
            await browseLoadOpenPlaylist()
        }

        // Restore selections by ID, falling back to the clamped index.
        let items = browseNavItems()
        if !prevNavKey.isEmpty, let i = items.firstIndex(where: { $0.key == prevNavKey }) {
            browseSelectNav(i, in: items)
        } else {
            browseSelectNav(navIndex, in: items)
        }
        browseRestoreTrackSelection(id: prevTrackID)
        if let prevQueueID, !prevQueueID.isEmpty,
            let i = queueRows.firstIndex(where: { str($0, "id") == prevQueueID })
        {
            queueIndex = i
        } else {
            queueIndex = queueRows.isEmpty ? 0 : min(max(queueIndex, 0), queueRows.count - 1)
        }
        browser.queueSelectedID = browseQueueSelectedID()
    }

    private func browseLoadOpenPlaylist() async {
        guard let pid = openPlaylistID, !pid.isEmpty else { return }
        do {
            let value = try await RMP.call(["playlist", "show", pid])
            guard let dict = value as? Row else { return }
            let name = str(dict, "name")
            if !name.isEmpty { openPlaylistName = name }
            playlistItemRows = dict["items"] as? [Row] ?? []
        } catch {
            setMessage("播放清單載入失敗：\(error.localizedDescription)", error: true)
        }
    }

    // MARK: - Row sets

    /// Library rows after the current category + live search filter.
    private func browseFilteredLibrary() -> [Row] {
        if category.isEmpty && libraryQuery.isEmpty { return libraryRows }
        if let cached = browser.filter, cached.category == category, cached.query == libraryQuery {
            return cached.rows
        }
        let cat = category.lowercased()
        let query = libraryQuery.trimmingCharacters(in: .whitespaces)
        let tokens = query.lowercased().split(separator: " ").map(String.init)
        let matches = libraryRows.filter { row in
            if !cat.isEmpty {
                let raw = str(row, "category").lowercased()
                let normalized = raw == "gm1" ? "gm" : raw
                if normalized != cat { return false }
            }
            if !tokens.isEmpty {
                let haystack = [
                    str(row, "title"), str(row, "path"), str(row, "folder"),
                    str(row, "category"), str(row, "format"), str(row, "container"),
                ].joined(separator: " ").lowercased()
                if tokens.contains(where: { !haystack.contains($0) }) { return false }
            }
            return true
        }
        browser.filter = (category, libraryQuery, matches)
        return matches
    }

    /// Rows shown in the centre table for the current screen (nil = monitor).
    private func browseTrackRows() -> [Row] {
        switch screen {
        case .monitor: return []
        case .library: return browseFilteredLibrary()
        case .playlist: return playlistItemRows
        }
    }

    var selectedLibraryTrack: Row? {
        guard screen == .library else { return nil }
        let rows = browseFilteredLibrary()
        return rows.indices.contains(trackIndex) ? rows[trackIndex] : nil
    }

    var selectedPlaylist: (id: String, name: String)? {
        if screen == .playlist, let id = openPlaylistID { return (id, openPlaylistName) }
        let items = browseNavItems()
        guard focus == .nav, items.indices.contains(navIndex),
            case .playlist(let id, let name) = items[navIndex].kind
        else { return nil }
        return (id, name)
    }

    private func browseCurrentTrackID() -> String? {
        let rows = browseTrackRows()
        guard rows.indices.contains(trackIndex) else {
            return screen == .playlist ? browser.playlistSelectedID : browser.librarySelectedID
        }
        let id = str(rows[trackIndex], "id")
        return id.isEmpty ? nil : id
    }

    private func browseRestoreTrackSelection(id: String?) {
        let rows = browseTrackRows()
        if let id, !id.isEmpty, let i = rows.firstIndex(where: { str($0, "id") == id }) {
            trackIndex = i
        } else {
            trackIndex = rows.isEmpty ? 0 : min(max(trackIndex, 0), rows.count - 1)
        }
        browseSyncTrackID()
    }

    private func browseSyncTrackID() {
        guard let id = browseCurrentTrackID() else { return }
        if screen == .playlist {
            browser.playlistSelectedID = id
        } else if screen == .library {
            browser.librarySelectedID = id
        }
    }

    private func browseQueueSelectedID() -> String? {
        guard queueRows.indices.contains(queueIndex) else { return browser.queueSelectedID }
        let id = str(queueRows[queueIndex], "id")
        return id.isEmpty ? nil : id
    }

    private func browseSyncQueueID() {
        if let id = browseQueueSelectedID() { browser.queueSelectedID = id }
    }

    /// Live local search filter (no IPC). Called by Main's `/` prompt.
    func searchLibrary(_ query: String) {
        let beforeID = screen == .playlist ? nil : browseCurrentTrackID()
        libraryQuery = query.trimmingCharacters(in: .whitespaces)
        if screen != .playlist {
            screen = .library
            openPlaylistID = nil
            playlistItemRows = []
        }
        browseRestoreTrackSelection(id: beforeID)
    }

    // MARK: - Drawing (all receive the INNER box)

    /// Scroll offset clamped so `selected` stays visible; also keeps the
    /// window from trailing past the end of the list.
    private func browseScroll(selected: Int, total: Int, visible: Int, stored: Int) -> Int {
        guard visible > 0, total > 0 else { return 0 }
        var offset = stored
        if selected < offset { offset = selected }
        if selected >= offset + visible { offset = selected - visible + 1 }
        return min(max(offset, 0), max(total - visible, 0))
    }

    func drawNav(_ box: Box) {
        guard box.w > 0, box.h > 0 else { return }
        let items = browseNavItems()
        browser.navVisible = box.h
        let playing = flag(status, "isPlaying") || str(status, "state") == "playing"
        let activeKey = browseActiveNavKey()
        let offset = browseScroll(
            selected: navIndex, total: items.count,
            visible: box.h, stored: browser.navScroll)
        browser.navScroll = offset
        for visibleRow in 0..<box.h {
            let i = offset + visibleRow
            guard i < items.count else { break }
            let item = items[i]
            let y = box.y + visibleRow
            if item.isHeader {
                put(box.x, y, item.title, .muted, width: box.w)
                continue
            }
            let isSel = focus == .nav && i == navIndex
            let isActive = item.key == activeKey
            let ink: Ink = isActive ? .accent : .normal
            let marker: String
            if case .nowPlaying = item.kind, playing {
                marker = "> "
            } else if isSel || isActive {
                marker = "› "
            } else {
                marker = "  "
            }
            put(
                box.x, y, marker, isSel ? .normal : ink,
                width: 2, bold: isSel || isActive, inverse: isSel)
            let countText = item.count.map { "\($0)" } ?? ""
            let countWidth = countText.count
            let titleWidth = max(box.w - 2 - countWidth - (countWidth > 0 ? 1 : 0), 0)
            let indent = String(repeating: "  ", count: max(item.depth, 0))
            let titleText: String
            if case .folder(_, _, let isCollapsed) = item.kind {
                titleText = indent + (isCollapsed ? "▸ " : "▾ ") + item.title
            } else {
                titleText = indent + item.title
            }
            put(
                box.x + 2, y, titleText, isSel ? .normal : ink,
                width: titleWidth, bold: isSel || isActive, inverse: isSel)
            if countWidth > 0 {
                put(
                    box.right - countWidth, y, countText, isSel ? .normal : .muted,
                    width: countWidth, inverse: isSel)
            }
        }
    }

    private func browseDurationText(_ row: Row) -> String {
        var seconds = num(row, "durationSeconds")
        if seconds <= 0 { seconds = num(row, "durationSec") }
        return seconds > 0 ? clockText(seconds) : "--:--"
    }

    /// Available playback sources from status (playbackSources, the
    /// same catalog track source returns as sources); used only to
    /// resolve display names for specified sources.
    private var browseSourceCatalog: [Row] {
        status["playbackSources"] as? [Row] ?? []
    }

    private func browseSynthText(_ row: Row, width: Int) -> String {
        TrackRouting.synthColumnText(in: row, sources: browseSourceCatalog, width: width)
    }

    private func browseFormatText(_ row: Row) -> String {
        let format = str(row, "format")
        if !format.isEmpty { return format }
        let container = str(row, "container")
        if !container.isEmpty { return container.uppercased() }
        let path = str(row, "path")
        if let ext = path.split(separator: ".").last, path.contains(".") {
            return String(ext).uppercased()
        }
        return "--"
    }

    private func browseIsPlayingTrack(_ row: Row) -> Bool {
        let id = str(row, "id")
        if !id.isEmpty, id == queueCurrentID { return true }
        // Library ids and queue item ids live in different UUID spaces;
        // fall back to the file path of the loaded song.
        let statusPath = str(status, "path")
        let rowPath = str(row, "path")
        return !statusPath.isEmpty && !rowPath.isEmpty && statusPath == rowPath
    }

    func drawTracks(_ box: Box) {
        guard box.w > 0, box.h > 0, screen != .monitor else { return }
        let rows = browseTrackRows()
        let hasFooter = box.h >= 4
        let listHeight = hasFooter ? box.h - 2 : box.h - 1  // header + rows
        browser.trackVisible = max(listHeight, 0)
        let offset = browseScroll(
            selected: trackIndex, total: rows.count,
            visible: listHeight, stored: browser.trackScroll)
        browser.trackScroll = offset

        // Columns: marker | title | duration | synth | format
        let markerW = 2
        let durW = 8
        let synthW = 9
        let fmtX = box.right - 9
        let synthX = fmtX - synthW - 1
        let durX = synthX - durW - 1
        let titleX = box.x + markerW
        let titleW = max(durX - titleX - 1, 0)
        let fmtW = max(box.right - fmtX, 0)

        put(titleX, box.y, "標題", .muted, width: titleW, bold: true)
        put(durX, box.y, "時長", .muted, width: durW, bold: true)
        put(synthX, box.y, "合成器", .muted, width: synthW, bold: true)
        put(fmtX, box.y, "格式", .muted, width: fmtW, bold: true)

        if rows.isEmpty {
            let text = screen == .playlist ? "（此播放清單沒有曲目）" : "（沒有符合的曲目）"
            put(titleX, box.y + 1, text, .muted, width: max(box.w - markerW, 0))
        } else {
            for visibleRow in 0..<max(listHeight, 0) {
                let i = offset + visibleRow
                guard i < rows.count else { break }
                let row = rows[i]
                let y = box.y + 1 + visibleRow
                let isSel = focus == .monitor && i == trackIndex
                let isPlaying = browseIsPlayingTrack(row)
                let marker = isPlaying ? "> " : (isSel ? "› " : "  ")
                put(
                    box.x, y, marker, isSel ? .normal : (isPlaying ? .green : .normal),
                    width: markerW, bold: isSel || isPlaying, inverse: isSel)
                var title = str(row, "title")
                if title.isEmpty { title = str(row, "name") }
                if title.isEmpty { title = "(未命名)" }
                if flag(row, "missing") { title += " [遺失]" }
                let titleInk: Ink =
                    isSel ? .normal : (isPlaying ? .green : (flag(row, "missing") ? .red : .normal))
                put(titleX, y, title, titleInk, width: titleW, inverse: isSel)
                let dur = browseDurationText(row)
                let durPadded = String(repeating: " ", count: max(durW - dur.count, 0)) + dur
                put(durX, y, durPadded, isSel ? .normal : .muted, width: durW, inverse: isSel)
                put(
                    synthX, y, browseSynthText(row, width: synthW), isSel ? .normal : .normal,
                    width: synthW, inverse: isSel)
                put(
                    fmtX, y, browseFormatText(row), isSel ? .normal : .muted, width: fmtW,
                    inverse: isSel)
            }
        }

        if hasFooter {
            put(
                box.x, box.bottom - 1,
                screen == .playlist
                    ? "共 \(rows.count) 首 · \(openPlaylistName)"
                    : "共 \(rows.count) 首",
                .muted, width: box.w)
        }
    }

    /// Refresh alongside the rows, not on every frame. The server's index is one-based.
    func updateQueueFooter(_ data: Row) {
        browser.queuePosition = "共 \(queueRows.count) 首"
        if let current = data["currentIndex"] as? Int {
            browser.queuePosition += " · 目前播放第 \(current) 首"
        }
        guard let seconds = data["knownDurationSeconds"] as? Double,
            let unknown = data["unknownDurationCount"] as? Int,
            unknown == 0 || unknown < queueRows.count
        else {
            browser.queueDuration = "總時長未知"
            return
        }
        browser.queueDuration = unknown == 0
            ? "總時長 \(clockText(seconds))"
            : "已知 \(clockText(seconds)) · 未知 \(unknown)"
    }

    func drawQueue(_ box: Box) {
        guard box.w > 0, box.h > 0 else { return }
        // Keep at least one selectable row before adding duration, then position.
        let footerRows = box.h >= 5 ? 2 : (box.h >= 3 ? 1 : 0)
        let listHeight = box.h - 1 - footerRows
        browser.queueVisible = listHeight
        let offset = browseScroll(
            selected: queueIndex, total: queueRows.count,
            visible: listHeight, stored: browser.queueScroll)
        browser.queueScroll = offset

        let markerW = 2
        let durW = box.w < 33 ? 5 : 8
        // Synth/source column between title and duration; narrower in
        // the side pane so the title keeps usable width.
        let synthW = box.w >= 38 ? 12 : (box.w >= 32 ? 9 : 7)
        let indexW = max(2, "\(queueRows.count)".count)
        let indexX = box.x + markerW
        let titleX = indexX + indexW + 1
        let durX = box.right - durW
        let synthX = durX - synthW - 1
        let titleW = max(synthX - titleX - 1, 0)

        put(indexX, box.y, "#", .muted, width: indexW, bold: true)
        put(titleX, box.y, "標題", .muted, width: titleW, bold: true)
        put(synthX, box.y, "合成器", .muted, width: synthW, bold: true)
        put(durX, box.y, "時長", .muted, width: durW, bold: true)

        if queueRows.isEmpty && listHeight > 0 {
            put(titleX, box.y + 1, "（佇列是空的）", .muted, width: max(box.w - markerW - indexW - 1, 0))
        } else {
            for visibleRow in 0..<max(listHeight, 0) {
                let i = offset + visibleRow
                guard i < queueRows.count else { break }
                let row = queueRows[i]
                let y = box.y + 1 + visibleRow
                let isSel = focus == .queue && i == queueIndex
                let id = str(row, "id")
                let isPlaying = !id.isEmpty && id == queueCurrentID
                let skipped = flag(row, "isSkippedShort")
                let marker = isPlaying ? "> " : (skipped ? "» " : (isSel ? "› " : "  "))
                put(
                    box.x, y, marker, isSel ? .normal : (isPlaying ? .green : .normal),
                    width: markerW, bold: isSel || isPlaying, inverse: isSel)
                let indexText = "\(i + 1)"
                let indexPadded =
                    String(repeating: " ", count: max(indexW - indexText.count, 0)) + indexText
                put(indexX, y, indexPadded, isSel ? .normal : .muted, width: indexW, inverse: isSel)
                var title = str(row, "title")
                if title.isEmpty { title = str(row, "name") }
                if title.isEmpty { title = "(未命名)" }
                if flag(row, "missing") { title += " [遺失]" }
                let titleInk: Ink =
                    isSel
                    ? .normal
                    : isPlaying
                        ? .green
                        : flag(row, "missing")
                            ? .red
                            : skipped ? .muted : .normal
                put(titleX, y, title, titleInk, width: titleW, inverse: isSel)
                put(
                    synthX, y, browseSynthText(row, width: synthW), isSel ? .normal : .normal,
                    width: synthW, inverse: isSel)
                let dur = browseDurationText(row)
                let durPadded = String(repeating: " ", count: max(durW - dur.count, 0)) + dur
                put(durX, y, durPadded, isSel ? .normal : .muted, width: durW, inverse: isSel)
            }
        }

        if footerRows == 2 {
            put(box.x, box.bottom - 2, browser.queuePosition, .muted, width: box.w)
        }
        if footerRows > 0 {
            put(box.x, box.bottom - 1, browser.queueDuration, .muted, width: box.w)
        }
    }

    // MARK: - Actions

    private func browseOpenPlaylist(id: String, name: String) async {
        openPlaylistID = id
        openPlaylistName = name
        playlistItemRows = []
        screen = .playlist
        trackIndex = 0
        browser.trackScroll = 0
        await browseLoadOpenPlaylist()
        browseRestoreTrackSelection(id: browser.playlistSelectedID)
    }

    private func browseActivateNavItem(_ item: NavItem) async {
        switch item.kind {
        case .nowPlaying:
            showRoll()
        case .allTracks:
            screen = .library
            category = ""
            openPlaylistID = nil
            playlistItemRows = []
            browseRestoreTrackSelection(id: browser.librarySelectedID)
        case .category(let raw):
            screen = .library
            category = raw
            openPlaylistID = nil
            playlistItemRows = []
            browseRestoreTrackSelection(id: browser.librarySelectedID)
        case .playlist(let id, let name):
            await browseOpenPlaylist(id: id, name: name)
        case .folder(let id, _, _):
            if browser.collapsedPlaylistFolderIDs.contains(id) {
                browser.collapsedPlaylistFolderIDs.remove(id)
            } else {
                browser.collapsedPlaylistFolderIDs.insert(id)
            }
        case .header:
            break
        }
    }

    private func browsePlaySelectedTrack() async {
        let rows = browseTrackRows()
        guard rows.indices.contains(trackIndex) else {
            setMessage("沒有選取的曲目")
            return
        }
        let row = rows[trackIndex]
        let id = str(row, "id")
        guard !id.isEmpty else {
            setMessage("沒有選取的曲目", error: true)
            return
        }
        var title = str(row, "title")
        if title.isEmpty { title = str(row, "name") }
        if title.isEmpty { title = id }
        if screen == .playlist, let pid = openPlaylistID, !pid.isEmpty {
            // Replaces the whole queue: explicit confirmation (dirty gate).
            await confirm(
                ["playlist", "play-track", pid, id, "--yes"],
                "播放播放清單中的「\(title)」（會取代目前佇列）")
            await loadQueue()
        } else {
            await execute(["play", "--id", id])
        }
    }

    private func browsePlaySelectedPlaylist() async {
        let items = browseNavItems()
        guard items.indices.contains(navIndex) else { return }
        guard case .playlist(let id, let name) = items[navIndex].kind else { return }
        await confirm(
            ["playlist", "play", id, "--yes"],
            "播放播放清單「\(name)」（會取代目前佇列）")
        await loadQueue()
    }

    private func browsePlaySelectedFolder() async {
        let items = browseNavItems()
        guard items.indices.contains(navIndex),
            case .folder(let id, let name, _) = items[navIndex].kind
        else { return }
        guard let playlistCount = items[navIndex].count, playlistCount > 0 else {
            setMessage("資料夾「\(name)」沒有播放清單")
            return
        }
        await confirm(
            ["playlist", "folder", "play", id, "--yes"],
            "播放資料夾「\(name)」全部歌曲（會取代目前佇列）")
        await loadQueue()
    }

    /// `p`: play the open playlist's selected track, or the nav-selected
    /// playlist/folder. Returns false when neither applies (Main: play/pause).
    private func browsePlaylistKey() async -> Bool {
        if screen == .playlist, browseTrackRows().indices.contains(trackIndex) {
            await browsePlaySelectedTrack()
            return true
        }
        if focus == .nav {
            let items = browseNavItems()
            if items.indices.contains(navIndex) {
                switch items[navIndex].kind {
                case .playlist:
                    await browsePlaySelectedPlaylist()
                    return true
                case .folder:
                    await browsePlaySelectedFolder()
                    return true
                default:
                    break
                }
            }
        }
        return false
    }

    /// `a`: append the selected centre-track to the queue (screen-end).
    private func browseAddSelectedTrack() async -> Bool {
        guard screen != .monitor else { return false }
        let rows = browseTrackRows()
        guard rows.indices.contains(trackIndex) else {
            setMessage("沒有選取的曲目")
            return true
        }
        let id = str(rows[trackIndex], "id")
        guard !id.isEmpty else {
            setMessage("沒有選取的曲目", error: true)
            return true
        }
        if screen == .playlist, let pid = openPlaylistID, !pid.isEmpty {
            await execute(["playlist", "append-to-queue", pid, id])
        } else {
            await execute(["queue", "add", "--track", id])
        }
        await loadQueue()
        return true
    }

    /// `n` while browsing: enqueue the selected track to play next.
    private func browseEnqueueSelectedNext() async -> Bool {
        guard screen != .monitor else { return false }
        let rows = browseTrackRows()
        guard rows.indices.contains(trackIndex) else {
            setMessage("沒有選取的曲目")
            return true
        }
        let id = str(rows[trackIndex], "id")
        guard !id.isEmpty else {
            setMessage("沒有選取的曲目", error: true)
            return true
        }
        let beforeIDs = Set(queueRows.map { str($0, "id") })
        if screen == .playlist, let pid = openPlaylistID, !pid.isEmpty {
            await execute(["playlist", "append-to-queue", pid, id])
        } else {
            await execute(["queue", "add", "--track", id])
        }
        await loadQueue()
        guard let added = queueRows.last(where: { !beforeIDs.contains(str($0, "id")) }),
            !str(added, "id").isEmpty
        else { return true }  // add failed; execute already reported it
        let addedID = str(added, "id")
        if let currentID = queueCurrentID, currentID != addedID,
            let current = queueRows.firstIndex(where: { str($0, "id") == currentID })
        {
            let alreadyNext =
                queueRows.indices.contains(current + 1)
                && str(queueRows[current + 1], "id") == addedID
            if !alreadyNext {
                await execute(["queue", "next", addedID])
                await loadQueue()
            }
        }
        return true
    }

    /// `d`: queue removal only, always confirmed. Never touches the saved
    /// library or saved playlists.
    private func browseRemoveSelectedQueueItem() async -> Bool {
        guard queueRows.indices.contains(queueIndex) else {
            setMessage("佇列是空的")
            return true
        }
        let row = queueRows[queueIndex]
        let id = str(row, "id")
        guard !id.isEmpty else {
            setMessage("沒有選取的項目", error: true)
            return true
        }
        var title = str(row, "title")
        if title.isEmpty { title = str(row, "name") }
        if title.isEmpty { title = id }
        let selectedID = id
        await confirm(["queue", "remove", id, "--yes"], "從佇列移除「\(title)」")
        await loadQueue()
        if let i = queueRows.firstIndex(where: { str($0, "id") == selectedID }) {
            queueIndex = i
        } else {
            queueIndex = queueRows.isEmpty ? 0 : min(queueIndex, queueRows.count - 1)
        }
        browseSyncQueueID()
        return true
    }

    /// `J`/`K`: move the selected queue item one step down/up.
    private func browseReorderQueue(delta: Int) async -> Bool {
        guard queueRows.indices.contains(queueIndex) else { return true }
        let from = queueIndex
        let to = from + delta
        guard queueRows.indices.contains(to) else { return true }
        let selectedID = str(queueRows[from], "id")
        await execute(["queue", "move", selectedID, str(queueRows[to], "id")])
        browseSyncQueueID()
        return true
    }

    /// Selected row for the per-track routing keys: the queue row when
    /// the queue pane has focus, otherwise the centre library/playlist row.
    private func browseRoutingTarget() -> (row: Row, inQueue: Bool)? {
        if focus == .queue {
            guard queueRows.indices.contains(queueIndex) else { return nil }
            return (queueRows[queueIndex], true)
        }
        guard screen != .monitor else { return nil }
        let rows = browseTrackRows()
        guard rows.indices.contains(trackIndex) else { return nil }
        return (rows[trackIndex], false)
    }

    private func browseTrackState(_ args: [String]) async throws -> Row {
        guard let state = try await RMP.call(args) as? Row else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return state
    }

    /// Y: cycle the selected row playback source (auto, then the
    /// available sources reported by track source). Distinct from y,
    /// which opens the global synth panel.
    private func browseCycleSelectedSource() async -> Bool {
        guard focus == .queue || screen != .monitor else { return false }
        guard let (row, inQueue) = browseRoutingTarget() else {
            setMessage("沒有選取的曲目", error: true)
            return true
        }
        let id = str(row, "id")
        guard !id.isEmpty else {
            setMessage("沒有選取的曲目", error: true)
            return true
        }
        do {
            let state = try await browseTrackState(["track", "source", id])
            let sources = state["sources"] as? [Row] ?? browseSourceCatalog
            let available = TrackRouting.availableSourceIDs(in: sources)
            guard !available.isEmpty else {
                setMessage("沒有可用音源", error: true)
                return true
            }
            let argument = TrackRouting.nextSourceArgument(
                available: available, specified: TrackRouting.specifiedSourceID(in: state))
            let response = try await browseTrackState(["track", "source", id, argument])
            let resultID =
                TrackRouting.specifiedSourceID(in: response)
                ?? (argument == "auto" ? nil : argument)
            let resultSources = response["sources"] as? [Row] ?? sources
            if let resultID {
                let name = TrackRouting.sourceName(forID: resultID, in: resultSources)
                setMessage("逐曲音源：♪ \(name)")
            } else {
                setMessage("逐曲音源：自動")
            }
            if inQueue { await loadQueue() } else { await loadBrowser() }
        } catch {
            setMessage("切換逐曲音源失敗：\(error.localizedDescription)", error: true)
        }
        return true
    }

    /// C: cycle the selected row standard (auto, gm, gm2, gs, mt32, xg).
    private func browseCycleSelectedStandard() async -> Bool {
        guard focus == .queue || screen != .monitor else { return false }
        guard let (row, inQueue) = browseRoutingTarget() else {
            setMessage("沒有選取的曲目", error: true)
            return true
        }
        let id = str(row, "id")
        guard !id.isEmpty else {
            setMessage("沒有選取的曲目", error: true)
            return true
        }
        do {
            let state = try await browseTrackState(["track", "standard", id])
            let next = TrackRouting.nextStandardToken(in: state)
            let response = try await browseTrackState(["track", "standard", id, next])
            let result =
                response.isEmpty ? next : TrackRouting.specifiedStandardToken(in: response)
            setMessage("逐曲規格：\(TrackRouting.standardDisplay(result))")
            if inQueue { await loadQueue() } else { await loadBrowser() }
        } catch {
            setMessage("切換逐曲規格失敗：\(error.localizedDescription)", error: true)
        }
        return true
    }

    func showRoll() {
        focusPane(.monitor)
        screen = .monitor
        monitor = .roll
        openPlaylistID = nil
        playlistItemRows = []
    }

    // MARK: - Keyboard

    private enum BrowseAction { case up, down, home, end, pageUp, pageDown, enter, none }

    private func browseAction(_ key: String) -> BrowseAction {
        switch key {
        case "up": return .up
        case "down": return .down
        case "home": return .home
        case "end": return .end
        case "pgup", "pageup": return .pageUp
        case "pgdn", "pagedown": return .pageDown
        case "enter", "return", "\n", "\r": return .enter
        default: return .none
        }
    }

    private func browseMoveNav(delta: Int) {
        let items = browseNavItems()
        guard !items.isEmpty else { return }
        var i = navIndex
        var remaining = abs(delta)
        let step = delta > 0 ? 1 : -1
        while remaining > 0 {
            let next = i + step
            guard items.indices.contains(next) else { break }
            i = next
            if !items[i].isHeader { remaining -= 1 }
        }
        browseSelectNav(i, in: items)
    }

    private func browseJumpNav(toEnd: Bool) {
        let items = browseNavItems()
        guard !items.isEmpty else { return }
        if toEnd {
            if let i = items.lastIndex(where: { !$0.isHeader }) { browseSelectNav(i, in: items) }
        } else if let i = items.firstIndex(where: { !$0.isHeader }) {
            browseSelectNav(i, in: items)
        }
    }

    private func browseMoveTrack(delta: Int) {
        let count = browseTrackRows().count
        guard count > 0 else { return }
        trackIndex = min(max(trackIndex + delta, 0), count - 1)
        browseSyncTrackID()
    }

    private func browseMoveQueue(delta: Int) {
        guard !queueRows.isEmpty else { return }
        queueIndex = min(max(queueIndex + delta, 0), queueRows.count - 1)
        browseSyncQueueID()
    }

    /// Handles keys for focus `.nav`, `.queue`, or `.monitor` while a
    /// browse screen (library / playlist) is shown in the centre.
    /// Returns true when the key was consumed.
    func browseKey(_ key: String) async -> Bool {
        let action = browseAction(key)
        switch focus {
        case .nav:
            switch action {
            case .up:
                browseMoveNav(delta: -1)
                return true
            case .down:
                browseMoveNav(delta: 1)
                return true
            case .home:
                browseJumpNav(toEnd: false)
                return true
            case .end:
                browseJumpNav(toEnd: true)
                return true
            case .pageUp:
                browseMoveNav(delta: -max(browser.navVisible, 1))
                return true
            case .pageDown:
                browseMoveNav(delta: max(browser.navVisible, 1))
                return true
            case .enter:
                let items = browseNavItems()
                guard items.indices.contains(navIndex) else { return true }
                await browseActivateNavItem(items[navIndex])
                return true
            case .none: break
            }
            switch key {
            case "j":
                browseMoveNav(delta: 1)
                return true
            case "k":
                browseMoveNav(delta: -1)
                return true
            case "g":
                browseJumpNav(toEnd: false)
                return true
            case "G":
                browseJumpNav(toEnd: true)
                return true
            case "a": return await browseAddSelectedTrack()
            case "n": return await browseEnqueueSelectedNext()
            case "p": return await browsePlaylistKey()
            case "Y": return await browseCycleSelectedSource()
            case "C": return await browseCycleSelectedStandard()
            case "d":
                setMessage("只能在佇列面板按 d 移除")
                return true
            default: return false
            }

        case .queue:
            switch action {
            case .up:
                browseMoveQueue(delta: -1)
                return true
            case .down:
                browseMoveQueue(delta: 1)
                return true
            case .home:
                if !queueRows.isEmpty {
                    queueIndex = 0
                    browseSyncQueueID()
                }
                return true
            case .end:
                if !queueRows.isEmpty {
                    queueIndex = queueRows.count - 1
                    browseSyncQueueID()
                }
                return true
            case .pageUp:
                browseMoveQueue(delta: -max(browser.queueVisible, 1))
                return true
            case .pageDown:
                browseMoveQueue(delta: max(browser.queueVisible, 1))
                return true
            case .enter:
                guard queueRows.indices.contains(queueIndex) else {
                    setMessage("佇列是空的")
                    return true
                }
                let id = str(queueRows[queueIndex], "id")
                guard !id.isEmpty else { return true }
                await execute(["queue", "play", id])
                return true
            case .none: break
            }
            switch key {
            case "j":
                browseMoveQueue(delta: 1)
                return true
            case "k":
                browseMoveQueue(delta: -1)
                return true
            case "g":
                if !queueRows.isEmpty {
                    queueIndex = 0
                    browseSyncQueueID()
                }
                return true
            case "G":
                if !queueRows.isEmpty {
                    queueIndex = queueRows.count - 1
                    browseSyncQueueID()
                }
                return true
            case "J": return await browseReorderQueue(delta: 1)
            case "K": return await browseReorderQueue(delta: -1)
            case "d": return await browseRemoveSelectedQueueItem()
            case "a":
                setMessage("已在佇列中")
                return true
            case "Y": return await browseCycleSelectedSource()
            case "C": return await browseCycleSelectedStandard()
            default: return false  // n / p fall through to global transport
            }

        case .monitor:
            guard screen != .monitor else { return false }
            switch action {
            case .up:
                browseMoveTrack(delta: -1)
                return true
            case .down:
                browseMoveTrack(delta: 1)
                return true
            case .home:
                browseMoveTrack(delta: -Int.max / 2)
                return true
            case .end:
                browseMoveTrack(delta: Int.max / 2)
                return true
            case .pageUp:
                browseMoveTrack(delta: -max(browser.trackVisible, 1))
                return true
            case .pageDown:
                browseMoveTrack(delta: max(browser.trackVisible, 1))
                return true
            case .enter:
                await browsePlaySelectedTrack()
                return true
            case .none: break
            }
            switch key {
            case "j":
                browseMoveTrack(delta: 1)
                return true
            case "k":
                browseMoveTrack(delta: -1)
                return true
            case "g":
                browseMoveTrack(delta: -Int.max / 2)
                return true
            case "G":
                browseMoveTrack(delta: Int.max / 2)
                return true
            case "a": return await browseAddSelectedTrack()
            case "n": return await browseEnqueueSelectedNext()
            case "p": return await browsePlaylistKey()
            case "Y": return await browseCycleSelectedSource()
            case "C": return await browseCycleSelectedStandard()
            case "d":
                setMessage("只能在佇列面板按 d 移除")
                return true
            default: return false
            }

        case .lcd:
            return false
        }
    }

    // MARK: - Mouse

    private func browseRegisterClick(context: String, row: Int) -> Bool {
        let now = Date()
        let isDouble =
            browser.lastClickContext == context
            && browser.lastClickRow == row
            && now.timeIntervalSince(browser.lastClickAt) < 0.5
        if isDouble {
            browser.lastClickAt = .distantPast
            browser.lastClickRow = -1
            browser.lastClickContext = ""
        } else {
            browser.lastClickAt = now
            browser.lastClickRow = row
            browser.lastClickContext = context
        }
        return isDouble
    }

    /// Click inside the pane's inner box. Focus is already set by Main.
    /// Nav activates on a single click; track / queue rows play on double.
    func browseClick(_ x: Int, _ y: Int, in box: Box) async {
        guard y >= box.y, y < box.bottom, x >= box.x, x < box.right else { return }
        switch focus {
        case .nav:
            let items = browseNavItems()
            let i = browser.navScroll + (y - box.y)
            guard items.indices.contains(i), !items[i].isHeader else { return }
            browseSelectNav(i, in: items)
            _ = browseRegisterClick(context: "nav", row: i)
            await browseActivateNavItem(items[i])

        case .queue:
            let row = y - box.y - 1  // exclude header and both footer lines, even when scrolled
            guard (0..<browser.queueVisible).contains(row) else { return }
            let i = browser.queueScroll + row
            guard queueRows.indices.contains(i) else { return }
            queueIndex = i
            browseSyncQueueID()
            if browseRegisterClick(context: "queue", row: i) {
                let id = str(queueRows[i], "id")
                guard !id.isEmpty else { return }
                await execute(["queue", "play", id])
            }

        case .monitor:
            guard screen != .monitor else { return }
            let i = browser.trackScroll + (y - box.y - 1)  // row 0 is the header
            let rows = browseTrackRows()
            guard i >= 0, rows.indices.contains(i) else { return }
            trackIndex = i
            browseSyncTrackID()
            let context = screen == .playlist ? "tracks-playlist" : "tracks-library"
            if browseRegisterClick(context: context, row: i) {
                await browsePlaySelectedTrack()
            }

        case .lcd:
            return
        }
    }
}
