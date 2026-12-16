// SPDX-License-Identifier: GPL-3.0-or-later
// Apple Music rebuild: main window (macOS 26/27 alignment).
// - Top stays minimal: page title left, 3 round glass buttons + .searchable right.
// - Transport lives in a floating Liquid Glass capsule over the main column.
// - Right side is a permanent plain queue column (no .inspector, no lyrics tab).
// - All track lists support native single/multi-select; export follows selection.

import MidiEngineKit
import SwiftUI
import UniformTypeIdentifiers

/// Sidebar destinations: Now Playing, synth categories, saved playlists.
enum AppleMusicSelection: Hashable {
    case nowPlaying
    case synth(SynthCategory)
    case playlist(UUID)
}

/// A song the search jumped to: shown with a soft highlight in its playlist for a few seconds.
struct HighlightedPlaylistTrack: Equatable {
    let playlistID: UUID
    let itemID: UUID
}

/// What the shared name dialog is for (new list, rename, queue → list).
enum PlaylistNaming {
    case create(items: [PlaylistItem])
    case rename(id: UUID)
    case saveQueue
}

/// Everything that changes the 合成器種類 grouping (drives a coalesced refresh).
private struct SynthCatalogSignature: Equatable {
    var queueIDs: Set<UUID>
    var lists: [PlaylistSummary]
    var libraryRevision: Int
}

/// One export-sheet presentation: the scopes on offer and the one preselected.
struct ExportRequest: Identifiable {
    let id = UUID()
    let choices: [ExportScopeChoice]
    let scope: ExportScope
}

public struct AppleMusicWindow: View {
    @Environment(PlayerViewModel.self) private var shell
    @Environment(AppCommandActions.self) private var commandActions
    @Environment(\.openWindow) private var openWindow
    @State private var selection: AppleMusicSelection? = .nowPlaying
    @State private var isSearchPresented = false
    @State private var showSoundStage = false
    /// The export sheet is item-driven so its choices and starting scope are
    /// delivered atomically with the presentation (a separate flag + data
    /// could present the sheet before the data landed).
    @State private var exportRequest: ExportRequest?
    @State private var searchText = ""
    @State private var selectedIDs = Set<UUID>()
    @State private var queueSelectedIDs = Set<UUID>()
    @State private var naming: PlaylistNaming?
    @State private var namingText = ""
    @State private var deleteTarget: PlaylistSummary?
    /// 雙擊清單內曲目、待播清單有內容時等待「加入／取代並播放」的選擇。
    @State private var pendingTrackPlay: PendingTrackPlay?
    @State private var dropTargetID: UUID?
    @State private var highlightedTrack: HighlightedPlaylistTrack?
    @State private var highlightClearTask: Task<Void, Never>?
    @State private var preserveSelectionOnNextNav = false
    @State private var searchDocuments: [PlaylistDocument] = []
    @Environment(\.openSettings) private var openSettings

    public init() {}

    public var body: some View {
        // While only the mini player is on screen the hidden main window
        // would still rebuild its views on every 30 Hz tick; an empty root
        // costs nothing. The reporter stays outside the swap so showing the
        // window again (any route) flips the flag back by itself.
        Group {
            if shell.mainContentSuspended {
                Color.clear
            } else {
                mainBody
            }
        }
        .background(WindowVisibilityReporter { shell.setWindowVisible(.main, $0) })
    }

