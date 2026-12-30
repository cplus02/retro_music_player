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

/// Playlist content identity for cache/refresh triggers: deliberately excludes
/// `parentFolderID` and array order so sidebar moves/reorders never trigger
/// synth catalog refreshes (Spec G9) or search document reloads.
private struct PlaylistCatalogKey: Hashable {
    let id: UUID
    let name: String
    let count: Int
    let modifiedAt: Date
    let isUnreadable: Bool
    let needsUpdate: Bool

    init(_ summary: PlaylistSummary) {
        self.id = summary.id
        self.name = summary.name
        self.count = summary.count
        self.modifiedAt = summary.modifiedAt
        self.isUnreadable = summary.isUnreadable
        self.needsUpdate = summary.needsUpdate
    }
}

/// Everything that changes the 合成器種類 grouping (drives a coalesced refresh).
private struct SynthCatalogSignature: Equatable {
    var queueIDs: Set<UUID>
    var lists: Set<PlaylistCatalogKey>
    var libraryRevision: Int
}

/// 「清空並播放」確認對話框的來源：單一清單或整個資料夾。
private enum PlayConfirmation: Equatable {
    case playlist(PlaylistDocument)
    case folder(PendingFolderPlay)

    var name: String {
        switch self {
        case .playlist(let doc): return doc.name
        case .folder(let pending): return pending.folderName
        }
    }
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
    @State private var collapsedFolderIDs: Set<UUID> = []
    @State private var newFolderName = ""
    @State private var newFolderParentID: UUID?
    @State private var showNewFolderAlert = false
    @State private var renamingFolder: PlaylistFolder?
    @State private var renameFolderText = ""
    @State private var deleteFlattenFolder: PlaylistFolder?
    @State private var deleteTarget: PlaylistSummary?
    /// 雙擊清單內曲目、待播清單有內容時等待「加入／取代並播放」的選擇。
    @State private var pendingTrackPlay: PendingTrackPlay?
    @State private var dropTargetID: UUID?
    @State private var highlightedTrack: HighlightedPlaylistTrack?
    @State private var highlightClearTask: Task<Void, Never>?
    @State private var preserveSelectionOnNextNav = false
    @State private var searchDocuments: [PlaylistDocument] = []
    /// 拖曳中的水平位移（放手才寫入偏好寬度）。
    @GestureState private var queueResizeTranslation: CGFloat = 0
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
            // 側欄寬度限制掛在側欄內容上，才對應到實際的 sidebar 欄位。
            sidebar
                .navigationSplitViewColumnWidth(
                    min: 200, ideal: AppleMusicTokens.sidebarWidth, max: 300)
        } detail: {
            // 量出 detail 寬度：待播欄寬度＝偏好寬度再受主欄 480pt 下限壓縮。
            GeometryReader { geometry in
                detailColumns(available: geometry.size.width)
            }
        }
        .environment(\.midiUIActive, shell.uiActive)
        .toolbar { toolbar }
        .toolbarBackgroundVisibility(.visible, for: .windowToolbar)
        .searchable(
            text: $searchText, isPresented: $isSearchPresented, prompt: L10n.tr("ui.5e03afef53")
        )
        .onAppear {
            registerCommandActions()
            applyAcceptanceWindowSurface()
        }
        .onChange(of: shell.queueCoordinator.queue.queue.count) { _, _ in
            refreshShortcutState()
        }
        .onChange(of: selection) { _, newSelection in
            refreshShortcutState()
            // Mirror sidebar navigation into the shared presentation state
            // (CLI `presentation` reads/writes the same page).
            let page = presentationPage(for: newSelection ?? .nowPlaying)
            if commandActions.page != page { commandActions.page = page }
            searchText = ""
            // A search jump sets its own selection/highlight for the new page; keep it once.
            if preserveSelectionOnNextNav {
                preserveSelectionOnNextNav = false
                return
            }
            selectedIDs = []
            clearHighlight(animated: false)
        }
        .onChange(of: commandActions.page, initial: true) { _, page in
            let target = appleMusicSelection(for: page)
            if selection != target { selection = target }
        }
        .onChange(of: showSoundStage) { _, visible in
            if commandActions.soundStagePanelVisible != visible {
                commandActions.soundStagePanelVisible = visible
            }
        }
        .onChange(of: commandActions.soundStagePanelVisible, initial: true) { _, visible in
            if showSoundStage != visible { showSoundStage = visible }
        }
        .onChange(of: searchText) { _, text in
            if commandActions.searchQuery != text { commandActions.searchQuery = text }
        }
        .onChange(of: commandActions.searchQuery, initial: true) { _, text in
            if searchText != text { searchText = text }
            if !text.isEmpty, !isSearchPresented { isSearchPresented = true }
        }
        .onChange(of: commandActions.searchPresented, initial: true) { _, presented in
            if isSearchPresented != presented { isSearchPresented = presented }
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
        .onChange(of: playlistContentSignature) { _, _ in
            if !query.isEmpty { reloadSearchDocuments() }
        }
        .onChange(of: synthSignature, initial: true) { _, _ in
            shell.requestSynthRefresh()
        }
        .alert(
            namingTitle, isPresented: namingPresented, presenting: naming
        ) { request in
            TextField(L10n.tr("ui.d87b2bbfd6"), text: $namingText)
            Button(namingConfirmTitle(request)) { commitNaming(request) }
            Button(L10n.tr("ui.4d0b4688c7"), role: .cancel) {}
        } message: { request in
            Text(namingMessage(request))
        }
        .alert(L10n.tr("ui.folder.new"), isPresented: $showNewFolderAlert) {
            TextField(L10n.tr("ui.folder.new"), text: $newFolderName)
            Button(L10n.tr("ui.4c3d8db078")) {
                let trimmed = newFolderName.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    if shell.playlistStore.createFolder(name: trimmed, parentID: newFolderParentID) != nil,
                        let parentID = newFolderParentID {
                        collapsedFolderIDs.remove(parentID)
                    }
                }
                newFolderName = ""
            }
            Button(L10n.tr("ui.4d0b4688c7"), role: .cancel) { newFolderName = "" }
        }
        .alert(
            L10n.tr("ui.folder.rename"),
            isPresented: Binding(
                get: { renamingFolder != nil },
                set: { if !$0 { renamingFolder = nil } }
            ),
            presenting: renamingFolder
        ) { folder in
            TextField(L10n.tr("ui.folder.rename"), text: $renameFolderText)
            Button(L10n.tr("copy.rename")) {
                let trimmed = renameFolderText.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    shell.playlistStore.renameFolder(id: folder.id, to: trimmed)
                }
                renameFolderText = ""
            }
            Button(L10n.tr("ui.4d0b4688c7"), role: .cancel) {}
        } message: { folder in
            Text(folder.name)
        }
        .alert(
            L10n.tr("ui.folder.deleteFlatten"),
            isPresented: Binding(
                get: { deleteFlattenFolder != nil },
                set: { if !$0 { deleteFlattenFolder = nil } }
            ),
            presenting: deleteFlattenFolder
        ) { folder in
            Button(L10n.tr("ui.folder.deleteFlatten"), role: .destructive) {
                shell.playlistStore.deleteFolderFlattening(id: folder.id)
                collapsedFolderIDs.remove(folder.id)
            }
            Button(L10n.tr("ui.4d0b4688c7"), role: .cancel) {}
        } message: { folder in
            Text(folder.name)
        }
        .alert(
            L10n.tr("ui.7380554bf1"),
            isPresented: Binding(
                get: {
                    shell.queueCoordinator.pendingPlayDoc != nil
                        || shell.queueCoordinator.pendingFolderPlay != nil
                },
                set: { if !$0 {
                    shell.queueCoordinator.pendingPlayDoc = nil
                    shell.queueCoordinator.pendingFolderPlay = nil
                } }
            ),
            presenting: playConfirmation
        ) { request in
            Button(L10n.tr("ui.836321ef89"), role: .destructive) {
                selection = .nowPlaying
                Task {
                    switch request {
                    case .playlist(let doc):
                        await shell.queueCoordinator.confirmPlayPlaylist(doc)
                    case .folder(let pending):
                        await shell.queueCoordinator.confirmPlayFolder(pending)
                    }
                }
            }
            Button(L10n.tr("ui.4d0b4688c7"), role: .cancel) {}
        } message: { request in
            Text(L10n.tr("ui.590ce3be43", "\(request.name)"))
        }
        .confirmationDialog(
            L10n.tr("ui.d0a15acf82"),
            isPresented: Binding(
                get: { pendingTrackPlay != nil },
                set: { if !$0 { pendingTrackPlay = nil } }
            ),
            presenting: pendingTrackPlay
        ) { request in
            Button(L10n.tr("ui.4548fcc14c")) {
                let before = shell.queueCoordinator.queue.queue.count
                shell.queueCoordinator.appendPlaylistTrackToQueue(request.item)
                if shell.queueCoordinator.queue.queue.count != before {
                    selection = .nowPlaying
                }
            }
            Button(L10n.tr("ui.c524ab5102"), role: .destructive) {
                selection = .nowPlaying
                Task {
                    await shell.queueCoordinator.replaceQueueAndPlay(request.doc, at: request.index)
                }
            }
            Button(L10n.tr("ui.4d0b4688c7"), role: .cancel) {}
        } message: { request in
            Text(L10n.tr("ui.46bad7bdb6", "\(request.item.title)"))
        }
        .confirmationDialog(
            L10n.tr("ui.49150b838f"), isPresented: deletePresented, presenting: deleteTarget
        ) { target in
            Button(L10n.tr("ui.225e92a431", "\(target.name)"), role: .destructive) {
                performDelete(target)
            }
            Button(L10n.tr("ui.4d0b4688c7"), role: .cancel) {}
        } message: { target in
            Text(L10n.tr("ui.1367ad40ad", "\(target.name)"))
        }
        .sheet(item: $exportRequest) { request in
            VStack(alignment: .leading, spacing: DesignTokens.space12) {
                Text(L10n.tr("ui.894aa2f237")).font(DesignTokens.songTitleFont)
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
            FileSheetView(onAppendToQueue: {
                selection = .nowPlaying
                shell.fileSheetShown = false
            })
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
        AppleMusicSidebar(
            selection: $selection,
            collapsedFolderIDs: $collapsedFolderIDs,
            onBeginCreate: { beginCreate() },
            onBeginNewFolder: { parentID in
                newFolderParentID = parentID
                newFolderName = ""
                showNewFolderAlert = true
            },
            onBeginRenameFolder: { folder in
                renameFolderText = folder.name
                renamingFolder = folder
            },
            onBeginDeleteFlattenFolder: { folder in
                deleteFlattenFolder = folder
            },
            onPlayFolder: { playFolderAndShowNowPlaying(id: $0) },
            onPlayPlaylist: { playPlaylistAndShowNowPlaying(id: $0) },
            onDropFiles: { handlePlaylistDrop($0, listID: $1) },
            manageItems: { playlistManageItems(id: $0, name: $1) })
    }

    private var playlistContentSignature: Set<PlaylistCatalogKey> {
        Set(shell.playlistStore.summaries.map(PlaylistCatalogKey.init))
    }

    private var synthSignature: SynthCatalogSignature {
        SynthCatalogSignature(
            queueIDs: Set(shell.queueCoordinator.queue.queue.map(\.id)),
            lists: playlistContentSignature,
            libraryRevision: shell.library.revision)
    }

    // MARK: - Detail (main content + resizable permanent queue)

    /// 主欄＋可調整寬度的待播欄；分隔線本身是拖曳把手。
    private func detailColumns(available: Double) -> some View {
        let queueVisible = shell.settings.queueColumnVisible
        // 待播欄實佔寬度（含手勢位移、不含分隔線），主欄寬度由剩餘空間決定。
        let queueWidth =
            queueVisible
            ? QueueColumnSizing.width(
                preferred: shell.settings.queueColumnWidth, available: available,
                translation: Double(queueResizeTranslation))
            : 0
        let mainWidth = available - queueWidth - (queueVisible ? 1 : 0)
        let compact = mainWidth < 550
        return HStack(spacing: 0) {
            // 讓主欄自己縮，膠囊就不會把待播欄推出視窗。
            mainColumn(compact: compact)
                .frame(minWidth: 0, maxWidth: .infinity)
            if queueVisible {
                queueSplitter(available: available)
                    .zIndex(1)
                QueueColumnView(
                    selectedIDs: $queueSelectedIDs, onSaveQueue: { beginSaveQueue() },
                    onExportItems: { prepareExport(items: $0) },
                    onBeginCreate: { beginCreate(items: $0) })
                .frame(width: queueWidth)
            }
        }
    }

    /// 視覺上維持細分隔線，兩側合計提供 9pt 的拖曳範圍。
    private func queueSplitter(available: Double) -> some View {
        Divider()
            .overlay {
                Color.clear
                    .frame(width: 9)
                    .contentShape(Rectangle())
                    .pointerStyle(.columnResize)
                    .gesture(queueResizeGesture(available: available))
                    .accessibilityElement()
                    .accessibilityLabel(L10n.tr("copy.queueSourceName"))
                    .accessibilityValue(Text(QueueColumnSizing.width(
                        preferred: shell.settings.queueColumnWidth, available: available), format: .number))
                    .accessibilityAdjustableAction { direction in
                        switch direction {
                        case .increment: adjustQueueWidth(by: 20, available: available)
                        case .decrement: adjustQueueWidth(by: -20, available: available)
                        @unknown default: break
                        }
                    }
            }
    }

    /// 用 global 座標：欄寬拖曳時視圖會跟著動，local 座標會造成回饋抖動。
    private func queueResizeGesture(available: Double) -> some Gesture {
        DragGesture(minimumDistance: 1, coordinateSpace: .global)
            .updating($queueResizeTranslation) { value, state, _ in
                state = value.translation.width
            }
            .onEnded { value in
                adjustQueueWidth(by: -Double(value.translation.width), available: available)
            }
    }

    /// 負位移＝向左＝欄變寬；沒有實際變化就不寫入偏好。
    private func adjustQueueWidth(by delta: Double, available: Double) {
        let current = QueueColumnSizing.width(
            preferred: shell.settings.queueColumnWidth, available: available)
        let target = QueueColumnSizing.width(
            preferred: shell.settings.queueColumnWidth, available: available, translation: -delta)
        guard abs(target - current) > 0.5 else { return }
        shell.settings.queueColumnWidth = target
    }

    private var pageTitle: String {
        switch selection ?? .nowPlaying {
        case .nowPlaying: L10n.tr("AppleMusicWindow.nowPlaying")
        case .synth(let category): category.title
        case .playlist(let id):
            shell.playlistStore.summaries.first(where: { $0.id == id })?.name
                ?? L10n.tr("copy.playlist")
        }
    }

    /// 主欄小於 550pt 時走窄版（膠囊左右留白縮小）。
    private func mainColumn(compact: Bool) -> some View {
        ZStack(alignment: .bottom) {
            mainList
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            TransportCapsule(compact: compact) { selection = .nowPlaying }
                .padding(.horizontal, compact ? 8 : 18)
                .padding(.bottom, 13)
        }
        .overlay(alignment: .bottomTrailing) {
            if let release = shell.updates.activeBannerRelease {
                UpdateReminderBanner(release: release)
                    .padding(.bottom, DesignTokens.transportCapsuleClearance)
                    .padding(.trailing, DesignTokens.space16)
            }
        }
        .animation(DesignTokens.modeSwitchAnimation, value: shell.updates.activeBannerRelease)
        .navigationTitle(pageTitle)
    }

    @ViewBuilder
    private var mainList: some View {
        if !query.isEmpty {
            let playbackSources = shell.playbackSources
            PlaylistSearchResultsView(
                query: query, documents: searchDocuments,
                categoryOf: { shell.synthCategory(for: $0) },
                standardOverrideOf: { shell.standardOverride(for: $0) },
                specifiedPlaybackSourceOf: {
                    PlaybackSourcePresentation.specified(
                        id: shell.playbackSource(for: $0), among: playbackSources)
                },
                durationOf: shell.library.durationLookup(),
                missingIDs: shell.playlistStore.missingIDs,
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
                onBeginCreate: { beginCreate(items: $0) },
                onAppendToQueue: { selection = .nowPlaying })
        case .playlist(let id):
            PlaylistDetailView(
                id: id, query: query, selectedIDs: $selectedIDs,
                highlightedTrack: highlightedTrack, isDropTargeted: dropBinding(for: id),
                onDropFiles: { handlePlaylistDrop($0, listID: id) },
                onBeginRename: { beginRename($0) },
                onPlayPlaylist: { playPlaylistAndShowNowPlaying(id: $0) },
                onAppendToQueue: { selection = .nowPlaying },
                onShowNowPlaying: { selection = .nowPlaying },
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

    private func applyAcceptanceWindowSurface() {
        let args = CommandLine.arguments
        guard args.contains("--acceptance-root"),
            let i = args.firstIndex(of: "--acceptance-show"), i + 1 < args.count
        else { return }
        switch args[i + 1] {
        case "settings-window":
            Task { @MainActor in openSettings() }
        case "update-window":
            Task { @MainActor in
                openWindow(id: SoftwareUpdateWindowView.windowID)
                await shell.updates.checkManually()
            }
        default:
            break
        }
    }

    /// Sidebar selection → shared presentation page (and back).
    private func presentationPage(for selection: AppleMusicSelection) -> PresentationPage {
        switch selection {
        case .nowPlaying: return .nowPlaying
        case .synth(let category): return .synthCategory(category)
        case .playlist(let id): return .playlist(id)
        }
    }

    private func appleMusicSelection(for page: PresentationPage) -> AppleMusicSelection {
        switch page {
        case .nowPlaying: return .nowPlaying
        case .synthCategory(let category): return .synth(category)
        case .playlist(let id): return .playlist(id)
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
        commandActions.miniPlayerActive = MiniPlayerMode.isActive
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
            } else {
                selection = .nowPlaying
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
            listItems: isListPage ? mainItems() : nil,
            activeRoutingItemID: shell.activeRoutingItemID)
        guard let chosen = choices.first(where: { $0.scope == scope }), chosen.isAvailable else {
            let skipped = choices.first(where: { $0.scope == scope })?.skipped ?? 0
            shell.toasts.enqueue(
                skipped > 0
                    ? L10n.tr("ui.f71b9527f7", Int64(skipped))
                    : (scope == .currentSong ? L10n.tr("ui.233d437be7") : L10n.tr("ui.165d6a03f3")))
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
            shell.toasts.enqueue(L10n.tr("ui.78a369a902"))
            return
        }
        let choices = ExportScopePlanner.choices(
            currentTitle: shell.songTitle, currentURL: shell.songMetadata?.url,
            queue: shell.queueCoordinator.queue.queue, selected: [],
            listItems: doc.items, listName: doc.name,
            activeRoutingItemID: shell.activeRoutingItemID)
        guard let chosen = choices.first(where: { $0.scope == .wholeList }), chosen.isAvailable
        else {
            let skipped =
                choices.first(where: { $0.scope == .wholeList })?.skipped ?? doc.items.count
            shell.toasts.enqueue(L10n.tr("ui.f71b9527f7", Int64(skipped)))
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
                Label(L10n.tr("copy.settings"), systemImage: "gearshape")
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
            Button(
                shell.hasSong
                    ? L10n.tr("ui.18e078b0b1", "\(shell.songTitle ?? "MIDI")")
                    : L10n.tr("ui.33bbe542cd")
            ) {
                presentExport(.currentSong)
            }
            .disabled(!shell.hasSong)
            Button(L10n.tr("ui.059d97d8d8", Int64(queueCount))) {
                presentExport(.allQueued)
            }
            .disabled(queueCount == 0)
            if !selected.isEmpty || !list.isEmpty {
                Divider()
                if !selected.isEmpty {
                    Button(L10n.tr("ui.40a4489487", Int64(selected.count))) {
                        presentExport(.selected)
                    }
                }
                if !list.isEmpty {
                    Button(L10n.tr("ui.8182a4d685", Int64(list.count))) {
                        presentExport(.wholeList)
                    }
                }
            }
        } label: {
            ToolbarDropdownLabel(
                systemImage: "square.and.arrow.up", title: L10n.tr("ui.894aa2f237"))
        }
        .menuIndicator(.hidden)
        .disabled(!canExport)
        .help(L10n.tr("ui.0df0cc8e48"))
    }

    // MARK: - Floating Liquid Glass transport capsule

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

    /// 目前待確認的清空並播放來源（清單優先，與舊行為一致）。
    private var playConfirmation: PlayConfirmation? {
        if let doc = shell.queueCoordinator.pendingPlayDoc {
            return .playlist(doc)
        }
        if let pending = shell.queueCoordinator.pendingFolderPlay {
            return .folder(pending)
        }
        return nil
    }

    /// 播放此資料夾：直接開始播就切到「正在播放」；要確認時等使用者同意
    /// 後才切（確認路徑在對話框裡切）。
    private func playFolderAndShowNowPlaying(id: UUID) {
        Task {
            if await shell.queueCoordinator.playFolder(id: id) { selection = .nowPlaying }
        }
    }

    /// Rename / duplicate / export / delete (shared by sidebar menu and ⋯ menu).
    @ViewBuilder
    func playlistManageItems(id: UUID, name: String) -> some View {
        Button(L10n.tr("ui.e7b016c87f")) { beginRename(id) }
        Button(L10n.tr("ui.b22515831c")) { shell.queueCoordinator.duplicatePlaylist(id: id) }
        Button(L10n.tr("ui.d361aee5c7")) { presentPlaylistExport(id: id) }
            .disabled(isPlaylistEmptyOrUnreadable(id))
        Button(L10n.tr("ui.3240528b83")) { shell.queueCoordinator.exportPlaylistM3U(id: id) }
        Divider()
        Button(L10n.tr("ui.67a77f8fc6"), role: .destructive) {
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
        namingText =
            shell.queueCoordinator.queue.sourceListName.map { L10n.tr("ui.aaf9744f45", "\($0)") }
            ?? ""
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
        case .rename: L10n.tr("AppleMusicWindow.rename")
        case .saveQueue: L10n.tr("AppleMusicWindow.saveQueue")
        case .create, .none: L10n.tr("ui.f3e847e1b4")
        }
    }

    func namingConfirmTitle(_ request: PlaylistNaming) -> String {
        if case .rename = request { return L10n.tr("copy.rename") }
        return L10n.tr("ui.4c3d8db078")
    }

    func namingMessage(_ request: PlaylistNaming) -> String {
        switch request {
        case .create(let items):
            items.isEmpty ? L10n.tr("ui.6e815aafb1") : L10n.tr("ui.fbcd1fd34e", Int64(items.count))
        case .rename: L10n.tr("AppleMusicWindow.rename.2")
        case .saveQueue:
            L10n.tr("AppleMusicWindow.saveQueue.2", Int64(shell.queueCoordinator.queue.queue.count))
        }
    }

    func commitNaming(_ request: PlaylistNaming) {
        switch request {
        case .create(let items):
            let doc = shell.queueCoordinator.createPlaylist(named: namingText, items: items)
            if items.isEmpty { selection = .playlist(doc.id) }
        case .rename(let id):
            if !shell.queueCoordinator.renamePlaylist(id: id, to: namingText) {
                shell.toasts.enqueue(L10n.tr("ui.a5fc05b0b8"))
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
