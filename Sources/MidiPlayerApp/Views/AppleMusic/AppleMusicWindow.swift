// SPDX-License-Identifier: GPL-3.0-or-later
// Apple Music rebuild: main window (macOS 26/27 alignment).
// - Top stays minimal: page title left, 3 round glass buttons + .searchable right.
// - Transport lives in a floating Liquid Glass capsule over the main column.
// - Right side is a permanent plain queue column (no .inspector, no lyrics tab).
// - All track lists support native single/multi-select; export follows selection.

import SwiftUI
import UniformTypeIdentifiers

/// Sidebar destinations (Music-style: Now Playing, library, playlists).
enum AppleMusicSelection: Hashable {
    case nowPlaying
    case recent
    case songs
    case folders
    case standards
    case playlist(UUID)
}

public struct AppleMusicWindow: View {
    @Environment(PlayerViewModel.self) private var shell
    @State private var selection: AppleMusicSelection? = .nowPlaying
    @State private var exportShown = false
    @State private var exportTargets: [ExportTarget] = []
    @State private var exportSkipped = 0
    @State private var soundPopover = false
    @State private var searchText = ""
    @State private var selectedIDs = Set<UUID>()
    @State private var queueSelectedIDs = Set<UUID>()
    @Environment(\.openSettings) private var openSettings
    @Environment(\.openWindow) private var openWindow
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    public init() {}

    public var body: some View {
        NavigationSplitView {
            sidebar
        } detail: {
            HStack(spacing: 0) {
                mainColumn
                Divider()
                queueColumn
            }
        }
        .navigationSplitViewColumnWidth(min: 200, ideal: AppleMusicTokens.sidebarWidth, max: 300)
        .toolbar { toolbar }
        .toolbarBackgroundVisibility(.visible, for: .windowToolbar)
        .searchable(text: $searchText, prompt: "搜尋")
        .onChange(of: selection) { _, _ in
            searchText = ""
            selectedIDs = []
        }
        .sheet(isPresented: $exportShown) {
            ExportView(targets: exportTargets, skipped: exportSkipped)
                .padding(DesignTokens.panelInset)
                .frame(minWidth: 460, minHeight: 380)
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
            Section("資料庫") {
                NavigationLink(value: AppleMusicSelection.recent) {
                    Label("最近加入", systemImage: "clock")
                }
                NavigationLink(value: AppleMusicSelection.songs) {
                    Label("全部歌曲", systemImage: "music.note.list")
                }
                NavigationLink(value: AppleMusicSelection.folders) {
                    Label("資料夾", systemImage: "folder")
                }
                NavigationLink(value: AppleMusicSelection.standards) {
                    Label("MIDI 標準", systemImage: "tag")
                }
            }
            Section("播放清單") {
                ForEach(shell.playlistStore.summaries, id: \.id) { summary in
                    NavigationLink(value: AppleMusicSelection.playlist(summary.id)) {
                        Label(summary.name, systemImage: "music.note")
                    }
                }
            }
        }
        .listStyle(.sidebar)
        .navigationTitle("MIDI Player")
    }

    // MARK: - Detail (main content + permanent queue)