    private var mainBody: some View {
        NavigationSplitView {
            sidebar
        } detail: {
            HStack(spacing: 0) {
                mainColumn
                if shell.settings.queueColumnVisible {
                    Divider()
                    QueueColumnView(
                        selectedIDs: $queueSelectedIDs, onSaveQueue: { beginSaveQueue() },
                        onExportItems: { prepareExport(items: $0) },
                        onBeginCreate: { beginCreate(items: $0) })
                }
            }
        }
        .environment(\.midiUIActive, shell.uiActive)
        .navigationSplitViewColumnWidth(min: 200, ideal: AppleMusicTokens.sidebarWidth, max: 300)
        .toolbar { toolbar }
        .toolbarBackgroundVisibility(.visible, for: .windowToolbar)
        .searchable(
            text: $searchText, isPresented: $isSearchPresented, prompt: "搜尋播放清單或曲目")
        .onAppear { registerCommandActions() }
        .onChange(of: shell.queueCoordinator.queue.queue.count) { _, _ in
            refreshShortcutState()
        }
        .onChange(of: selection) { _, _ in
            refreshShortcutState()
            searchText = ""
            // A search jump sets its own selection/highlight for the new page; keep it once.
            if preserveSelectionOnNextNav {
                preserveSelectionOnNextNav = false
                return
            }
            selectedIDs = []
            clearHighlight(animated: false)
        }
        .onChange(of: selectedIDs) { _, ids in
            refreshShortcutState()
            // Picking anything else by hand ends the highlight immediately.
            if let highlight = highlightedTrack, ids != [highlight.itemID] {
                clearHighlight(animated: true)
            }
        }
        .onChange(of: queueSelectedIDs) { _, _ in
            refreshShortcutState()
        }
        .onChange(of: query.isEmpty, initial: true) { _, empty in
            if !empty { reloadSearchDocuments() }
        }
        .onChange(of: shell.playlistStore.summaries) { _, _ in
            if !query.isEmpty { reloadSearchDocuments() }
        }
        .onChange(of: synthSignature, initial: true) { _, _ in
            shell.requestSynthRefresh()
        }
        .alert(
            namingTitle, isPresented: namingPresented, presenting: naming
        ) { request in
            TextField("播放清單名稱", text: $namingText)
            Button(namingConfirmTitle(request)) { commitNaming(request) }
            Button("取消", role: .cancel) {}
        } message: { request in
            Text(namingMessage(request))
        }
        .alert(
            "清空待播清單？",
            isPresented: Binding(
                get: { shell.queueCoordinator.pendingPlayDoc != nil },
                set: { if !$0 { shell.queueCoordinator.pendingPlayDoc = nil } }
            ),
            presenting: shell.queueCoordinator.pendingPlayDoc
        ) { doc in
            Button("清空並播放", role: .destructive) {
                selection = .nowPlaying
                Task { await shell.queueCoordinator.confirmPlayPlaylist(doc) }
            }
            Button("取消", role: .cancel) {}
        } message: { doc in
            Text("播放「\(doc.name)」會先清空目前的待播清單，再加入此清單的曲目並開始播放。")
        }
        .confirmationDialog(
            "加入或取代待播清單？",
            isPresented: Binding(
                get: { pendingTrackPlay != nil },
                set: { if !$0 { pendingTrackPlay = nil } }
            ),
            presenting: pendingTrackPlay
        ) { request in
            Button("加入待播清單") { shell.queueCoordinator.appendPlaylistTrackToQueue(request.item) }
            Button("取代並播放", role: .destructive) {
                Task { await shell.queueCoordinator.replaceQueueAndPlay(request.doc, at: request.index) }
            }
            Button("取消", role: .cancel) {}
        } message: { request in
            Text("「\(request.item.title)」要加到目前待播清單的尾端，還是取代整個待播清單並立即播放？")
        }
        .confirmationDialog(
            "刪除播放清單？", isPresented: deletePresented, presenting: deleteTarget
        ) { target in
            Button("刪除「\(target.name)」", role: .destructive) { performDelete(target) }
            Button("取消", role: .cancel) {}
        } message: { target in
            Text("只會刪除播放清單「\(target.name)」，不會刪除電腦上的 MIDI 檔案。刪除後可在提示中復原。")
        }
        .sheet(item: $exportRequest) { request in
            VStack(alignment: .leading, spacing: DesignTokens.space12) {
                Text("匯出").font(DesignTokens.songTitleFont)
                ExportView(choices: request.choices, initialScope: request.scope, sheetSizing: true)
                HStack {
                    Spacer()
                    Button(DesignTokens.Copy.done) { exportRequest = nil }
                        .keyboardShortcut(.cancelAction)
                        .buttonStyle(.borderedProminent)
                }
            }
            .padding(DesignTokens.panelInset)
        }
        .sheet(isPresented: fileSheetBinding) {
            FileSheetView()
                .frame(width: DesignTokens.fileSheetWidth, height: DesignTokens.fileSheetHeight)
        }
        .overlay(alignment: .top) {
            ToastHost(center: shell.toasts)
                .frame(maxWidth: .infinity, alignment: .top)
                .padding(.top, DesignTokens.space32)
        }
        .onDrop(of: [.fileURL], isTargeted: .constant(false)) { providers in
            Task { await shell.open(urls: await MIDIFileIntake.urls(from: providers)) }
            return true
        }
    }

