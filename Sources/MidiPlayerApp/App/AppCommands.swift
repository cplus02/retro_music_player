// SPDX-License-Identifier: GPL-3.0-or-later
// U02/U04/U10: every shortcut bound (Space, ⌘O, ⇧⌘O, ⌘,, ⌥⌘L, ⌘S, ⇧⌘S,
// ⌘←, ⌘→, ←/→, ⇧←/⇧→) to the PlayerViewModel.

import MidiPlayerAppKit
import SwiftUI

/// Focused-value bridge so AppCommands reach the window's view model.
public struct PlayerViewModelKey: FocusedValueKey {
    public typealias Value = PlayerViewModel
}

extension FocusedValues {
    public var playerViewModel: PlayerViewModel? {
        get { self[PlayerViewModelKey.self] }
        set { self[PlayerViewModelKey.self] = newValue }
    }
}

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
                Task { [viewModel] in await viewModel?.queueCoordinator.saveQueue() }
            }
            .keyboardShortcut("s", modifiers: .command)
            .disabled(viewModel?.queueCoordinator.queue.queue.isEmpty != false)
            Button(DesignTokens.Copy.saveListAs) {
                Task { [viewModel] in
                    await viewModel?.queueCoordinator.saveQueueAs(name: viewModel?.queueCoordinator.queue.sourceListName ?? "未命名清單")
                }
            }
            .keyboardShortcut("s", modifiers: [.command, .shift])
            .disabled(viewModel?.queueCoordinator.queue.queue.isEmpty != false)
        }
        // App menu: system Settings scene owns ⌘, (Safari-style window).
        CommandGroup(after: .appInfo) {
            Button("開放原始碼授權…") { openWindow(id: "about-licenses") }
        }
        CommandMenu(DesignTokens.Copy.menuPlayback) {
            Button(viewModel?.transport.isPlaying == true ? DesignTokens.Copy.pause : DesignTokens.Copy.play)
            {
                Task { [viewModel] in await viewModel?.transport.togglePlay() }
            }
            .keyboardShortcut(.space, modifiers: [])
            .disabled(viewModel?.hasSong != true && (viewModel?.queueCoordinator.queue.queue.isEmpty ?? true))
            Button(DesignTokens.Copy.stop) {
                Task { [viewModel] in await viewModel?.transport.stop() }
            }
            .disabled(viewModel?.hasSong != true && (viewModel?.queueCoordinator.queue.queue.isEmpty ?? true))
            Divider()
            Button(DesignTokens.Copy.previous) {
                Task { [viewModel] in await viewModel?.queueCoordinator.stepPrevious() }
            }
            .keyboardShortcut(.leftArrow, modifiers: .command)
            .disabled(viewModel?.canStep != true)
            Button(DesignTokens.Copy.next) {
                Task { [viewModel] in await viewModel?.queueCoordinator.stepNext() }
            }
            .keyboardShortcut(.rightArrow, modifiers: .command)
            .disabled(viewModel?.canStep != true)
            Divider()
            Button(DesignTokens.Copy.seekBack5) {
                Task { [viewModel] in await viewModel?.transport.seekBy(seconds: -DesignTokens.seekStepShort)
                }
            }
            .keyboardShortcut(.leftArrow, modifiers: [])
            Button(DesignTokens.Copy.seekForward5) {
                Task { [viewModel] in await viewModel?.transport.seekBy(seconds: DesignTokens.seekStepShort) }
            }
            .keyboardShortcut(.rightArrow, modifiers: [])
            Button(DesignTokens.Copy.seekBack30) {
                Task { [viewModel] in await viewModel?.transport.seekBy(seconds: -DesignTokens.seekStepLong) }
            }
            .keyboardShortcut(.leftArrow, modifiers: .shift)
            Button(DesignTokens.Copy.seekForward30) {
                Task { [viewModel] in await viewModel?.transport.seekBy(seconds: DesignTokens.seekStepLong) }
            }
            .keyboardShortcut(.rightArrow, modifiers: .shift)
        }
        CommandMenu(DesignTokens.Copy.menuView) {
            Button(DesignTokens.Copy.playlist) {
                viewModel?.togglePlaylist()
            }
            .keyboardShortcut("l", modifiers: [.command, .option])
            Divider()
            Button("迷你播放器") {
                MiniPlayerMode.toggle(openWindow: openWindow)
            }
            .keyboardShortcut("m", modifiers: [.command, .shift])
        }
    }
}
