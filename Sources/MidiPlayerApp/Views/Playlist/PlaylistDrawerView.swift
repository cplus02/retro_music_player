// SPDX-License-Identifier: GPL-3.0-or-later
// Playlist drawer (left overlay, 300pt; main panel never moves). Head is an
// LCD slot strip; below, two tabs: 佇列 (the working copy, full height) and
// 清單庫 (saved lists, preview before loading). Each tab searches itself.

import SwiftUI
import UniformTypeIdentifiers

public struct PlaylistDrawerView: View {
    private let windowWidth: CGFloat
    @Environment(PlayerViewModel.self) private var shell
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var queueSearch = ""
    @State private var librarySearch = ""
    @State private var expandedListID: UUID?
    @State private var expandedDoc: PlaylistDocument?
    @State private var renameTarget: UUID?
    @State private var renameText = ""
    @State private var saveAsShown = false
    @State private var saveAsText = DesignTokens.Copy.untitledList
    @State private var dropTargeted = false

    public init(windowWidth: CGFloat) {
        self.windowWidth = windowWidth
    }

    public var body: some View {
        let width = DesignTokens.drawerWidth(windowWidth: windowWidth)
        VStack(alignment: .leading, spacing: DesignTokens.space12) {
            header
            LCDSlotStrip()
            SegmentedGlass(
                selection: Bindable(shell).drawerTab,
                options: [
                    .init(
                        value: DrawerTab.queue, title: DesignTokens.Copy.queueTab,
                        tip: DesignTokens.Copy.queueTip),
                    .init(
                        value: DrawerTab.library, title: DesignTokens.Copy.libraryTab,
                        tip: DesignTokens.Copy.librarySection),
                ]
            )
            .frame(maxWidth: .infinity)
            switch shell.drawerTab {
            case .queue: queuePane
            case .library: libraryPane
            }
        }
        .padding(DesignTokens.panelInset)
        .frame(width: width)
        .frame(maxHeight: .infinity, alignment: .top)
        .glassPanel(
            .l2,
            shape: UnevenRoundedRectangle(
                topLeadingRadius: 0, bottomLeadingRadius: 0,
                bottomTrailingRadius: DesignTokens.radiusPanel,
                topTrailingRadius: DesignTokens.radiusPanel
            )
        )
        .shadow(
            color: .black.opacity(DesignTokens.drawerShadowOpacity),
            radius: DesignTokens.drawerShadowRadius,
            x: DesignTokens.drawerShadowXOffset, y: 0
        )
        .offset(x: reduceMotion ? 0 : (shell.playlistVisible ? 0 : -width))
        .opacity(shell.playlistVisible ? 1 : (reduceMotion ? 0 : 1))
        .allowsHitTesting(shell.playlistVisible)
        .accessibilityHidden(!shell.playlistVisible)
        .animation(
            DesignTokens.drawerAnimation(reduceMotion: reduceMotion),
            value: shell.playlistVisible
        )
        .gesture(
            DragGesture()
                .onEnded { value in
                    let dx = value.translation.width
                    let flick = value.predictedEndTranslation.width
                    if dx < -DesignTokens.drawerDragThreshold || flick < -width {
                        shell.playlistVisible = false
                    }
                }
        )
        .focusable(shell.playlistVisible)
        .onDrop(of: [.fileURL], isTargeted: $dropTargeted) { providers in
            Task { await handleDrop(await MIDIFileIntake.urls(from: providers)) }
            return true
        }
        .overlay {
            if dropTargeted {
                UnevenRoundedRectangle(
                    topLeadingRadius: 0, bottomLeadingRadius: 0,
                    bottomTrailingRadius: DesignTokens.radiusPanel,
                    topTrailingRadius: DesignTokens.radiusPanel
                )
                .strokeBorder(DesignTokens.accentAmber, lineWidth: 2)
                .allowsHitTesting(false)
            }
        }
        .alert("佇列有未儲存的修改", isPresented: confirmBinding) {
            Button("儲存") { Task { await shell.confirmPendingList(saveFirst: true) } }
            Button("不儲存") { Task { await shell.confirmPendingList(saveFirst: false) } }
            Button("取消", role: .cancel) { shell.pendingListDoc = nil }
        } message: {
            Text("載入其他清單會取代目前佇列。")
        }
        .alert("重新命名清單", isPresented: renameBinding) {
            TextField("名稱", text: $renameText)
            Button("確定") {
                if let id = renameTarget, !renameText.isEmpty {
                    shell.playlistStore.rename(id: id, to: renameText)
                    if expandedListID == id {
                        expandedDoc = shell.playlistStore.loadDocument(id: id)
                    }
                }
                renameTarget = nil
            }
            Button("取消", role: .cancel) { renameTarget = nil }
        }
        .sheet(isPresented: $saveAsShown) {
            VStack(alignment: .leading, spacing: DesignTokens.space12) {
                Text(DesignTokens.Copy.saveListAs).font(DesignTokens.songTitleFont)
                TextField("名稱", text: $saveAsText)
                    .textFieldStyle(.roundedBorder)
                HStack {
                    Spacer()
                    Button("取消", role: .cancel) { saveAsShown = false }
                    Button("儲存") {
                        saveAsShown = false
                        let name = saveAsText.isEmpty ? DesignTokens.Copy.untitledList : saveAsText
                        Task { await shell.saveQueueAs(name: name) }
                    }
                    .keyboardShortcut(.defaultAction)
                }
            }
            .padding(DesignTokens.panelInset)
            .frame(width: 320)
        }
    }