    // MARK: - Sidebar (system vibrancy glass; no custom background)

    private var sidebar: some View {
        List(selection: $selection) {
            Section("正在播放") {
                NavigationLink(value: AppleMusicSelection.nowPlaying) {
                    Label("正在播放", systemImage: "play.circle")
                }
            }
            Section("合成器種類") {
                ForEach(SynthCategory.primaryCategories, id: \.self) { category in
                    synthSidebarRow(category)
                }
                if shell.synthCount(for: .unidentified) > 0 || selection == .synth(.unidentified) {
                    synthSidebarRow(.unidentified)
                }
            }
            Section {
                ForEach(shell.playlistStore.summaries, id: \.id) { summary in
                    playlistSidebarRow(summary)
                }
                .onMove { source, destination in
                    shell.playlistStore.moveSummaries(from: source, to: destination)
                }
                if shell.playlistStore.summaries.isEmpty {
                    Button {
                        beginCreate()
                    } label: {
                        Label("新增播放清單…", systemImage: "plus.circle")
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(Color.secondary)
                    .help("新增播放清單")
                }
            } header: {
                HStack {
                    Text("播放清單")
                    Spacer()
                    Button {
                        beginCreate()
                    } label: {
                        Image(systemName: "plus")
                            .frame(width: 22, height: 22)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.borderless)
                    .help("新增播放清單")
                    .accessibilityLabel("新增播放清單")
                }
                .padding(.trailing, 6)
            }
        }
        .listStyle(.sidebar)
        .navigationTitle("MIDI Player")
    }

    private func synthSidebarRow(_ category: SynthCategory) -> some View {
        // badge/help live INSIDE the link's label: modifiers wrapped around the
        // NavigationLink itself hide its value from the List, so the row would
        // highlight without ever updating `selection`.
        NavigationLink(value: AppleMusicSelection.synth(category)) {
            Label(category.title, systemImage: category.symbolName)
                .badge(shell.synthCount(for: category))
                .help(category.detail)
        }
    }

    private var synthSignature: SynthCatalogSignature {
        SynthCatalogSignature(
            queueIDs: Set(shell.queueCoordinator.queue.queue.map(\.id)),
            lists: shell.playlistStore.summaries,
            libraryRevision: shell.library.revision)
    }

    // MARK: - Detail (main content + permanent queue)

    private var pageTitle: String {
        switch selection ?? .nowPlaying {
        case .nowPlaying: "正在播放"
        case .synth(let category): category.title
        case .playlist(let id):
            shell.playlistStore.loadDocument(id: id)?.name ?? "播放清單"
        }
    }

    private var mainColumn: some View {
        ZStack(alignment: .bottom) {
            mainList
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            bottomCapsule
                .padding(.horizontal, 18)
                .padding(.bottom, 13)
        }
        .navigationTitle(pageTitle)
    }

    @ViewBuilder
    private var mainList: some View {
        if !query.isEmpty {
            PlaylistSearchResultsView(
                query: query, documents: searchDocuments,
                categoryOf: { shell.synthCategory(for: $0) },
                onSelectPlaylist: { id in
                    searchText = ""
                    selection = .playlist(id)
                },
                onSelectTrack: { jumpToSearchResult(playlistID: $0, itemID: $1) })
        } else {
            pageContent
        }
    }

    @ViewBuilder
    private var pageContent: some View {
        switch selection ?? .nowPlaying {
        case .nowPlaying:
            NowPlayingStage(showSoundStage: $showSoundStage)
                .padding(DesignTokens.blockGap)
        case .synth(let category):
            SynthCategoryView(
                category: category, query: query, selectedIDs: $selectedIDs,
                onExportItems: { prepareExport(items: $0) },
                onBeginCreate: { beginCreate(items: $0) })
        case .playlist(let id):
            PlaylistDetailView(
                id: id, query: query, selectedIDs: $selectedIDs,
                highlightedTrack: highlightedTrack, isDropTargeted: dropBinding(for: id),
                onDropFiles: { handlePlaylistDrop($0, listID: id) },
                onBeginRename: { beginRename($0) },
                onPlayPlaylist: { playPlaylistAndShowNowPlaying(id: $0) },
                onPendingTrackPlay: { doc, index, item in
                    pendingTrackPlay = PendingTrackPlay(doc: doc, index: index, item: item)
                },
                onExportItems: { prepareExport(items: $0) },
                onBeginCreate: { beginCreate(items: $0) },
                manageItems: { playlistManageItems(id: $0, name: $1) })
        }
    }

    private var query: String {
        searchText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: - Menu / keyboard actions (registered into AppCommandActions)

    /// When the mini player owns the screen, menu actions first bring
    /// the main window back so dialogs and search land somewhere visible.
    private func showMainWindowIfNeeded() {
        if MiniPlayerMode.isActive {
            MiniPlayerMode.exit(openWindow: openWindow)
        }
    }

    private func registerCommandActions() {
        commandActions.openNewPlaylist = { [self] in
            showMainWindowIfNeeded()
            beginCreate()
        }
        commandActions.openNewPlaylistFromSelection = { [self] in
            let items = effectiveSelection()
            guard !items.isEmpty else { return }
            showMainWindowIfNeeded()
            beginCreate(items: items)
        }
        commandActions.goToNowPlaying = { [self] in
            showMainWindowIfNeeded()
            selection = .nowPlaying
        }
        commandActions.focusSearch = { [self] in
            showMainWindowIfNeeded()
            isSearchPresented = true
        }
        commandActions.toggleSoundStage = { [self] in
            showMainWindowIfNeeded()
            selection = .nowPlaying
            showSoundStage.toggle()
        }
        commandActions.openExport = { [self] in
            showMainWindowIfNeeded()
            presentExport(exportScopeForShortcut())
        }
        commandActions.playSelectedTrack = { [self] in
            playSelectedTrackFromReturn()
        }
        refreshShortcutState()
    }

    private func refreshShortcutState() {
        commandActions.hasTrackSelection =
            selectedIDs.count == 1 || queueSelectedIDs.count == 1
        commandActions.hasAnySelection =
            !selectedIDs.isEmpty || !queueSelectedIDs.isEmpty
        commandActions.canExport = canExport
    }

    /// ⌘E scope follows the toolbar rules: selection first, then the
    /// current song, then the whole queue.
    private func exportScopeForShortcut() -> ExportScope {
        if !effectiveSelection().isEmpty { return .selected }
        if shell.hasSong { return .currentSong }
        return .allQueued
    }

    /// Return key: play the single selected track (queue first, then the
    /// main list page), mirroring double-click behaviour.
    private func playSelectedTrackFromReturn() -> Bool {
        if queueSelectedIDs.count == 1, let id = queueSelectedIDs.first,
            let index = shell.queueCoordinator.queue.queue.firstIndex(where: { $0.id == id })
        {
            Task { await shell.queueCoordinator.playQueueItem(at: index) }
            return true
        }
        guard selectedIDs.count == 1, let id = selectedIDs.first else { return false }
        switch selection ?? .nowPlaying {
        case .nowPlaying:
            return false
        case .synth(let category):
            guard
                let entry = shell.synthEntries(for: category)
                    .first(where: { $0.item.id == id })
            else { return false }
            Task { await shell.playSynthEntry(entry) }
            return true
        case .playlist(let playlistID):
            guard let doc = shell.playlistStore.loadDocument(id: playlistID),
                let index = doc.items.firstIndex(where: { $0.id == id })
            else { return false }
            if shell.queueCoordinator.requestPlayPlaylistTrack(doc, at: index) {
                pendingTrackPlay = PendingTrackPlay(
                    doc: doc, index: index, item: doc.items[index])
            }
            return true
        }
    }

    // MARK: - Export target resolution (toolbar follows selection)

    private func mainItems() -> [PlaylistItem] {
        switch selection ?? .nowPlaying {
        case .nowPlaying: []
        case .synth(let category): shell.synthEntries(for: category).map(\.item)
        case .playlist(let id):
            shell.playlistStore.loadDocument(id: id)?.items ?? []
        }
    }

    private func selectedMainItems() -> [PlaylistItem] {
        guard !selectedIDs.isEmpty else { return [] }
        let items = mainItems()
        return items.filter { selectedIDs.contains($0.id) }
    }

    private func selectedQueueItems() -> [PlaylistItem] {
        guard !queueSelectedIDs.isEmpty else { return [] }
        return shell.queueCoordinator.queue.queue.filter { queueSelectedIDs.contains($0.id) }
    }

    private var isListPage: Bool {
        switch selection ?? .nowPlaying {
        case .nowPlaying: false
        case .synth, .playlist: true
        }
    }

    /// Toolbar/menu can open the sheet when anything could be exported.
    private var canExport: Bool {
        shell.hasSong || !shell.queueCoordinator.queue.queue.isEmpty || !mainItems().isEmpty
    }

    /// Selection that export follows (main list first, then the queue).
    private func effectiveSelection() -> [PlaylistItem] {
        let main = selectedMainItems()
        return main.isEmpty ? selectedQueueItems() : main
    }

    /// Opens the export sheet at `scope`. `selected` overrides the live
    /// selection (right-click menus pass their own items).
    private func presentExport(_ scope: ExportScope, selected: [PlaylistItem]? = nil) {
        let choices = ExportScopePlanner.choices(
            currentTitle: shell.songTitle, currentURL: shell.songMetadata?.url,
            queue: shell.queueCoordinator.queue.queue, selected: selected ?? effectiveSelection(),
            listItems: isListPage ? mainItems() : nil)
        guard let chosen = choices.first(where: { $0.scope == scope }), chosen.isAvailable else {
            let skipped = choices.first(where: { $0.scope == scope })?.skipped ?? 0
            shell.toasts.enqueue(
                skipped > 0
                    ? "找不到檔案，已略過 \(skipped) 首"
                    : (scope == .currentSong ? "還沒有載入歌曲" : "沒有可匯出的曲目"))
            return
        }
        exportRequest = ExportRequest(choices: choices, scope: scope)
    }

    /// Sidebar / ⋯ menu: export a whole saved playlist without leaving the
    /// current page. The sheet opens on 「清單名」全部曲目.
    func presentPlaylistExport(id: UUID) {
        guard let doc = shell.playlistStore.loadDocument(id: id) else {
            shell.toasts.enqueue(DesignTokens.Copy.listUnreadable)
            return
        }
        guard !doc.items.isEmpty else {
            shell.toasts.enqueue("這張播放清單還沒有曲目")
            return
        }
        let choices = ExportScopePlanner.choices(
            currentTitle: shell.songTitle, currentURL: shell.songMetadata?.url,
            queue: shell.queueCoordinator.queue.queue, selected: [],
            listItems: doc.items, listName: doc.name)
        guard let chosen = choices.first(where: { $0.scope == .wholeList }), chosen.isAvailable
        else {
            let skipped =
                choices.first(where: { $0.scope == .wholeList })?.skipped ?? doc.items.count
            shell.toasts.enqueue("找不到檔案，已略過 \(skipped) 首")
            return
        }
        exportRequest = ExportRequest(choices: choices, scope: .wholeList)
    }

    /// Right-click menus: export exactly these items (scope switchable in the sheet).
    private func prepareExport(items: [PlaylistItem]) {
        presentExport(.selected, selected: items)
    }

    // MARK: - Toolbar (minimal: sound + dynamic export + settings)

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        ToolbarItemGroup(placement: .primaryAction) {
            BackendMenu(player: shell, openSettings: { openSettings() })
            exportMenu
            Button {
                openSettings()
            } label: {
                Label("設定", systemImage: "gearshape")
            }
            .buttonStyle(.glass)
        }
    }

    /// Safari-style export dropdown: current song / whole queue on top,
    /// selection and page list below when they exist.
    private var exportMenu: some View {
        let selected = effectiveSelection()
        let queueCount = shell.queueCoordinator.queue.queue.count
        let list = isListPage ? mainItems() : []
        return Menu {
            Button(shell.hasSong ? "當前曲目（\(shell.songTitle ?? "MIDI")）…" : "當前曲目…") {
                presentExport(.currentSong)
            }
            .disabled(!shell.hasSong)
            Button("全部待播曲目（共 \(queueCount) 首）…") {
                presentExport(.allQueued)
            }
            .disabled(queueCount == 0)
            if !selected.isEmpty || !list.isEmpty {
                Divider()
                if !selected.isEmpty {
                    Button("已選曲目（共 \(selected.count) 首）…") {
                        presentExport(.selected)
                    }
                }
                if !list.isEmpty {
                    Button("此清單全部曲目（共 \(list.count) 首）…") {
                        presentExport(.wholeList)
                    }
                }
            }
        } label: {
            ToolbarDropdownLabel(systemImage: "square.and.arrow.up", title: "匯出")
        }
        .menuIndicator(.hidden)
        .disabled(!canExport)
        .help("匯出音訊")
    }

    // MARK: - Floating Liquid Glass transport capsule

    /// Apple-Music-style translucent capsule: light tinted glass, a thin
    /// white rim and a soft shadow; never a solid black block. With
    /// "Reduce transparency" it falls back to a solid system fill.
    @ViewBuilder
    private var bottomCapsule: some View {
        TransportCapsule { selection = .nowPlaying }
    }

    private var fileSheetBinding: Binding<Bool> {
        Binding(
            get: { shell.fileSheetShown },
            set: { shell.fileSheetShown = $0 }
        )
    }
}

// MARK: - Playlist management (sidebar, dialogs, drop)

extension AppleMusicWindow {
    /// 播放此清單：直接開始播就切到「正在播放」；要確認時等使用者同意後才切。
    private func playPlaylistAndShowNowPlaying(id: UUID) {
        if shell.queueCoordinator.playPlaylist(id: id) { selection = .nowPlaying }
    }

