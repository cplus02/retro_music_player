// SPDX-License-Identifier: GPL-3.0-or-later
import SwiftUI

struct ControlIdle {
  var lastMovement: Date?
  mutating func mouse(at date: Date) { lastMovement = date }
  mutating func keyboard() { lastMovement = nil }
  func hidden(at date: Date) -> Bool {
    guard let lastMovement else { return false }
    return date.timeIntervalSince(lastMovement) >= DesignTokens.Listening.idleSeconds
  }
}

public struct SimpleModeView: View {
  typealias L = DesignTokens.Listening
  @Environment(PlayerViewModel.self) private var shell
  @Environment(\.accessibilityReduceMotion) private var reduced
  @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver
  @State private var idle = ControlIdle()
  @State private var hidden = false
  @State private var monitor: Any?
  public init() {}

  public var body: some View {
    GeometryReader { geo in
      VStack(spacing: DesignTokens.space16) {
        HStack {
          TipIconButton(
            icon: "list.bullet", label: DesignTokens.Copy.playlist, tip: DesignTokens.Copy.playlist
          ) { shell.togglePlaylist() }
          Spacer()
          SegmentedGlass(
            selection: Binding(get: { shell.mode }, set: { shell.setMode($0) }),
            options: [
              .init(
                value: DisplayMode.pro, title: DesignTokens.Copy.modePro,
                tip: DesignTokens.Copy.modePro),
              .init(
                value: DisplayMode.simple, title: DesignTokens.Copy.modeSimple,
                tip: DesignTokens.Copy.modeSimple),
            ])
          Spacer()
          Color.clear.frame(width: DesignTokens.minHeatSize, height: DesignTokens.minHeatSize)
        }
        Spacer(minLength: 0)
        HStack(spacing: DesignTokens.space32) {
          VinylView(playing: shell.isPlaying)
            .frame(
              width: min(
                L.discLimit, geo.size.width * L.discFraction,
                geo.size.height - DesignTokens.space32 * 4))
          VStack(spacing: DesignTokens.space24) {
            Text(shell.songTitle ?? DesignTokens.Copy.unknownValue).font(DesignTokens.timeFont)
              .lineLimit(1)
            VStack(alignment: .leading, spacing: DesignTokens.space8) {
              LCDMainText(
                text: shell.lcdText ?? shell.songTitle ?? DesignTokens.Copy.lcdReady,
                tint: shell.lcdTint.color)
              DotMatrixView(analyzer: shell.analyzer, tint: shell.lcdTint.color)
                .frame(width: DesignTokens.lcdDotHeight, height: DesignTokens.lcdDotHeight)
            }.padding(DesignTokens.panelInset).frame(height: L.lcdHeight).glassPanel(.hardwareInset)
            Text(shell.currentLyric?.text ?? " ").font(DesignTokens.songTitleFont).lineLimit(1)
            VStack(spacing: DesignTokens.space16) {
              ProgressSlider()
              TransportRow()
            }.opacity(hidden && !voiceOver ? 0 : 1)
              .allowsHitTesting(!hidden || voiceOver)
          }
        }.padding(.horizontal, DesignTokens.space24)
        Spacer(minLength: 0)
      }.padding(DesignTokens.panelInset)
    }
    .contentShape(Rectangle())
    .onContinuousHover { phase in
      if case .active = phase {
        hidden = false
        idle.mouse(at: Date())
      }
    }
    .onAppear {
      idle.mouse(at: Date())
      guard monitor == nil else { return }
      monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
        if event.window == NSApp.keyWindow {
          idle.keyboard()
          hidden = false
        }
        return event
      }
    }
    .onDisappear {
      if let monitor { NSEvent.removeMonitor(monitor) }
      monitor = nil
    }
    .task(id: idle.lastMovement) {
      guard let last = idle.lastMovement else { return }
      do {
        try await Task.sleep(for: .seconds(max(0, L.idleSeconds + last.timeIntervalSinceNow)))
        guard idle.hidden(at: Date()) else { return }
        withAnimation(
          reduced
            ? DesignTokens.reducedFadeAnimation
            : .easeOut(duration: DesignTokens.modeSwitchDuration)
        ) { hidden = true }
      } catch {}
    }
  }
}