    // MARK: - Header

    private var header: some View {
        HStack(spacing: DesignTokens.space4) {
            Text(DesignTokens.Copy.playlist)
                .font(DesignTokens.songTitleFont)
                .accessibilityAddTraits(.isHeader)
            Spacer(minLength: 0)
            TipIconButton(
                icon: "square.and.arrow.down", label: DesignTokens.Copy.importList,
                tip: DesignTokens.Copy.importList
            ) {
                importM3U()
            }
            TipIconButton(
                icon: "square.and.arrow.up", label: DesignTokens.Copy.exportM3U,
                tip: DesignTokens.Copy.exportM3U,
                disabled: shell.queue.sourceListID == nil && shell.queue.queue.isEmpty
            ) {
                exportM3U()
            }
            TipIconButton(
                icon: "xmark", label: DesignTokens.Copy.closeDrawer,
                tip: DesignTokens.Copy.closeDrawer
            ) {
                shell.playlistVisible = false
            }
        }
    }

    private func searchField(_ text: Binding<String>, prompt: String) -> some View {
        TextField(prompt, text: text)
            .textFieldStyle(.roundedBorder)
            .accessibilityLabel(prompt)
    }

    // MARK: - Queue tab

    private var queuePane: some View {
        VStack(alignment: .leading, spacing: DesignTokens.space8) {
            searchField($queueSearch, prompt: DesignTokens.Copy.searchQueue)
            queueToolbar
            if shell.queue.queue.isEmpty {
                emptyNote(DesignTokens.Copy.emptyQueue, icon: "tray.and.arrow.down")
            } else if filteredQueueIndices.isEmpty {
                emptyNote(DesignTokens.Copy.noSearchResult, icon: "magnifyingglass")
            } else {
                queueList
            }
            if shell.queue.canUndo {
                Button("\(DesignTokens.Copy.undoRemove) (⌘Z)") { shell.undoQueueRemove() }
                    .keyboardShortcut("z", modifiers: .command)
                    .buttonStyle(.link)
                    .font(DesignTokens.auxFont)
            }
        }
        .frame(maxHeight: .infinity, alignment: .top)
    }