    private func playlistSidebarRow(_ summary: PlaylistSummary) -> some View {
        // Everything lives INSIDE the link's label (see synthSidebarRow).
        NavigationLink(value: AppleMusicSelection.playlist(summary.id)) {
            Label(summary.name, systemImage: "music.note")
                .badge(summary.count)
                .onDrop(of: [.fileURL], isTargeted: dropBinding(for: summary.id)) { providers in
                    handlePlaylistDrop(providers, listID: summary.id)
                }
                .contextMenu {
                    Button("播放此清單") { playPlaylistAndShowNowPlaying(id: summary.id) }
                    Button("加入待播清單") { shell.queueCoordinator.appendListToQueue(id: summary.id) }
                    Divider()
                    playlistManageItems(id: summary.id, name: summary.name)
                }
        }
    }

    /// Rename / duplicate / export / delete (shared by sidebar menu and ⋯ menu).
    @ViewBuilder
    func playlistManageItems(id: UUID, name: String) -> some View {
        Button("重新命名…") { beginRename(id) }
        Button("複製播放清單") { shell.queueCoordinator.duplicatePlaylist(id: id) }
        Button("匯出全部曲目…") { presentPlaylistExport(id: id) }
            .disabled(isPlaylistEmptyOrUnreadable(id))
        Button("匯出清單為 M3U…") { shell.queueCoordinator.exportPlaylistM3U(id: id) }
        Divider()
        Button("刪除播放清單…", role: .destructive) {
            deleteTarget = shell.playlistStore.summaries.first { $0.id == id }
        }
    }

