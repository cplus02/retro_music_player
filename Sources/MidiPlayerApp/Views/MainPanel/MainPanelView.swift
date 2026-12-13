// SPDX-License-Identifier: GPL-3.0-or-later
// U02/U04: main panel — floating glass toolbar, responsive content rows,
// drawer/dim/inspector overlays, file sheet. Bound to PlayerViewModel
// (U04: ShellState migrated into PlayerViewModel; overlays live on the VM).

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

// MARK: - Main panel

public struct MainPanelView: View {
  @Environment(PlayerViewModel.self) private var shell

  @State private var nav = ScoreNavigation()
  @Environment(\.accessibilityReduceMotion) private var reduced
  public init() {}

  public var body: some View {
    GeometryReader { geo in
      let narrow = DesignTokens.isNarrow(windowWidth: geo.size.width)
      ZStack(alignment: .topLeading) {
        // Keep the native scroll container alive across mode switches.
        VStack(spacing: DesignTokens.blockGap) {
          ToolbarView()
          if narrow {
            LCDPanel()
            PlayerColumn()

          } else {
            HStack(alignment: .top, spacing: DesignTokens.blockGap) {
              PlayerColumn()
                .frame(width: DesignTokens.playerColumnWidth)
              LCDPanel()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }

          }
          ScoreView(nav: nav)
        }
        .padding(DesignTokens.blockGap)
        .opacity(shell.mode == .pro ? 1 : 0)
        .allowsHitTesting(shell.mode == .pro)
        .accessibilityHidden(shell.mode != .pro)
        .disabled(shell.mode != .pro)
        if shell.mode == .simple { SimpleModeView() }
        // Dim under the drawer (main panel never moves/scales).
        if shell.playlistVisible {
          Color.black.opacity(DesignTokens.drawerDimOpacity)
            .ignoresSafeArea()
            .onTapGesture { shell.playlistVisible = false }
            .accessibilityLabel(DesignTokens.Copy.closeDrawer)
            .accessibilityAddTraits(.isButton)
            .transition(.opacity)
        }
        PlaylistDrawerView(windowWidth: geo.size.width)
        // Pinned inspector (trailing overlay; independent of drawer).
        if shell.mode == .pro && shell.settingsPinned {
          HStack {
            Spacer(minLength: 0)
            SettingsInspector()
              .frame(width: DesignTokens.inspectorWidth)
              .frame(maxHeight: .infinity)
              .padding([.top, .bottom, .trailing], DesignTokens.blockGap)
              .transition(.move(edge: .trailing).combined(with: .opacity))
          }
          .ignoresSafeArea(.all, edges: [.top, .bottom, .trailing])
        }
        ToastHost(center: shell.toasts)
          .frame(maxWidth: .infinity, alignment: .top)
          .padding(.top, DesignTokens.space32)
      }

      .animation(
        reduced ? DesignTokens.reducedFadeAnimation : DesignTokens.modeSwitchAnimation,
        value: shell.mode
      )
      .animation(
        reduced ? DesignTokens.reducedFadeAnimation : DesignTokens.modeSwitchAnimation,
        value: shell.settingsPinned
      )
      .onDrop(of: [.fileURL], isTargeted: .constant(false)) { providers in
        // Same intake as ⌘O: one song plays now, several join the queue.
        Task { await shell.open(urls: await MIDIFileIntake.urls(from: providers)) }
        return true
      }
      .alert("佇列有未儲存的修改", isPresented: systemOpenConfirmBinding) {
        Button("儲存") { Task { await shell.confirmPendingSystemOpen(saveFirst: true) } }
        Button("不儲存") { Task { await shell.confirmPendingSystemOpen(saveFirst: false) } }
        Button("取消", role: .cancel) { shell.pendingSystemOpenURLs = nil }
      } message: {
        Text("以 Finder 開啟檔案會取代目前佇列。")
      }
      .background {
        // Window-wide Esc (focus-independent; onExitCommand needs a
        // focused chain and misses here). Guarded: safe if a sheet
        // or editor also consumes the key.
        Button("") {
          if shell.playlistVisible {
            shell.playlistVisible = false
          } else if shell.mode == .pro {
            nav.selection = nil
          }
        }
        .keyboardShortcut(.cancelAction)
        .hidden()
        .focusable(false)
        .accessibilityHidden(true)
      }
      .sheet(isPresented: shellBinding(\.fileSheetShown)) {
        FileSheetView()
          .frame(
            width: DesignTokens.fileSheetWidth,
            height: DesignTokens.fileSheetHeight
          )
      }
    }
  }

  private func shellBinding(_ keyPath: ReferenceWritableKeyPath<PlayerViewModel, Bool>)
    -> Binding<Bool>
  {
    Binding(
      get: { shell[keyPath: keyPath] },
      set: { shell[keyPath: keyPath] = $0 }
    )
  }

  /// D8 guard for Finder opens: surfaces PlayerViewModel.pendingSystemOpenURLs.
  private var systemOpenConfirmBinding: Binding<Bool> {
    Binding(
      get: { shell.pendingSystemOpenURLs != nil },
      set: { if !$0 { shell.pendingSystemOpenURLs = nil } }
    )
  }
}

// MARK: - Floating toolbar (NO spectrum button — D12, enforced by absence)

private struct ToolbarView: View {
  @Environment(PlayerViewModel.self) private var shell

  var body: some View {
    HStack(spacing: DesignTokens.space8) {
      TipIconButton(
        icon: "list.bullet", label: DesignTokens.Copy.playlist,
        tip: DesignTokens.Copy.playlist,
        selected: shell.playlistVisible
      ) {
        shell.togglePlaylist()
      }
      SegmentedGlass(
        selection: modeBinding,
        options: [
          .init(
            value: DisplayMode.pro, title: DesignTokens.Copy.modePro,
            tip: DesignTokens.Copy.modePro
          ),
          .init(
            value: DisplayMode.simple, title: DesignTokens.Copy.modeSimple,
            tip: DesignTokens.Copy.modeSimple
          ),
        ]
      )
      Spacer(minLength: 0)
      fileButton
      TipIconButton(
        icon: "gearshape", label: DesignTokens.Copy.settings,
        tip: DesignTokens.Copy.settings, selected: shell.settingsPinned
      ) {
        shell.toggleSettings()
      }
    }
    .padding(.horizontal, DesignTokens.space8)
    .padding(.vertical, DesignTokens.space4)
    .glassCapsule(.l2)
  }

  private var modeBinding: Binding<DisplayMode> {
    Binding(get: { shell.mode }, set: { shell.setMode($0) })
  }

  private var fileButton: some View {
    ZStack(alignment: .topTrailing) {
      TipIconButton(
        icon: "folder", label: DesignTokens.Copy.file,
        tip: DesignTokens.Copy.file
      ) {
        shell.showFileSheet()
      }
      if shell.fileWarningCount > 0 {
        Text("\(shell.fileWarningCount)")
          .font(DesignTokens.auxFont)
          .fontWeight(.bold)
          .foregroundStyle(Color.white)
          .padding(DesignTokens.space4)
          .background(Circle().fill(Color.red))
          .offset(x: DesignTokens.space4, y: -DesignTokens.space4)
          .accessibilityLabel("\(shell.fileWarningCount)")
      }
    }
  }
}