    private var queueToolbar: some View {
        HStack(spacing: DesignTokens.space4) {
            shuffleButton
            repeatButton
            Spacer(minLength: 0)
            Button(DesignTokens.Copy.saveList) {
                Task { await shell.saveQueue() }
            }
            .disabled(shell.queue.queue.isEmpty)
            .help(DesignTokens.Copy.queueTip + "（⌘S）")
            Menu {
                Button(DesignTokens.Copy.saveListAs + "…") {
                    saveAsText = shell.queue.sourceListName ?? DesignTokens.Copy.untitledList
                    saveAsShown = true
                }
                .disabled(shell.queue.queue.isEmpty)
                Button(DesignTokens.Copy.addToQueue + "…") { shell.addFilesToQueue() }
                Divider()
                Button(DesignTokens.Copy.removeMissing) { shell.removeMissingTracks() }
                    .disabled(
                        !shell.queue.queue.contains(where: { shell.playlistStore.isMissing($0) }))
            } label: {
                Image(systemName: "ellipsis.circle")
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .accessibilityLabel("更多佇列動作")
        }
        .controlSize(.small)
    }

    private var queueList: some View {
        let searching = !queueSearch.trimmingCharacters(in: .whitespaces).isEmpty
        let indices = filteredQueueIndices
        let durationOf = shell.library.durationLookup()
        return List {
            ForEach(indices, id: \.self) { idx in
                let item = shell.queue.queue[idx]
                QueueRow(
                    item: item, index: idx,
                    isCurrent: idx == shell.queue.currentIndex,
                    isMissing: shell.playlistStore.isMissing(item),
                    scannedDuration: durationOf(item)
                )
                .onTapGesture(count: 2) {
                    Task { await shell.playQueueItem(at: idx) }
                }
                .contextMenu { queueMenu(idx: idx, item: item) }
            }
            .onMove(
                perform: searching
                    ? nil
                    : {
                        shell.queue.move(from: $0, to: $1)
                        shell.syncQueueState()
                    }
            )
            .onDelete { offsets in
                shell.removeQueue(at: IndexSet(offsets.map { indices[$0] }))
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .frame(maxHeight: .infinity)
    }

    @ViewBuilder
    private func queueMenu(idx: Int, item: PlaylistItem) -> some View {
        Button(DesignTokens.Copy.play) {
            Task { await shell.playQueueItem(at: idx) }
        }
        Button(DesignTokens.Copy.playNext) { shell.playNext(at: idx) }
            .disabled(idx == shell.queue.currentIndex)
        Divider()
        Button(DesignTokens.Copy.revealInFinder) {
            if let url = BookmarkResolver.resolve(item).url {
                NSWorkspace.shared.activateFileViewerSelecting([url])
            }
        }
        .disabled(shell.playlistStore.isMissing(item))
        Button(DesignTokens.Copy.relink) { relink(item: item) }
        Divider()
        Button(DesignTokens.Copy.remove, role: .destructive) {
            shell.removeQueue(at: IndexSet(integer: idx))
        }
    }

    private var shuffleButton: some View {
        TipIconButton(
            icon: shell.queue.shuffleEnabled ? "shuffle.circle.fill" : "shuffle.circle",
            label: "隨機播放", tip: "隨機播放：洗牌袋整輪不重複，關閉回原序",
            selected: shell.queue.shuffleEnabled
        ) {
            shell.toggleShuffle()
        }
    }

    private var repeatButton: some View {
        let (icon, label): (String, String) =
            switch shell.queue.repeatMode {
            case .off: ("repeat", "重複：關")
            case .all: ("repeat.circle.fill", "重複：全部")
            case .one: ("repeat.1.circle.fill", "重複：單曲")
            }
        return TipIconButton(
            icon: icon, label: label,
            tip: "重複播放佇列（與曲內 Loop 獨立）：關／全部／單曲",
            selected: shell.queue.repeatMode != .off
        ) {
            shell.cycleQueueRepeat()
        }
    }

    // MARK: - Library tab

    private var libraryPane: some View {
        VStack(alignment: .leading, spacing: DesignTokens.space8) {
            HStack(spacing: DesignTokens.space8) {
                searchField($librarySearch, prompt: DesignTokens.Copy.searchLibrary)
                TipIconButton(
                    icon: "plus", label: DesignTokens.Copy.newList, tip: DesignTokens.Copy.newList
                ) {
                    let doc = shell.playlistStore.createPlaylist(
                        named: DesignTokens.Copy.untitledList)
                    renameTarget = doc.id
                    renameText = doc.name
                }
            }
            if shell.playlistStore.summaries.isEmpty {
                emptyNote(DesignTokens.Copy.emptyLibrary, icon: "music.note.list")
            } else if filteredSummaries.isEmpty {
                emptyNote(DesignTokens.Copy.noSearchResult, icon: "magnifyingglass")
            } else {
                List {
                    ForEach(filteredSummaries) { sum in
                        LibraryRow(
                            summary: sum,
                            isSelected: sum.id == shell.queue.sourceListID,
                            isExpanded: expandedListID == sum.id,
                            preview: expandedListID == sum.id ? expandedDoc : nil,
                            onLoad: { loadList(sum.id) },
                            onAppend: { shell.appendListToQueue(id: sum.id) },
                            durationFor: shell.library.durationLookup()
                        )
                        .onTapGesture(count: 2) { loadList(sum.id) }
                        .onTapGesture { toggleExpanded(sum) }
                        .contextMenu { libraryMenu(sum) }
                    }
                }
                .listStyle(.plain)
                .scrollContentBackground(.hidden)
                .frame(maxHeight: .infinity)
            }
        }
        .frame(maxHeight: .infinity, alignment: .top)
    }

    @ViewBuilder
    private func libraryMenu(_ sum: PlaylistSummary) -> some View {
        Button(DesignTokens.Copy.loadIntoQueue) { loadList(sum.id) }
        Button(DesignTokens.Copy.appendToQueueEnd) { shell.appendListToQueue(id: sum.id) }
        Divider()
        Button(DesignTokens.Copy.rename) {
            renameTarget = sum.id
            renameText = sum.name
        }
        Button(DesignTokens.Copy.duplicate) { shell.playlistStore.duplicate(id: sum.id) }
        Button(DesignTokens.Copy.exportM3U) { exportM3U(listID: sum.id) }
        Divider()
        Button(DesignTokens.Copy.delete, role: .destructive) {
            if expandedListID == sum.id {
                expandedListID = nil
                expandedDoc = nil
            }
            shell.deleteList(id: sum.id)
        }
    }

    private func toggleExpanded(_ sum: PlaylistSummary) {
        guard !sum.isUnreadable else { return }
        if expandedListID == sum.id {
            expandedListID = nil
            expandedDoc = nil
        } else {
            expandedDoc = shell.playlistStore.loadDocument(id: sum.id)
            expandedListID = expandedDoc == nil ? nil : sum.id
            if expandedDoc == nil { shell.toasts.enqueue(DesignTokens.Copy.listUnreadable) }
        }
    }

    private func loadList(_ id: UUID) {
        guard let doc = shell.playlistStore.loadDocument(id: id) else {
            shell.toasts.enqueue(DesignTokens.Copy.listUnreadable)
            return
        }
        shell.openList(doc)
        shell.drawerTab = .queue
    }

    private func emptyNote(_ text: String, icon: String) -> some View {
        VStack(spacing: DesignTokens.space8) {
            Image(systemName: icon)
                .font(.system(size: DesignTokens.songTitleSize))
                .accessibilityHidden(true)
            Text(text)
                .font(DesignTokens.auxFont)
                .multilineTextAlignment(.center)
        }
        .foregroundStyle(Color.secondary)
        .frame(maxWidth: .infinity)
        .padding(.vertical, DesignTokens.space32)
    }

    // MARK: - Filtering

    private var filteredSummaries: [PlaylistSummary] {
        let q = librarySearch.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return shell.playlistStore.summaries }
        return shell.playlistStore.summaries.filter { $0.name.localizedCaseInsensitiveContains(q) }
    }

    private var filteredQueueIndices: [Int] {
        let q = queueSearch.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return Array(shell.queue.queue.indices) }
        return shell.queue.queue.indices.filter {
            shell.queue.queue[$0].title.localizedCaseInsensitiveContains(q)
        }
    }

    // MARK: - Dialogs / panels

    private var confirmBinding: Binding<Bool> {
        Binding(
            get: { shell.pendingListDoc != nil }, set: { if !$0 { shell.pendingListDoc = nil } })
    }

    private var renameBinding: Binding<Bool> {
        Binding(get: { renameTarget != nil }, set: { if !$0 { renameTarget = nil } })
    }

    private func importM3U() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = MIDIFileIntake.playlistExtensions.map {
            UTType(filenameExtension: $0) ?? .data
        }
        guard panel.runModal() == .OK, let url = panel.url else { return }
        shell.drawerTab = .queue
        Task { await shell.importPlaylist(from: url) }
    }