    /// True when the list has no tracks or cannot be read (menu item disabled).
    func isPlaylistEmptyOrUnreadable(_ id: UUID) -> Bool {
        guard let summary = shell.playlistStore.summaries.first(where: { $0.id == id }) else {
            return true
        }
        return summary.count == 0 || summary.isUnreadable || summary.needsUpdate
    }

    // MARK: Drop

    func dropBinding(for id: UUID) -> Binding<Bool> {
        Binding(
            get: { dropTargetID == id },
            set: { targeted in
                if targeted { dropTargetID = id } else if dropTargetID == id { dropTargetID = nil }
            })
    }

    func handlePlaylistDrop(_ providers: [NSItemProvider], listID: UUID) -> Bool {
        Task { @MainActor in
            let urls = await MIDIFileIntake.urls(from: providers)
            shell.queueCoordinator.addFilesToPlaylist(urls, listID: listID)
        }
        return true
    }

    // MARK: Name dialog

    func beginCreate(items: [PlaylistItem] = []) {
        namingText = ""
        naming = .create(items: items)
    }

    func beginRename(_ id: UUID) {
        namingText = shell.playlistStore.loadDocument(id: id)?.name ?? ""
        naming = .rename(id: id)
    }

    func beginSaveQueue() {
        guard !shell.queueCoordinator.queue.queue.isEmpty else { return }
        namingText = shell.queueCoordinator.queue.sourceListName.map { "\($0) 複本" } ?? ""
        naming = .saveQueue
    }

