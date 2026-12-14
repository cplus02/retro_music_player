// SPDX-License-Identifier: GPL-3.0-or-later
// U02/U04/U10: every shortcut bound (Space, ⌘O, ⇧⌘O, ⌘,, ⌥⌘L, ⌘S, ⇧⌘S,
// ⌘←, ⌘→, ⌘1, ⌘2, ←/→, ⇧←/⇧→) to the PlayerViewModel. Queue undo (⌘Z) lives
// in the drawer List focus.

import MidiPlayerAppKit
import SwiftUI

struct AppCommands: Commands {
    @FocusedValue(\.playerViewModel) private var viewModel
    @Environment(\.openWindow) private var openWindow

    var body: some Commands {
        // File menu head: open flows (queue-owned stays disabled till U10).
        CommandGroup(after: .newItem) {
            Button(DesignTokens.Copy.openFile) {
                Task { [viewModel] in await viewModel?.openDocument() }
            }
            .keyboardShortcut("o", modifiers: .command)
            Button(DesignTokens.Copy.addToQueue + "…") {
                viewModel?.addFilesToQueue()
            }
                .keyboardShortcut("o", modifiers: [.command, .shift])
            Divider()
            Button(DesignTokens.Copy.saveList) {
                Task { [viewModel] in await viewModel?.saveQueue() }
            }
                .keyboardShortcut("s", modifiers: .command)
                .disabled(viewModel?.queue.queue.isEmpty != false)
            Button(DesignTokens.Copy.saveListAs) {
                Task { [viewModel] in
                    await viewModel?.saveQueueAs(name: viewModel?.queue.sourceListName ?? "未命名清單")
                }
            }
                .keyboardShortcut("s", modifiers: [.command, .shift])
                .disabled(viewModel?.queue.queue.isEmpty != false)
        }
        // App menu: system Settings scene owns ⌘, (Safari-style window).
        CommandMenu(DesignTokens.Copy.menuPlayback) {
            Button(viewModel?.isPlaying == true ? DesignTokens.Copy.pause : DesignTokens.Copy.play)
            {
                Task { [viewModel] in await viewModel?.togglePlay() }
            }
            .keyboardShortcut(.space, modifiers: [])
            .disabled(viewModel?.hasSong != true && (viewModel?.queue.queue.isEmpty ?? true))
            Button(DesignTokens.Copy.stop) {
                Task { [viewModel] in await viewModel?.stop() }
            }
            .disabled(viewModel?.hasSong != true && (viewModel?.queue.queue.isEmpty ?? true))
            Divider()
            Button(DesignTokens.Copy.previous) {
                Task { [viewModel] in await viewModel?.stepPrevious() }
            }
                .keyboardShortcut(.leftArrow, modifiers: .command)
                .disabled(viewModel?.canStep != true)
            Button(DesignTokens.Copy.next) {
                Task { [viewModel] in await viewModel?.stepNext() }
            }
                .keyboardShortcut(.rightArrow, modifiers: .command)
                .disabled(viewModel?.canStep != true)
            Divider()
            Button(DesignTokens.Copy.seekBack5) {
                Task { [viewModel] in await viewModel?.seekBy(seconds: -DesignTokens.seekStepShort)
                }
            }
            .keyboardShortcut(.leftArrow, modifiers: [])
            Button(DesignTokens.Copy.seekForward5) {
                Task { [viewModel] in await viewModel?.seekBy(seconds: DesignTokens.seekStepShort) }
            }
            .keyboardShortcut(.rightArrow, modifiers: [])
            Button(DesignTokens.Copy.seekBack30) {
                Task { [viewModel] in await viewModel?.seekBy(seconds: -DesignTokens.seekStepLong) }
            }
            .keyboardShortcut(.leftArrow, modifiers: .shift)
            Button(DesignTokens.Copy.seekForward30) {
                Task { [viewModel] in await viewModel?.seekBy(seconds: DesignTokens.seekStepLong) }
            }
            .keyboardShortcut(.rightArrow, modifiers: .shift)
        }
        CommandMenu(DesignTokens.Copy.menuView) {
            Button(DesignTokens.Copy.playlist) {
                viewModel?.togglePlaylist()
            }
            .keyboardShortcut("l", modifiers: [.command, .option])
            Divider()
            Button(DesignTokens.Copy.modePro) {
                viewModel?.setMode(.pro)
            }
            .keyboardShortcut("1", modifiers: .command)
            Button(DesignTokens.Copy.modeSimple) {
                viewModel?.setMode(.simple)
            }
            .keyboardShortcut("2", modifiers: .command)
            Divider()
            Button("迷你播放器") {
                MiniPlayerMode.toggle(openWindow: openWindow)
            }
            .keyboardShortcut("m", modifiers: [.command, .shift])
        }
    }
}