    private func exportM3U(listID: UUID? = nil) {
        let target = listID ?? shell.queue.sourceListID
        let items: [PlaylistItem]
        let fallbackName: String
        if let target, let doc = shell.playlistStore.loadDocument(id: target) {
            items = doc.items
            fallbackName = doc.name
        } else {
            items = shell.queue.queue
            fallbackName = shell.queue.sourceListName ?? DesignTokens.Copy.untitledList
        }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [UTType(filenameExtension: "m3u8") ?? .data]
        panel.nameFieldStringValue = "\(fallbackName).m3u8"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let rows = items.map { item -> (path: String, title: String?, durationSec: Double?) in
            let r = BookmarkResolver.resolve(item)
            return (r.url?.path ?? item.fallbackPath, item.title, item.durationSec)
        }
        let text = M3UCodec.encode(items: rows, exportURL: url)
        do {
            try text.data(using: .utf8)?.write(to: url, options: .atomic)
            shell.toasts.enqueue("已匯出 \(items.count) 首")
        } catch {
            shell.toasts.enqueue("無法匯出：\(error.localizedDescription)")
        }
    }

    private func relink(item: PlaylistItem) {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = MIDIFileIntake.contentTypes(includePlaylists: false)
        guard panel.runModal() == .OK, let url = panel.url else { return }
        shell.relinkQueueItem(item, to: url)
    }

    // MARK: - Drop (adds to the queue; a playlist file imports)

    private func handleDrop(_ urls: [URL]) async {
        if urls.count == 1, MIDIFileIntake.isPlaylist(urls[0]) {
            shell.drawerTab = .queue
            await shell.importPlaylist(from: urls[0])
            return
        }
        let midis = MIDIFileIntake.midiFiles(in: urls)
        guard !midis.isEmpty else {
            shell.toasts.enqueue(DesignTokens.Copy.noMIDIFound)
            return
        }
        shell.drawerTab = .queue
        shell.appendToQueue(urls: midis)
        shell.playlistVisible = true
        shell.toasts.enqueue(DesignTokens.Copy.addedToQueue(midis.count))
    }
}