    var namingPresented: Binding<Bool> {
        Binding(get: { naming != nil }, set: { if !$0 { naming = nil } })
    }

    var deletePresented: Binding<Bool> {
        Binding(get: { deleteTarget != nil }, set: { if !$0 { deleteTarget = nil } })
    }

    var namingTitle: String {
        switch naming {
        case .rename: "重新命名播放清單"
        case .saveQueue: "存成播放清單"
        case .create, .none: "新增播放清單"
        }
    }

    func namingConfirmTitle(_ request: PlaylistNaming) -> String {
        if case .rename = request { return "重新命名" }
        return "建立"
    }

    func namingMessage(_ request: PlaylistNaming) -> String {
        switch request {
        case .create(let items):
            items.isEmpty ? "輸入新播放清單的名稱。" : "輸入名稱，建立後會加入已選的 \(items.count) 首。"
        case .rename: "輸入新的名稱。"
        case .saveQueue: "將目前的待播清單（\(shell.queueCoordinator.queue.queue.count) 首）存成新的播放清單。"
        }
    }

    func commitNaming(_ request: PlaylistNaming) {
        switch request {
        case .create(let items):
            let doc = shell.queueCoordinator.createPlaylist(named: namingText, items: items)
            if items.isEmpty { selection = .playlist(doc.id) }
        case .rename(let id):
            if !shell.queueCoordinator.renamePlaylist(id: id, to: namingText) {
                shell.toasts.enqueue("播放清單名稱不能是空白")
            }
        case .saveQueue:
            shell.queueCoordinator.saveQueueAsPlaylist(named: namingText)
        }
        namingText = ""
    }

