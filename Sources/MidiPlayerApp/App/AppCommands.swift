// SPDX-License-Identifier: GPL-3.0-or-later
// Menu commands aligned with Apple Music's common shortcuts. The view
// model and the main window's action bridge are passed in directly (the
// App owns both), so playback keys keep working from the mini player
// and after sheets close. Unmodified keys (Space, ⇧←/⇧→) are handled
// by the AppKit key monitor; their menu bindings are suppressed while
// text is being edited so typing is never stolen. Command-modified
// shortcuts stay with this native menu system.

import MidiPlayerAppKit
import SwiftUI

/// Focused-value bridge (kept for surfaces that publish the view model).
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
    var viewModel: PlayerViewModel
    var actions: AppCommandActions
    @Environment(\.openWindow) private var openWindow

    /// While text is being edited, unmodified menu bindings swap to an
    /// impossible chord so Space / ⇧← / ⇧→ always reach the text field.
    private var suppressedModifiers: EventModifiers {
        [.command, .option, .control, .shift]
    }

    private var spaceModifiers: EventModifiers {
        actions.isEditingText ? suppressedModifiers : []
    }

    private var seekLongModifiers: EventModifiers {
        actions.isEditingText ? suppressedModifiers : [.shift]
    }

    private var canTransport: Bool {
        viewModel.hasSong || !viewModel.queueCoordinator.queue.queue.isEmpty
    }

    private var repeatModeText: String {
        switch viewModel.queueCoordinator.queue.repeatMode {
        case .off: DesignTokens.Copy.repeatOff
        case .all: DesignTokens.Copy.repeatAll
        case .one: DesignTokens.Copy.repeatOne
        }
    }

    var body: some Commands {
        CommandGroup(after: .appInfo) {
            Button("開放原始碼授權…") { openWindow(id: "about-licenses") }
        }
        // File menu head: open flows, playlist creation, export, search.
        CommandGroup(after: .newItem) {
            Button(DesignTokens.Copy.openFile) {
                Task { await viewModel.openDocument() }
            }
            .keyboardShortcut("o", modifiers: .command)
            Button(DesignTokens.Copy.addToQueue + "…") {
                viewModel.addFilesToQueue()
            }
            .keyboardShortcut("o", modifiers: [.command, .shift])
            Divider()
            Button("新增播放清單…") { actions.openNewPlaylist?() }
                .keyboardShortcut("n", modifiers: .command)
                .disabled(actions.openNewPlaylist == nil)
            Button("從已選曲目新增播放清單…") { actions.openNewPlaylistFromSelection?() }
                .keyboardShortcut("n", modifiers: [.command, .shift])
                .disabled(actions.openNewPlaylistFromSelection == nil || !actions.hasAnySelection)
            Divider()
            Button(DesignTokens.Copy.saveList) {
                Task { await viewModel.queueCoordinator.saveQueue() }
            }
            .keyboardShortcut("s", modifiers: .command)
            .disabled(viewModel.queueCoordinator.queue.queue.isEmpty)
            Button(DesignTokens.Copy.saveListAs) {
                Task {
                    await viewModel.queueCoordinator.saveQueueAs(
                        name: viewModel.queueCoordinator.queue.sourceListName ?? "未命名清單")
                }
            }
            .keyboardShortcut("s", modifiers: [.command, .shift])
            .disabled(viewModel.queueCoordinator.queue.queue.isEmpty)
            Divider()
            Button("匯出…") { actions.openExport?() }
                .keyboardShortcut("e", modifiers: .command)
                .disabled(actions.openExport == nil || !actions.canExport)
            Button("搜尋") { actions.focusSearch?() }
                .keyboardShortcut("f", modifiers: .command)
                .disabled(actions.focusSearch == nil)
        }
        CommandMenu(DesignTokens.Copy.menuPlayback) {
            Button(viewModel.transport.isPlaying ? DesignTokens.Copy.pause : DesignTokens.Copy.play) {
                Task { await viewModel.transport.togglePlay() }
            }
            .keyboardShortcut(.space, modifiers: spaceModifiers)
            .disabled(!canTransport)
            Button(DesignTokens.Copy.stop) {
                Task { await viewModel.transport.stop() }
            }
            .keyboardShortcut(".", modifiers: .command)
            .disabled(!canTransport)
            Divider()
            Button(DesignTokens.Copy.previous) {
                Task { await viewModel.queueCoordinator.stepPrevious() }
            }
            .keyboardShortcut(.leftArrow, modifiers: .command)
            .disabled(viewModel.canStep != true)
            Button(DesignTokens.Copy.next) {
                Task { await viewModel.queueCoordinator.stepNext() }
            }
            .keyboardShortcut(.rightArrow, modifiers: .command)
            .disabled(viewModel.canStep != true)
            Divider()
            Button(DesignTokens.Copy.seekBack5) {
                Task { await viewModel.transport.seekBy(seconds: -DesignTokens.seekStepShort) }
            }
            .keyboardShortcut(.leftArrow, modifiers: [.command, .option])
            Button(DesignTokens.Copy.seekForward5) {
                Task { await viewModel.transport.seekBy(seconds: DesignTokens.seekStepShort) }
            }
            .keyboardShortcut(.rightArrow, modifiers: [.command, .option])
            Button(DesignTokens.Copy.seekBack30) {
                Task { await viewModel.transport.seekBy(seconds: -DesignTokens.seekStepLong) }
            }
            .keyboardShortcut(.leftArrow, modifiers: seekLongModifiers)
            Button(DesignTokens.Copy.seekForward30) {
                Task { await viewModel.transport.seekBy(seconds: DesignTokens.seekStepLong) }
            }
            .keyboardShortcut(.rightArrow, modifiers: seekLongModifiers)
            Divider()
            Button(DesignTokens.Copy.volumeUp) {
                Task { await viewModel.stepMasterGain(by: DesignTokens.volumeStepDB) }
            }
            .keyboardShortcut(.upArrow, modifiers: .command)
            Button(DesignTokens.Copy.volumeDown) {
                Task { await viewModel.stepMasterGain(by: -DesignTokens.volumeStepDB) }
            }
            .keyboardShortcut(.downArrow, modifiers: .command)
            Button(viewModel.isMasterMuted ? DesignTokens.Copy.unmute : DesignTokens.Copy.mute) {
                Task { await viewModel.toggleMasterMute() }
            }
            .keyboardShortcut(.downArrow, modifiers: [.command, .option])
            Divider()
            if viewModel.queueCoordinator.queue.shuffleEnabled {
                Button {
                    viewModel.queueCoordinator.toggleShuffle()
                } label: {
                    Label(DesignTokens.Copy.shuffle, systemImage: "checkmark")
                }
            } else {
                Button(DesignTokens.Copy.shuffle) { viewModel.queueCoordinator.toggleShuffle() }
            }
            Button("\(DesignTokens.Copy.repeatMode)：\(repeatModeText)") {
                viewModel.queueCoordinator.cycleQueueRepeat()
            }
            if viewModel.transport.loopMode != .off {
                Button {
                    Task { await viewModel.transport.toggleLoop() }
                } label: {
                    Label(DesignTokens.Copy.loopSection, systemImage: "checkmark")
                }
            } else {
                Button(DesignTokens.Copy.loopSection) {
                    Task { await viewModel.transport.toggleLoop() }
                }
            }
        }
        CommandMenu(DesignTokens.Copy.menuView) {
            Button("回到正在播放") { actions.goToNowPlaying?() }
                .keyboardShortcut("l", modifiers: .command)
                .disabled(actions.goToNowPlaying == nil)
            Button(
                viewModel.settings.queueColumnVisible ? "隱藏待播清單" : "顯示待播清單"
            ) {
                viewModel.settings.queueColumnVisible.toggle()
            }
            .keyboardShortcut("u", modifiers: [.command, .option])
            Button("音場／EQ 快速設定") { actions.toggleSoundStage?() }
                .keyboardShortcut("e", modifiers: [.command, .option])
                .disabled(actions.toggleSoundStage == nil)
            Divider()
            Button("迷你播放器") {
                MiniPlayerMode.toggle(openWindow: openWindow)
            }
            .keyboardShortcut("m", modifiers: [.command, .shift])
        }
    }
}
