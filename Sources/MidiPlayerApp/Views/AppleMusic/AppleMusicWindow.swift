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
    @State private var selection: AppleMusicSelection? = .nowPlaying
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
    @Environment(\.openWindow) private var openWindow
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorScheme) private var colorScheme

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
                Divider()
                queueColumn
            }
        }
        .environment(\.midiUIActive, shell.uiActive)
        .navigationSplitViewColumnWidth(min: 200, ideal: AppleMusicTokens.sidebarWidth, max: 300)
        .toolbar { toolbar }
        .toolbarBackgroundVisibility(.visible, for: .windowToolbar)
        .searchable(text: $searchText, prompt: "搜尋播放清單或曲目")
        .onChange(of: selection) { _, _ in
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
            // Picking anything else by hand ends the highlight immediately.
            if let highlight = highlightedTrack, ids != [highlight.itemID] {
                clearHighlight(animated: true)
            }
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
                    }
                    .buttonStyle(.borderless)
                    .help("新增播放清單")
                    .accessibilityLabel("新增播放清單")
                }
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
            playlistSearchResultsView
        } else {
            pageContent
        }
    }

    @ViewBuilder
    private var pageContent: some View {
        switch selection ?? .nowPlaying {
        case .nowPlaying:
            NowPlayingStage()
                .padding(DesignTokens.blockGap)
        case .synth(let category):
            synthCategoryView(category)
        case .playlist(let id):
            playlistDetail(id: id)
        }
    }

    // MARK: - 合成器種類 (songs of saved playlists + queue, by detected standard)

    private func filteredSynth(_ entries: [SynthTrackEntry]) -> [SynthTrackEntry] {
        guard !query.isEmpty else { return entries }
        return entries.filter { entry in
            entry.item.title.localizedCaseInsensitiveContains(query)
                || entry.folderName.localizedCaseInsensitiveContains(query)
                || entry.sourceNames.contains { $0.localizedCaseInsensitiveContains(query) }
        }
    }

    private func synthHeader(_ category: SynthCategory, entries: [SynthTrackEntry]) -> some View {
        HStack(spacing: DesignTokens.space12) {
            Image(systemName: category.symbolName)
                .font(.system(size: DesignTokens.songTitleSize))
                .foregroundStyle(Color.accentColor)
                .frame(width: 32)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(category.title).font(DesignTokens.songTitleFont)
                Text("\(category.detail) · \(entries.count) 首")
                    .font(DesignTokens.auxFont)
                    .foregroundStyle(Color.secondary)
                    .lineLimit(1)
            }
            Spacer()
            if !selectedIDs.isEmpty {
                Text("已選 \(selectedIDs.count) 首")
                    .font(DesignTokens.auxFont)
                    .foregroundStyle(Color.secondary)
            }
            if !entries.isEmpty {
                Button("全部加入待播") { shell.appendSynthEntriesToQueue(entries) }
                    .buttonStyle(.plain)
                    .foregroundStyle(Color.accentColor)
                    .controlSize(.small)
            }
            Button("重新偵測") { shell.reinspectSynthTracks(entries) }
                .buttonStyle(.plain)
                .foregroundStyle(entries.isEmpty ? Color.secondary.opacity(0.5) : Color.accentColor)
                .controlSize(.small)
                .disabled(entries.isEmpty)
                .help("重新讀取這些檔案，更新合成器種類")
        }
        .padding(DesignTokens.panelInset)
    }

    private func synthCategoryView(_ category: SynthCategory) -> some View {
        let entries = shell.synthEntries(for: category)
        let shown = filteredSynth(entries)
        return VStack(alignment: .leading, spacing: 0) {
            synthHeader(category, entries: entries)
            if entries.isEmpty {
                synthEmptyNote(category)
            } else if shown.isEmpty {
                Text(DesignTokens.Copy.noSearchResult)
                    .foregroundStyle(Color.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List(selection: $selectedIDs) {
                    ForEach(shown) { entry in
                        SynthTrackRow(
                            entry: entry, isMissing: shell.playlistStore.isMissing(entry.item),
                            standardOverride: shell.standardOverride(for: entry.item)
                        )
                        .tag(entry.id)
                        .contentShape(Rectangle())
                        .simultaneousGesture(
                            TapGesture(count: 2).onEnded {
                                Task { await shell.playSynthEntry(entry) }
                            }
                        )
                    }
                    Color.clear
                        .frame(height: 72)
                        .listRowSeparator(.hidden)
                }
                .listStyle(.inset)
                .contextMenu(forSelectionType: UUID.self) { ids in
                    synthMenu(ids: ids, in: entries)
                }
            }
        }
    }

    private func synthEmptyNote(_ category: SynthCategory) -> some View {
        VStack(spacing: DesignTokens.space8) {
            Image(systemName: category.symbolName)
                .font(.system(size: DesignTokens.songTitleSize))
                .foregroundStyle(Color.secondary)
                .accessibilityHidden(true)
            if category == .unidentified {
                Text("沒有待辨識的曲目")
                    .font(DesignTokens.bodyFont)
                Text("所有曲目都已偵測完成。")
                    .font(DesignTokens.auxFont)
                    .foregroundStyle(Color.secondary)
            } else {
                Text("沒有 \(category.title) 曲目")
                    .font(DesignTokens.bodyFont)
                Text("目前播放清單與待播清單中沒有 \(category.title) 曲目。將 MIDI 加入待播清單或播放清單後，會自動偵測合成器種類。")
                    .font(DesignTokens.auxFont)
                    .foregroundStyle(Color.secondary)
                    .multilineTextAlignment(.center)
            }
        }
        .padding(.horizontal, DesignTokens.space32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// Category right-click menu: play, queue, export (never deletes files).
    @ViewBuilder
    private func synthMenu(ids: Set<UUID>, in entries: [SynthTrackEntry]) -> some View {
        let picked = entries.filter { ids.contains($0.id) }
        if picked.count == 1, let entry = picked.first {
            Button("播放") { Task { await shell.playSynthEntry(entry) } }
            Button("匯出…") { prepareExport(items: [entry.item]) }
        } else if picked.count > 1 {
            Button("匯出已選的 \(picked.count) 首…") {
                prepareExport(items: picked.map(\.item))
            }
        }
        standardOverrideMenu(for: picked.map(\.item))
        Button("加入待播清單") { shell.appendSynthEntriesToQueue(picked) }
            .disabled(picked.isEmpty)
        addToPlaylistMenu(picked.map(\.item))
    }

    private var query: String {
        searchText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: - Selection-backed lists

    /// Category song row: synth icon, title, source lists + folder, mono duration.
    private struct SynthTrackRow: View {
        let entry: SynthTrackEntry
        let isMissing: Bool
        let standardOverride: MIDIStandard?

        var body: some View {
            HStack(alignment: .center, spacing: DesignTokens.space8) {
                HStack(spacing: 2) {
                    Image(systemName: entry.category.symbolName)
                    if standardOverride != nil {
                        Image(systemName: "pin.fill").font(.system(size: 8))
                    }
                }
                .foregroundStyle(
                    standardOverride == nil ? Color.secondary : DesignTokens.accentAmber
                )
                .frame(width: 20)
                .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(entry.item.title)
                        .font(DesignTokens.bodyFont)
                        .foregroundStyle(isMissing ? Color.secondary : Color.primary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    HStack(spacing: DesignTokens.space4) {
                        Text(entry.sourceNames.joined(separator: "、"))
                        Text("·")
                        Text(entry.folderName)
                        if isMissing {
                            Text(DesignTokens.Copy.missingFile)
                        }
                    }
                    .font(DesignTokens.auxFont)
                    .foregroundStyle(Color.secondary)
                    .lineLimit(1)
                }
                Spacer(minLength: DesignTokens.space4)
                Text(clock)
                    .font(DesignTokens.auxFont)
                    .monospacedDigit()
                    .foregroundStyle(Color.secondary)
                    .frame(width: 48, alignment: .trailing)
            }
            .padding(.vertical, DesignTokens.space4)
            .padding(.trailing, DesignTokens.space4)
            .contentShape(Rectangle())
            .accessibilityElement(children: .combine)
            .accessibilityLabel(
                "\(entry.item.title)（\(entry.category.title)，\(entry.sourceNames.joined(separator: "、"))）\(isMissing ? "，找不到檔案" : "")"
            )
        }

        private var clock: String {
            if let seconds = entry.durationSeconds, seconds > 0 {
                return DesignTokens.Copy.formatClock(seconds)
            }
            return "--:--"
        }
    }

    private func playlistDetail(id: UUID) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            if let doc = shell.playlistStore.loadDocument(id: id) {
                let items: [(offset: Int, element: PlaylistItem)] = {
                    let all = Array(doc.items.enumerated())
                    guard !query.isEmpty else { return all }
                    return all.filter { $0.element.title.localizedCaseInsensitiveContains(query) }
                }()
                playlistHeader(doc)
                if doc.items.isEmpty {
                    playlistEmptyState(id: id)
                } else if items.isEmpty {
                    Text(DesignTokens.Copy.noSearchResult)
                        .foregroundStyle(Color.secondary)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ScrollViewReader { proxy in
                        let durationOf = shell.library.durationLookup()
                        List(selection: $selectedIDs) {
                            ForEach(items, id: \.element.id) { offset, item in
                                let isHighlighted =
                                    highlightedTrack
                                    == HighlightedPlaylistTrack(playlistID: id, itemID: item.id)
                                HStack(spacing: DesignTokens.space8) {
                                    Text(item.title).font(DesignTokens.bodyFont)
                                        .lineLimit(1)
                                    Spacer(minLength: DesignTokens.space4)
                                    let category = shell.synthCategory(for: item)
                                    let chosenStandard = shell.standardOverride(for: item)
                                    HStack(spacing: 3) {
                                        if chosenStandard != nil {
                                            Image(systemName: "pin.fill")
                                                .font(.system(size: 8))
                                                .accessibilityHidden(true)
                                        }
                                        Label(category.title, systemImage: category.symbolName)
                                            .labelStyle(.titleAndIcon)
                                    }
                                    .font(DesignTokens.auxFont)
                                    .foregroundStyle(
                                        chosenStandard == nil
                                            ? Color.secondary : DesignTokens.accentAmber
                                    )
                                    .help(
                                        chosenStandard.map {
                                            "已指定 \(displayName(for: $0))，重新偵測不會清除"
                                        } ?? category.detail)
                                    Text(
                                        (item.durationSec ?? durationOf(item)).flatMap {
                                            $0 > 0 ? DesignTokens.Copy.formatClock($0) : nil
                                        } ?? "--:--"
                                    )
                                    .font(DesignTokens.auxFont)
                                    .monospacedDigit()
                                    .foregroundStyle(Color.secondary)
                                    .frame(width: 44, alignment: .trailing)
                                }
                                .tag(item.id)
                                .contentShape(Rectangle())
                                .overlay(alignment: .leading) {
                                    if isHighlighted {
                                        Capsule().fill(Color.accentColor).frame(width: 3)
                                            .padding(.vertical, 1).offset(x: -6)
                                    }
                                }
                                .listRowBackground(
                                    isHighlighted
                                        ? RoundedRectangle(cornerRadius: 6)
                                            .fill(Color.accentColor.opacity(0.22)).padding(
                                                .horizontal, 4)
                                        : nil
                                )
                                .simultaneousGesture(
                                    TapGesture(count: 2).onEnded {
                                        if shell.queueCoordinator.requestPlayPlaylistTrack(doc, at: offset) {
                                            pendingTrackPlay = PendingTrackPlay(
                                                doc: doc, index: offset, item: item)
                                        }
                                    }
                                )
                            }
                            // Reordering only makes sense on the unfiltered list.
                            .onMove(
                                perform: query.isEmpty
                                    ? { source, destination in
                                        shell.queueCoordinator.movePlaylistItems(
                                            from: source, to: destination, in: id)
                                    }
                                    : nil)
                            Color.clear
                                .frame(height: 72)
                                .listRowSeparator(.hidden)
                        }
                        .listStyle(.inset)
                        .onDeleteCommand { removeSelected(from: doc) }
                        .contextMenu(forSelectionType: UUID.self) { ids in
                            playlistItemMenu(ids: ids, in: doc)
                        }
                        .onChange(of: highlightedTrack, initial: true) { _, target in
                            guard let target, target.playlistID == id else { return }
                            Task { @MainActor in
                                // Let the list lay out its rows before scrolling.
                                try? await Task.sleep(for: .milliseconds(120))
                                withAnimation(.easeInOut(duration: 0.25)) {
                                    proxy.scrollTo(target.itemID, anchor: .center)
                                }
                            }
                        }
                    }
                }
            } else {
                Text("找不到這張清單").foregroundStyle(Color.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .overlay {
            if dropTargetID == id {
                RoundedRectangle(cornerRadius: 8)
                    .strokeBorder(Color.accentColor, lineWidth: 2)
                    .padding(4)
                    .allowsHitTesting(false)
            }
        }
        .onDrop(of: [.fileURL], isTargeted: dropBinding(for: id)) { providers in
            handlePlaylistDrop(providers, listID: id)
        }
    }

    private func playlistHeader(_ doc: PlaylistDocument) -> some View {
        HStack(spacing: DesignTokens.space8) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: DesignTokens.space8) {
                    Text(doc.name)
                        .font(DesignTokens.songTitleFont)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Button {
                        beginRename(doc.id)
                    } label: {
                        Image(systemName: "pencil")
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(Color.secondary)
                    .help("重新命名播放清單")
                    .accessibilityLabel("重新命名播放清單")
                }
                Text("\(doc.items.count) 首")
                    .font(DesignTokens.auxFont)
                    .foregroundStyle(Color.secondary)
            }
            Spacer(minLength: DesignTokens.space8)
            if !selectedIDs.isEmpty {
                Text("已選 \(selectedIDs.count) 首")
                    .font(DesignTokens.auxFont)
                    .foregroundStyle(Color.secondary)
                    .lineLimit(1)
                    .fixedSize()
            }
            Button {
                shell.queueCoordinator.pickFilesForPlaylist(listID: doc.id)
            } label: {
                Image(systemName: "plus")
            }
            .help("新增曲目…")
            .accessibilityLabel("新增曲目")
            Button {
                playPlaylistAndShowNowPlaying(id: doc.id)
            } label: {
                Image(systemName: "play.fill")
            }
            .disabled(doc.items.isEmpty)
            .help("播放此清單")
            .accessibilityLabel("播放")
            Button {
                shell.queueCoordinator.appendListToQueue(id: doc.id)
            } label: {
                Image(systemName: "text.badge.plus")
            }
            .disabled(doc.items.isEmpty)
            .help("加入待播清單")
            .accessibilityLabel("加入待播")
            Menu {
                playlistManageItems(id: doc.id, name: doc.name)
            } label: {
                Image(systemName: "ellipsis")
            }
            .menuIndicator(.hidden)
            .fixedSize()
            .help("更多")
            .accessibilityLabel("更多")
        }
        .buttonStyle(.bordered)
        .controlSize(.regular)
        .padding(DesignTokens.panelInset)
    }

    private func playlistEmptyState(id: UUID) -> some View {
        VStack(spacing: DesignTokens.space12) {
            Image(systemName: "music.note.list")
                .font(.system(size: DesignTokens.songTitleSize))
                .foregroundStyle(Color.secondary)
                .accessibilityHidden(true)
            Text("這張播放清單還沒有曲目。可將 MIDI 檔案拖放到這裡，或點擊下方按鈕加入。")
                .font(DesignTokens.bodyFont)
                .foregroundStyle(Color.secondary)
                .multilineTextAlignment(.center)
            Button("新增曲目…") { shell.queueCoordinator.pickFilesForPlaylist(listID: id) }
                .buttonStyle(.borderedProminent)
        }
        .padding(.horizontal, DesignTokens.space32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// Right-click menu on playlist songs (blank area → 新增曲目…). Removing
    /// only edits the list; MIDI files on disk stay.
    @ViewBuilder
    private func playlistItemMenu(ids: Set<UUID>, in doc: PlaylistDocument) -> some View {
        let picked = doc.items.filter { ids.contains($0.id) }
        if picked.isEmpty {
            Button("新增曲目…") { shell.queueCoordinator.pickFilesForPlaylist(listID: doc.id) }
        } else {
            if picked.count == 1, let item = picked.first,
                let index = doc.items.firstIndex(where: { $0.id == item.id })
            {
                Button("播放") {
                    shell.queueCoordinator.openList(doc, force: true)
                    Task { await shell.queueCoordinator.playQueueItem(at: min(index, shell.queueCoordinator.queue.queue.count - 1)) }
                }
            }
            standardOverrideMenu(for: picked)
            Button("加入待播清單") { shell.queueCoordinator.appendItemsToQueue(picked) }
            addToPlaylistMenu(picked, excluding: doc.id, title: "加入到其他播放清單")
            Divider()
            if picked.count == 1, let item = picked.first {
                Button("匯出…") { prepareExport(items: [item]) }
            } else {
                Button("匯出已選的 \(picked.count) 首…") { prepareExport(items: picked) }
            }
            Divider()
            Button("從此播放清單移除", role: .destructive) {
                shell.queueCoordinator.removeItemsFromPlaylist(ids: Set(picked.map(\.id)), listID: doc.id)
                selectedIDs.subtract(picked.map(\.id))
            }
        }
    }

    /// 指定音源種類 ▸（多選批次；不用先播放）。
    @ViewBuilder
    private func standardOverrideMenu(for items: [PlaylistItem]) -> some View {
        let values = items.map { shell.standardOverride(for: $0) }
        let same = values.dropFirst().allSatisfy { $0 == values.first }
        let current: MIDIStandard? = same ? (values.first ?? nil) : nil
        SongStandardMenu(
            currentStandard: current,
            mixed: !same,
            detectedStandard: nil,
            action: { standard in shell.setStandardOverride(standard, for: items) }
        )
    }

    private func removeSelected(from doc: PlaylistDocument) {
        let ids = selectedIDs.intersection(doc.items.map(\.id))
        guard !ids.isEmpty else { return }
        shell.queueCoordinator.removeItemsFromPlaylist(ids: ids, listID: doc.id)
        selectedIDs.subtract(ids)
    }

    /// Export menu for a right-click selection (single → that song only,
    /// multi → the batch; no need to switch playback first).
    @ViewBuilder
    private func selectionExportMenu(ids: Set<UUID>, in items: [PlaylistItem]) -> some View {
        let picked = items.filter { ids.contains($0.id) }
        if picked.count == 1, let item = picked.first {
            Button("匯出…") { prepareExport(items: [item]) }
        } else if picked.count > 1 {
            Button("匯出已選的 \(picked.count) 首…") { prepareExport(items: picked) }
        }
    }

    // MARK: - Permanent queue column (only the queue, nothing else)

    @ViewBuilder
    private func autoSortOption(_ title: String, _ mode: QueueAutoSort) -> some View {
        Button {
            shell.queueCoordinator.setQueueAutoSort(mode)
        } label: {
            if shell.settings.queueAutoSort == mode {
                Label(title, systemImage: "checkmark")
            } else {
                Text(title)
            }
        }
    }

    private var queueColumn: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: DesignTokens.space8) {
                Text("待播清單")
                    .font(DesignTokens.bodyFont.weight(.semibold))
                Text("\(shell.queueCoordinator.queue.queue.count) 首")
                    .font(DesignTokens.auxFont)
                    .foregroundStyle(Color.secondary)
                Spacer()
                Button {
                    beginSaveQueue()
                } label: {
                    Image(systemName: "text.badge.plus")
                }
                .buttonStyle(.plain)
                .foregroundStyle(
                    shell.queueCoordinator.queue.queue.isEmpty ? Color.secondary.opacity(0.5) : Color.accentColor
                )
                .disabled(shell.queueCoordinator.queue.queue.isEmpty)
                .help("將待播清單存成播放清單…")
                .accessibilityLabel("存成播放清單")
                Menu {
                    Button("依名稱 A → Z") { shell.queueCoordinator.sortQueue(ascending: true) }
                        .disabled(shell.queueCoordinator.queue.queue.count < 2)
                    Button("依名稱 Z → A") { shell.queueCoordinator.sortQueue(ascending: false) }
                        .disabled(shell.queueCoordinator.queue.queue.count < 2)
                    Divider()
                    Section("新增檔案後自動排序") {
                        autoSortOption("A → Z（預設）", .ascending)
                        autoSortOption("Z → A", .descending)
                        autoSortOption("不自動排序", .off)
                    }
                } label: {
                    Label("排序", systemImage: "arrow.up.arrow.down")
                        .labelStyle(.iconOnly)
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .help("排序待播清單")
                Button("清空") {
                    Task { await shell.queueCoordinator.clearQueue() }
                }
                .buttonStyle(.plain)
                .foregroundStyle(
                    shell.queueCoordinator.queue.queue.isEmpty ? Color.secondary.opacity(0.5) : Color.accentColor
                )
                .disabled(shell.queueCoordinator.queue.queue.isEmpty)
            }
            .padding(.horizontal, DesignTokens.space12)
            .padding(.vertical, DesignTokens.space8)
            Divider()
            if shell.queueCoordinator.queue.queue.isEmpty {
                VStack(spacing: DesignTokens.space8) {
                    Image(systemName: "music.note.list")
                        .foregroundStyle(Color.secondary)
                    Text("沒有待播歌曲")
                        .font(DesignTokens.auxFont)
                        .foregroundStyle(Color.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                let durationOf = shell.library.durationLookup()
                List(selection: $queueSelectedIDs) {
                    ForEach(Array(shell.queueCoordinator.queue.queue.enumerated()), id: \.element.id) {
                        index, item in
                        QueueRow(
                            item: item, index: index,
                            isCurrent: shell.queueCoordinator.queue.currentIndex == index,
                            isMissing: shell.playlistStore.isMissing(item),
                            scannedDuration: durationOf(item)
                        )
                        .tag(item.id)
                        .contentShape(Rectangle())
                        .simultaneousGesture(
                            TapGesture(count: 2).onEnded {
                                Task { await shell.queueCoordinator.playQueueItem(at: index) }
                            }
                        )
                    }
                    .onMove { source, destination in
                        shell.queueCoordinator.moveQueue(from: source, to: destination)
                    }
                    .onDelete { offsets in
                        shell.queueCoordinator.removeQueue(at: offsets)
                    }
                }
                .listStyle(.plain)
                .contextMenu(forSelectionType: UUID.self) { ids in
                    let picked = shell.queueCoordinator.queue.queue.filter { ids.contains($0.id) }
                    if picked.count == 1, let item = picked.first,
                        let idx = shell.queueCoordinator.queue.queue.firstIndex(where: { $0.id == item.id })
                    {
                        Button("播放") { Task { await shell.queueCoordinator.playQueueItem(at: idx) } }
                        Button("匯出…") { prepareExport(items: [item]) }
                    } else if picked.count > 1 {
                        Button("匯出已選的 \(picked.count) 首…") { prepareExport(items: picked) }
                    }
                    addToPlaylistMenu(picked)
                    Divider()
                    Button("從待播清單移除", role: .destructive) {
                        let offsets = IndexSet(
                            picked.compactMap { item in
                                shell.queueCoordinator.queue.queue.firstIndex(where: { $0.id == item.id })
                            })
                        if !offsets.isEmpty { shell.queueCoordinator.removeQueue(at: offsets) }
                    }
                    .disabled(picked.isEmpty)
                }
            }
        }
        .frame(width: 270)
        .onDrop(of: [.fileURL], isTargeted: nil) { providers in
            Task {
                let urls = await MIDIFileIntake.urls(from: providers)
                let midis = MIDIFileIntake.midiFiles(in: urls)
                if !midis.isEmpty { shell.queueCoordinator.appendToQueue(urls: midis) }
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

/// Transport capsule isolated from `AppleMusicWindow.body`: it alone reads the
/// 30 Hz playhead / playing state, so the sidebar and queue are not invalidated
/// on every tick.
private struct TransportCapsule: View {
    @Environment(PlayerViewModel.self) private var shell
    @Environment(\.openWindow) private var openWindow
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    let showNowPlaying: () -> Void

    var body: some View {
        let dark = colorScheme == .dark
        if reduceTransparency {
            capsuleContent
                .padding(.horizontal, DesignTokens.space16)
                .padding(.vertical, DesignTokens.space8)
                .frame(height: 54)
                .background(
                    Capsule().fill(
                        dark
                            ? AnyShapeStyle(Color.white.opacity(0.12))
                            : AnyShapeStyle(Color(nsColor: .controlBackgroundColor)))
                )
                .overlay(Capsule().strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.5))
                .shadow(color: .black.opacity(dark ? 0.22 : 0.08), radius: 14, y: 4)
        } else {
            capsuleContent
                .padding(.horizontal, DesignTokens.space16)
                .padding(.vertical, DesignTokens.space8)
                .frame(height: 54)
                .glassEffect(
                    .regular.tint(.white.opacity(dark ? 0.14 : 0.32)), in: Capsule()
                )
                .overlay(
                    Capsule().strokeBorder(
                        .white.opacity(dark ? 0.18 : 0.55), lineWidth: 0.75)
                )
                .shadow(color: .black.opacity(dark ? 0.22 : 0.08), radius: 14, y: 4)
        }
    }

    /// Soft transport glyph colours (never full-strength black/white).
    private var transportTint: Color {
        Color.primary.opacity(colorScheme == .dark ? 0.86 : 0.68)
    }

    /// Single clean row: transport | mini spectrum + title/progress | volume.
    /// No nested .buttonStyle(.glass) inside (plain + hover only).
    private var capsuleContent: some View {
        HStack(spacing: DesignTokens.space12) {
            HStack(spacing: DesignTokens.space4) {
                capsuleButton(icon: "shuffle", selected: shell.queueCoordinator.queue.shuffleEnabled, label: "隨機") {
                    shell.queueCoordinator.toggleShuffle()
                }
                capsuleButton(icon: "backward.fill", tint: transportTint, label: "上一首") {
                    Task { await shell.queueCoordinator.stepPrevious() }
                }
                Button {
                    Task { await shell.transport.togglePlay() }
                } label: {
                    Image(systemName: shell.transport.isPlaying ? "pause.fill" : "play.fill")
                        .font(.system(size: DesignTokens.secondaryGlyphSize, weight: .semibold))
                        .frame(width: DesignTokens.minHeatSize, height: DesignTokens.minHeatSize)
                        .foregroundStyle(transportTint)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .disabled(!shell.hasSong && shell.queueCoordinator.queue.queue.isEmpty && !shell.transport.isPlaying)
                .accessibilityLabel(
                    shell.transport.isPlaying ? DesignTokens.Copy.pause : DesignTokens.Copy.play)
                capsuleButton(icon: "forward.fill", tint: transportTint, label: "下一首") {
                    Task { await shell.queueCoordinator.stepNext() }
                }
                let mode = shell.queueCoordinator.queue.repeatMode
                capsuleButton(
                    icon: mode == .one ? "repeat.1" : "repeat",
                    selected: mode != .off, label: "重複"
                ) {
                    shell.queueCoordinator.cycleQueueRepeat()
                }
                capsuleButton(icon: "rectangle.on.rectangle", label: "迷你播放器") {
                    MiniPlayerMode.enter(openWindow: openWindow)
                }
            }
            Button {
                showNowPlaying()
            } label: {
                HStack(spacing: DesignTokens.space8) {
                    if shell.hasSong {
                        VStack(alignment: .leading, spacing: 2) {
                            MarqueeLabel(
                                text: shell.songTitle ?? "未載入歌曲",
                                font: DesignTokens.bodyFont.weight(.semibold))
                            Text(
                                shell.exports.exportBatchStatus
                                    ?? DesignTokens.Copy.timeLine(
                                        position: shell.displaySeconds,
                                        duration: shell.durationSeconds)
                            )
                            .font(DesignTokens.auxFont)
                            .foregroundStyle(Color.secondary)
                            .monospacedDigit()
                        }
                        .frame(maxWidth: 220, alignment: .leading)
                        if shell.exports.exportProgress != nil {
                            ProgressView(value: shell.exports.exportProgress)
                                .frame(width: 56)
                                .controlSize(.small)
                                .accessibilityLabel("匯出進度")
                        }
                    } else if shell.exports.exportProgress != nil {
                        // Background batch export with no song loaded (item: 膠囊進度).
                        VStack(alignment: .leading, spacing: 2) {
                            Text("正在匯出 \(shell.exports.exportFormatLabel ?? "音訊")…")
                                .font(DesignTokens.bodyFont)
                                .fontWeight(.semibold)
                                .lineLimit(1)
                            Text(shell.exports.exportBatchStatus ?? "")
                                .font(DesignTokens.auxFont)
                                .foregroundStyle(Color.secondary)
                                .monospacedDigit()
                        }
                        .frame(maxWidth: 220, alignment: .leading)
                        ProgressView(value: shell.exports.exportProgress)
                            .frame(width: 56)
                            .controlSize(.small)
                            .accessibilityLabel("匯出進度")
                    } else {
                        Image(systemName: "music.note")
                            .foregroundStyle(Color.secondary)
                            .frame(maxWidth: .infinity)
                    }
                }
                .frame(minWidth: 160, maxWidth: 300)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .keyboardShortcut("1", modifiers: .command)
            .accessibilityLabel("回到正在播放")
            CapsuleVolumeControl()
        }
    }

    private func capsuleButton(
        icon: String, selected: Bool = false, tint: Color? = nil, label: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: DesignTokens.toolbarGlyphSize, weight: .semibold))
                .foregroundStyle(
                    selected ? DesignTokens.accentAmber : (tint ?? Color.primary.opacity(0.45))
                )
                .frame(width: DesignTokens.minHeatSize, height: DesignTokens.minHeatSize)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .onHover { _ in }
        .accessibilityLabel(label)
    }
}

/// Compact capsule volume (plain slider wired to setMasterGain).
private struct CapsuleVolumeControl: View {
    @Environment(PlayerViewModel.self) private var shell
    @State private var gain = 0.0

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: "speaker.wave.2.fill")
                .font(.system(size: 13))
                .foregroundStyle(Color.primary.opacity(0.65))
                .accessibilityHidden(true)
            Slider(value: $gain, in: -60...6)
                .frame(width: 72)
                .controlSize(.small)
                .accessibilityLabel("音量")
        }
        .onAppear { gain = shell.settings.masterGainDB }
        .onChange(of: gain) { _, value in
            shell.scheduleMasterGain(value)
        }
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

    /// 加入播放清單 ▸ existing lists, then 新建播放清單並加入….
    @ViewBuilder
    func addToPlaylistMenu(
        _ items: [PlaylistItem], excluding: UUID? = nil, title: String = "加入播放清單"
    ) -> some View {
        if !items.isEmpty {
            let targets = shell.playlistStore.summaries.filter {
                $0.id != excluding && !$0.isUnreadable && !$0.needsUpdate
            }
            Menu(title) {
                ForEach(targets, id: \.id) { summary in
                    Button(summary.name) { shell.queueCoordinator.addItemsToPlaylist(items, listID: summary.id) }
                }
                if !targets.isEmpty { Divider() }
                Button("新建播放清單並加入…") { beginCreate(items: items) }
            }
        }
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

    var playlistSearchResultsView: some View {
        let result = PlaylistSearchEngine.search(query: query, in: searchDocuments)
        return Group {
            if result.isEmpty {
                VStack(spacing: DesignTokens.space8) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: DesignTokens.songTitleSize))
                        .foregroundStyle(Color.secondary)
                        .accessibilityHidden(true)
                    Text("在播放清單中找不到「\(query)」")
                        .font(DesignTokens.bodyFont)
                    Text("此搜尋涵蓋所有播放清單名稱與清單內的曲目")
                        .font(DesignTokens.auxFont)
                        .foregroundStyle(Color.secondary)
                }
                .multilineTextAlignment(.center)
                .padding(.horizontal, DesignTokens.space32)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List {
                    if !result.playlists.isEmpty {
                        Section("播放清單（\(result.playlists.count)）") {
                            ForEach(result.playlists) { match in
                                Button {
                                    searchText = ""
                                    selection = .playlist(match.id)
                                } label: {
                                    HStack(spacing: DesignTokens.space8) {
                                        Image(systemName: "music.note.list")
                                            .foregroundStyle(Color.accentColor)
                                            .frame(width: 20)
                                            .accessibilityHidden(true)
                                        Text(match.name).font(DesignTokens.bodyFont)
                                            .lineLimit(1)
                                        Spacer(minLength: DesignTokens.space4)
                                        Text("\(match.trackCount) 首")
                                            .font(DesignTokens.auxFont)
                                            .monospacedDigit()
                                            .foregroundStyle(Color.secondary)
                                    }
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel("播放清單 \(match.name)，\(match.trackCount) 首")
                            }
                        }
                    }
                    if !result.tracks.isEmpty {
                        Section("播放清單內的曲目（\(result.tracks.count)）") {
                            ForEach(result.tracks) { match in
                                let category = shell.synthCategory(for: match.item)
                                Button {
                                    jumpToSearchResult(
                                        playlistID: match.playlistID, itemID: match.item.id)
                                } label: {
                                    HStack(spacing: DesignTokens.space8) {
                                        Image(systemName: "music.note")
                                            .foregroundStyle(Color.secondary)
                                            .frame(width: 20)
                                            .accessibilityHidden(true)
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(match.item.title).font(DesignTokens.bodyFont)
                                                .lineLimit(1)
                                            Text("位於「\(match.playlistName)」")
                                                .font(DesignTokens.auxFont)
                                                .foregroundStyle(Color.secondary)
                                                .lineLimit(1)
                                        }
                                        Spacer(minLength: DesignTokens.space4)
                                        Label(category.title, systemImage: category.symbolName)
                                            .font(DesignTokens.auxFont)
                                            .foregroundStyle(Color.secondary)
                                            .help(category.detail)
                                        Text(
                                            match.item.durationSec.flatMap {
                                                $0 > 0 ? DesignTokens.Copy.formatClock($0) : nil
                                            } ?? "--:--"
                                        )
                                        .font(DesignTokens.auxFont)
                                        .monospacedDigit()
                                        .foregroundStyle(Color.secondary)
                                        .frame(width: 44, alignment: .trailing)
                                    }
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel("\(match.item.title)，位於 \(match.playlistName)")
                            }
                        }
                    }
                    // Keep the last rows clear of the floating player capsule.
                    Color.clear.frame(height: 72).listRowSeparator(.hidden)
                }
                .listStyle(.inset)
            }
        }
    }
}

/// 播放清單內雙擊曲目、等使用者選擇如何處理待播清單的請求。
private struct PendingTrackPlay {
    let doc: PlaylistDocument
    let index: Int
    let item: PlaylistItem
}