    func performDelete(_ target: PlaylistSummary) {
        if selection == .playlist(target.id) { selection = .nowPlaying }
        shell.queueCoordinator.deletePlaylist(id: target.id)
    }

    // MARK: - Search (saved playlists + the songs inside them)

    func reloadSearchDocuments() {
        searchDocuments = shell.playlistStore.summaries.compactMap {
            shell.playlistStore.loadDocument(id: $0.id)
        }
    }

    func clearHighlight(animated: Bool) {
        highlightClearTask?.cancel()
        highlightClearTask = nil
        guard highlightedTrack != nil else { return }
        if animated {
            withAnimation(.easeOut(duration: 0.4)) { highlightedTrack = nil }
        } else {
            highlightedTrack = nil
        }
    }

    /// Open the playlist that holds the song, select it, and highlight it for ~3.5 s.
    func jumpToSearchResult(playlistID: UUID, itemID: UUID) {
        let target = AppleMusicSelection.playlist(playlistID)
        // `.onChange(of: selection)` must not wipe what we set here; only arm the flag
        // when the page really changes (otherwise the flag would swallow the next nav).
        if selection != target { preserveSelectionOnNextNav = true }
        searchText = ""
        selection = target
        selectedIDs = [itemID]
        highlightClearTask?.cancel()
        highlightedTrack = HighlightedPlaylistTrack(playlistID: playlistID, itemID: itemID)
        highlightClearTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(3.5))
            guard !Task.isCancelled else { return }
            clearHighlight(animated: true)
        }
    }

}

/// 播放清單內雙擊曲目、等使用者選擇如何處理待播清單的請求。
private struct PendingTrackPlay {
    let doc: PlaylistDocument
    let index: Int
    let item: PlaylistItem
}