    private var pageTitle: String {
        switch selection ?? .nowPlaying {
        case .nowPlaying: "正在播放"
        case .recent: "最近加入"
        case .songs: "歌曲"
        case .folders: "資料夾"
        case .standards: "MIDI 標準"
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
        switch selection ?? .nowPlaying {
        case .nowPlaying:
            NowPlayingStage()
                .padding(DesignTokens.blockGap)
                .padding(.bottom, 72)
        case .songs:
            libraryList(title: "全部歌曲", entries: shell.library.entries)
        case .recent:
            libraryList(title: "最近加入", entries: recentEntries)
        case .folders:
            librarySections(title: "資料夾", groups: folderGroups)
        case .standards:
            librarySections(title: "MIDI 標準", groups: standardGroups)
        case .playlist(let id):
            playlistDetail(id: id)
        }
    }

    // MARK: - Library index lists (E29 metadata, never queue-backed)

    private var recentEntries: [LibraryEntry] {
        shell.library.entries.sorted { $0.addedAt > $1.addedAt }
    }

    private var folderGroups: [(key: String, entries: [LibraryEntry])] {
        Dictionary(grouping: shell.library.entries, by: \.folderName)
            .sorted { $0.key.localizedStandardCompare($1.key) == .orderedAscending }
            .map { (key: $0.key, entries: $0.value) }
    }

    private var standardGroups: [(key: String, entries: [LibraryEntry])] {
        let order = ["MT-32", "GS", "XG", "GM2", "GM", "待辨識"]
        let grouped = Dictionary(grouping: shell.library.entries, by: \.primaryStandardLabel)
        return order.compactMap { key in
            grouped[key].map { (key: key, entries: $0) }
        }
    }

    private func filteredLibrary(_ entries: [LibraryEntry]) -> [LibraryEntry] {
        guard !query.isEmpty else { return entries }
        return entries.filter {
            $0.item.title.localizedCaseInsensitiveContains(query)
                || $0.folderName.localizedCaseInsensitiveContains(query)
        }
    }

    private func libraryHeader(title: String, count: Int) -> some View {
        HStack {
            Text(title).font(DesignTokens.songTitleFont)
            Spacer()
            if !selectedIDs.isEmpty {
                Text("已選 \(selectedIDs.count) 首")
                    .font(DesignTokens.auxFont)
                    .foregroundStyle(Color.secondary)
            }
            Button("加入檔案／資料夾…") { shell.addLibraryFiles() }
                .buttonStyle(.plain)
                .foregroundStyle(Color.accentColor)
                .controlSize(.small)
        }
        .padding(DesignTokens.panelInset)
    }

    private func libraryList(title: String, entries: [LibraryEntry]) -> some View {
        let items = filteredLibrary(entries)
        return VStack(alignment: .leading, spacing: 0) {
            libraryHeader(title: title, count: entries.count)
            if entries.isEmpty {
                libraryEmptyNote
            } else if items.isEmpty {
                Text(DesignTokens.Copy.noSearchResult)
                    .foregroundStyle(Color.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List(selection: $selectedIDs) {
                    ForEach(items) { entry in
                        LibraryEntryRow(entry: entry, isMissing: shell.library.isMissing(entry))
                            .tag(entry.item.id)
                            .contentShape(Rectangle())
                            .simultaneousGesture(
                                TapGesture(count: 2).onEnded {
                                    Task { await shell.playLibraryEntry(entry) }
                                }
                            )
                    }
                    Color.clear
                        .frame(height: 72)
                        .listRowSeparator(.hidden)
                }
                .listStyle(.inset)
                .contextMenu(forSelectionType: UUID.self) { ids in
                    libraryMenu(ids: ids, in: entries)
                }
            }
        }
    }

    private func librarySections(
        title: String, groups: [(key: String, entries: [LibraryEntry])]
    ) -> some View {
        let all = groups.flatMap(\.entries)
        return VStack(alignment: .leading, spacing: 0) {
            libraryHeader(title: title, count: all.count)
            if all.isEmpty {
                libraryEmptyNote
            } else {
                List(selection: $selectedIDs) {
                    ForEach(groups, id: \.key) { group in
                        let items = filteredLibrary(group.entries)
                        if !items.isEmpty {
                            Section("\(group.key)（\(group.entries.count)）") {
                                ForEach(items) { entry in
                                    LibraryEntryRow(
                                        entry: entry, isMissing: shell.library.isMissing(entry))
                                        .tag(entry.item.id)
                                        .contentShape(Rectangle())
                                        .simultaneousGesture(
                                            TapGesture(count: 2).onEnded {
                                                Task { await shell.playLibraryEntry(entry) }
                                            }
                                        )
                                }
                            }
                        }
                    }
                    Color.clear
                        .frame(height: 72)
                        .listRowSeparator(.hidden)
                }
                .listStyle(.inset)
                .contextMenu(forSelectionType: UUID.self) { ids in
                    libraryMenu(ids: ids, in: all)
                }
            }
        }
    }

    private var libraryEmptyNote: some View {
        VStack(spacing: DesignTokens.space8) {
            Image(systemName: "music.note.list")
                .font(.system(size: DesignTokens.songTitleSize))
                .foregroundStyle(Color.secondary)
                .accessibilityHidden(true)
            Text("資料庫還沒有歌曲")
                .font(DesignTokens.bodyFont)
            Text("用「加入檔案／資料夾…」加入；開啟檔案、加入待播清單或拖放檔案也會自動登錄。只記錄位置，絕不複製檔案。")
                .font(DesignTokens.auxFont)
                .foregroundStyle(Color.secondary)
                .multilineTextAlignment(.center)
        }
        .padding(.horizontal, DesignTokens.space32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// Library right-click menu: export, queue, index-remove (never deletes files).
    @ViewBuilder
    private func libraryMenu(ids: Set<UUID>, in entries: [LibraryEntry]) -> some View {
        let picked = entries.filter { ids.contains($0.item.id) }
        if picked.count == 1, let entry = picked.first {
            Button("播放") { Task { await shell.playLibraryEntry(entry) } }
            Button("匯出為 WAV…") { prepareExport(items: [entry.item]) }
        } else if picked.count > 1 {
            Button("匯出已選的 \(picked.count) 首為 WAV…") {
                prepareExport(items: picked.map(\.item))
            }
        }
        Button("加入待播清單") { shell.appendLibraryEntriesToQueue(picked) }
            .disabled(picked.isEmpty)
        Divider()
        Button("從資料庫移除（不刪檔）", role: .destructive) {
            shell.library.remove(ids: Set(picked.map(\.id)))
        }
        .disabled(picked.isEmpty)
        .help("只從索引移除，磁碟上的原檔不受影響")
    }

    private var query: String {
        searchText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: - Selection-backed lists

    /// Indexed song row: title, source folder, standard badge, mono duration.
    private struct LibraryEntryRow: View {
        let entry: LibraryEntry
        let isMissing: Bool

        var body: some View {
            HStack(alignment: .firstTextBaseline, spacing: DesignTokens.space8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(entry.item.title)
                        .font(DesignTokens.bodyFont)
                        .foregroundStyle(isMissing ? Color.secondary : Color.primary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    HStack(spacing: DesignTokens.space4) {
                        Text(entry.folderName)
                        if entry.primaryStandardLabel != "待辨識" {
                            Text(entry.primaryStandardLabel)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1)
                                .background(Capsule().fill(Color.accentColor.opacity(0.15)))
                        }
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
            }
            .padding(.vertical, DesignTokens.space4)
            .padding(.trailing, DesignTokens.space4)
            .contentShape(Rectangle())
            .accessibilityElement(children: .combine)
            .accessibilityLabel(
                "\(entry.item.title)（\(entry.folderName)，\(entry.primaryStandardLabel)）\(isMissing ? "，找不到檔案" : "")"
            )
        }

        private var clock: String {
            let seconds = entry.durationSeconds ?? entry.item.durationSec
            if let seconds, seconds > 0 { return DesignTokens.Copy.formatClock(seconds) }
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
                HStack {
                    Text(doc.name).font(DesignTokens.songTitleFont)
                    Spacer()
                    if !selectedIDs.isEmpty {
                        Text("已選 \(selectedIDs.count) 首")
                            .font(DesignTokens.auxFont)
                            .foregroundStyle(Color.secondary)
                    }
                }
                .padding(DesignTokens.panelInset)
                List(selection: $selectedIDs) {
                    ForEach(items, id: \.element.id) { offset, item in
                        Text(item.title).font(DesignTokens.bodyFont)
                            .tag(item.id)
                            .contentShape(Rectangle())
                            .simultaneousGesture(
                                TapGesture(count: 2).onEnded {
                                    shell.openList(doc, force: true)
                                    Task { await shell.playQueueItem(at: min(offset, shell.queue.queue.count - 1)) }
                                }
                            )
                    }
                    Color.clear
                        .frame(height: 72)
                        .listRowSeparator(.hidden)
                }
                .listStyle(.inset)
                .contextMenu(forSelectionType: UUID.self) { ids in
                    selectionExportMenu(ids: ids, in: doc.items)
                }
            } else {
                Text("找不到這張清單").foregroundStyle(Color.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    /// Export menu for a right-click selection (single → that song only,
    /// multi → the batch; no need to switch playback first).
    @ViewBuilder
    private func selectionExportMenu(ids: Set<UUID>, in items: [PlaylistItem]) -> some View {
        let picked = items.filter { ids.contains($0.id) }
        if picked.count == 1, let item = picked.first {
            Button("匯出為 WAV…") { prepareExport(items: [item]) }
        } else if picked.count > 1 {
            Button("匯出已選的 \(picked.count) 首為 WAV…") { prepareExport(items: picked) }
        }
    }

    // MARK: - Permanent queue column (only the queue, nothing else)

    private var queueColumn: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: DesignTokens.space8) {
                Text("待播清單")
                    .font(DesignTokens.bodyFont.weight(.semibold))
                Text("\(shell.queue.queue.count) 首")
                    .font(DesignTokens.auxFont)
                    .foregroundStyle(Color.secondary)
                Spacer()
                Button("清空") {
                    Task { await shell.clearQueue() }
                }
                .buttonStyle(.plain)
                .foregroundStyle(shell.queue.queue.isEmpty ? Color.secondary.opacity(0.5) : Color.accentColor)
                .disabled(shell.queue.queue.isEmpty)
            }
            .padding(.horizontal, DesignTokens.space12)
            .padding(.vertical, DesignTokens.space8)
            Divider()
            if shell.queue.queue.isEmpty {
                VStack(spacing: DesignTokens.space8) {
                    Image(systemName: "music.note.list")
                        .foregroundStyle(Color.secondary)
                    Text("沒有待播歌曲")
                        .font(DesignTokens.auxFont)
                        .foregroundStyle(Color.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List(selection: $queueSelectedIDs) {
                    ForEach(Array(shell.queue.queue.enumerated()), id: \.element.id) { index, item in
                        QueueRow(
                            item: item, index: index,
                            isCurrent: shell.queue.currentIndex == index,
                            isMissing: shell.playlistStore.isMissing(item)
                        )
                        .tag(item.id)
                        .contentShape(Rectangle())
                        .simultaneousGesture(
                            TapGesture(count: 2).onEnded {
                                Task { await shell.playQueueItem(at: index) }
                            }
                        )
                    }
                    .onMove { source, destination in
                        shell.moveQueue(from: source, to: destination)
                    }
                    .onDelete { offsets in
                        shell.removeQueue(at: offsets)
                    }
                }
                .listStyle(.plain)
                .contextMenu(forSelectionType: UUID.self) { ids in
                    let picked = shell.queue.queue.filter { ids.contains($0.id) }
                    if picked.count == 1, let item = picked.first,
                       let idx = shell.queue.queue.firstIndex(where: { $0.id == item.id })
                    {
                        Button("播放") { Task { await shell.playQueueItem(at: idx) } }
                        Button("匯出為 WAV…") { prepareExport(items: [item]) }
                    } else if picked.count > 1 {
                        Button("匯出已選的 \(picked.count) 首為 WAV…") { prepareExport(items: picked) }
                    }
                    Divider()
                    Button("從待播清單移除", role: .destructive) {
                        let offsets = IndexSet(picked.compactMap { item in
                            shell.queue.queue.firstIndex(where: { $0.id == item.id })
                        })
                        if !offsets.isEmpty { shell.removeQueue(at: offsets) }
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
                if !midis.isEmpty { shell.appendToQueue(urls: midis) }
            }
            return true
        }
    }

    // MARK: - Export target resolution (toolbar follows selection)

    private func mainItems() -> [PlaylistItem] {
        switch selection ?? .nowPlaying {
        case .nowPlaying: []
        case .songs, .recent, .folders, .standards: shell.library.entries.map(\.item)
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
        return shell.queue.queue.filter { queueSelectedIDs.contains($0.id) }
    }

    private var canExport: Bool {
        !selectedMainItems().isEmpty || !selectedQueueItems().isEmpty
            || shell.hasSong || !mainItems().isEmpty
    }

    private func prepareExport(items: [PlaylistItem]) {
        let (targets, skipped) = ExportTarget.resolve(items: items)
        guard !targets.isEmpty else {
            shell.toasts.enqueue("找不到檔案，已略過 \(skipped) 首")
            return
        }
        exportTargets = targets
        exportSkipped = skipped
        exportShown = true
    }

    private func prepareCurrentSong() {
        guard let url = shell.songMetadata?.url else {
            shell.toasts.enqueue("還沒有載入歌曲")
            return
        }
        exportTargets = [ExportTarget(title: shell.songTitle ?? "MIDI", url: url)]
        exportSkipped = 0
        exportShown = true
    }

    // MARK: - Toolbar (minimal: sound + dynamic export + settings)

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        ToolbarItemGroup(placement: .primaryAction) {
            Button { soundPopover = true } label: {
                Label("音源", systemImage: "speaker.wave.2")
            }
            .buttonStyle(.glass)
            .popover(isPresented: $soundPopover) {
                BackendPicker()
                    .padding(DesignTokens.panelInset)
                    .frame(minWidth: 280)
            }
            Menu {
                let mainSel = selectedMainItems()
                let queueSel = selectedQueueItems()
                let effective = !mainSel.isEmpty ? mainSel : queueSel
                if effective.count == 1, let item = effective.first {
                    Button("匯出「\(item.title)」…") { prepareExport(items: effective) }
                } else if effective.count > 1 {
                    Button("匯出已選的 \(effective.count) 首…") { prepareExport(items: effective) }
                }
                if shell.hasSong {
                    Button("匯出目前曲目…") { prepareCurrentSong() }
                }
                let whole = mainItems()
                if !whole.isEmpty {
                    Divider()
                    Button("匯出整張清單（共 \(whole.count) 首）…") { prepareExport(items: whole) }
                }
            } label: {
                Label("匯出", systemImage: "square.and.arrow.up")
            }
            .disabled(!canExport)
            Button { openSettings() } label: {
                Label("設定", systemImage: "gearshape")
            }
            .buttonStyle(.glass)
        }
    }

    // MARK: - Floating Liquid Glass transport capsule

    @ViewBuilder
    private var bottomCapsule: some View {
        if reduceTransparency {
            capsuleContent
                .padding(.horizontal, DesignTokens.space16)
                .padding(.vertical, DesignTokens.space8)
                .frame(height: 54)
                .background(Capsule().fill(Color(nsColor: .windowBackgroundColor)))
                .overlay(Capsule().strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.5))
                .shadow(color: .black.opacity(0.18), radius: 12, y: 4)
        } else {
            capsuleContent
                .padding(.horizontal, DesignTokens.space16)
                .padding(.vertical, DesignTokens.space8)
                .frame(height: 54)
                .glassEffect(.regular, in: Capsule())
                .shadow(color: .black.opacity(0.18), radius: 12, y: 4)
        }
    }

    /// Single clean row: transport | mini spectrum + title/progress | volume.
    /// No nested .buttonStyle(.glass) inside (plain + hover only).
    private var capsuleContent: some View {
        HStack(spacing: DesignTokens.space12) {
            HStack(spacing: DesignTokens.space4) {
                capsuleButton(icon: "shuffle", selected: shell.queue.shuffleEnabled, label: "隨機") {
                    shell.toggleShuffle()
                }
                capsuleButton(icon: "backward.fill", label: "上一首") {
                    Task { await shell.stepPrevious() }
                }
                Button {
                    Task { await shell.togglePlay() }
                } label: {
                    Image(systemName: shell.isPlaying ? "pause.fill" : "play.fill")
                        .font(.system(size: DesignTokens.secondaryGlyphSize, weight: .semibold))
                        .frame(width: DesignTokens.minHeatSize, height: DesignTokens.minHeatSize)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .disabled(!shell.hasSong && shell.queue.queue.isEmpty && !shell.isPlaying)
                .accessibilityLabel(shell.isPlaying ? DesignTokens.Copy.pause : DesignTokens.Copy.play)
                capsuleButton(icon: "forward.fill", label: "下一首") {
                    Task { await shell.stepNext() }
                }
                let mode = shell.queue.repeatMode
                capsuleButton(
                    icon: mode == .one ? "repeat.1" : "repeat",
                    selected: mode != .off, label: "重複"
                ) {
                    shell.cycleQueueRepeat()
                }
                capsuleButton(icon: "rectangle.on.rectangle", label: "迷你播放器") {
                    openWindow(id: "mini-player")
                }
            }
            Divider().frame(height: 28)
            Button {
                selection = .nowPlaying
            } label: {
                HStack(spacing: DesignTokens.space8) {
                    if shell.hasSong {
                        DotMatrixView(analyzer: shell.analyzer, tint: shell.lcdTint.color)
                            .frame(width: 28, height: 28)
                            .clipShape(RoundedRectangle(cornerRadius: 6))
                            .accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(shell.songTitle ?? "未載入歌曲")
                                .font(DesignTokens.bodyFont)
                                .fontWeight(.semibold)
                                .lineLimit(1)
                            Text(shell.exportBatchStatus ?? DesignTokens.Copy.timeLine(position: shell.displaySeconds, duration: shell.durationSeconds))
                                .font(DesignTokens.auxFont)
                                .foregroundStyle(Color.secondary)
                                .monospacedDigit()
                        }
                        .frame(maxWidth: 220, alignment: .leading)
                        if shell.exportProgress != nil {
                            ProgressView(value: shell.exportProgress)
                                .frame(width: 56)
                                .controlSize(.small)
                                .accessibilityLabel("匯出進度")
                        }
                    } else if shell.exportProgress != nil {
                        // Background batch export with no song loaded (item: 膠囊進度).
                        VStack(alignment: .leading, spacing: 2) {
                            Text("正在匯出 WAV…")
                                .font(DesignTokens.bodyFont)
                                .fontWeight(.semibold)
                                .lineLimit(1)
                            Text(shell.exportBatchStatus ?? "")
                                .font(DesignTokens.auxFont)
                                .foregroundStyle(Color.secondary)
                                .monospacedDigit()
                        }
                        .frame(maxWidth: 220, alignment: .leading)
                        ProgressView(value: shell.exportProgress)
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
            Divider().frame(height: 28)
            CapsuleVolumeControl()
        }
    }

    private func capsuleButton(icon: String, selected: Bool = false, label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: DesignTokens.toolbarGlyphSize, weight: .semibold))
                .foregroundStyle(selected ? DesignTokens.accentAmber : Color.primary)
                .frame(width: DesignTokens.minHeatSize, height: DesignTokens.minHeatSize)
                .contentShape(Circle())
                .opacity(0.9)
        }
        .buttonStyle(.plain)
        .onHover { _ in }
        .accessibilityLabel(label)
    }

    private var fileSheetBinding: Binding<Bool> {
        Binding(
            get: { shell.fileSheetShown },
            set: { shell.fileSheetShown = $0 }
        )
    }
}

/// Compact capsule volume (plain slider wired to setMasterGain).
private struct CapsuleVolumeControl: View {
    @Environment(PlayerViewModel.self) private var shell
    @State private var gain = 0.0
    @State private var task: Task<Void, Never>?

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: "speaker.wave.2.fill")
                .font(.system(size: 13))
                .foregroundStyle(Color.secondary)
                .accessibilityHidden(true)
            Slider(value: $gain, in: -60...6)
                .frame(width: 72)
                .controlSize(.small)
                .accessibilityLabel("音量")
        }
        .onAppear { gain = shell.settings.masterGainDB }
        .onChange(of: gain) { _, value in
            task?.cancel()
            task = Task {
                do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
                await shell.setMasterGain(value)
            }
        }
    }
}
