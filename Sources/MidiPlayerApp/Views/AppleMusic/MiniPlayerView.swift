// SPDX-License-Identifier: GPL-3.0-or-later
// Mini player v2: a 360x96 floating "now playing" strip.
//
//   ┌────────────────────────────────────────────┐
//   │ ● (hover)     3 / 12   ⇄ ⟳ 📌 ⤢   │  top strip: status, hover tools
//   │ 曲名 (跑馬燈) [STD]             ⏮  ⏯  ⏭   │  title uses the full width
//   │ 01:12  ━━━━━━●────────────  -02:31  🔈    │  seek bar, volume popover
//   The line under the title shows music facts only (tempo, meter) —
//   never a sound-source kind or a SoundFont file name.
//   └────────────────────────────────────────────┘
//
// Behaviour: opening it hides the main window (the UI loop then only renders
// this strip), "展開" brings the main window back, it floats above other
// windows (pin, remembered), takes dropped MIDI files, and never changes
// layout on hover (tools only fade in).

import AppKit
import SwiftUI

// MARK: - Mode switching (main window <-> mini player)

@MainActor
public enum MiniPlayerMode {
    public static let miniID = "mini-player"
    public static let mainID = "main"

    /// Set by the configurator once the mini window exists.
    fileprivate(set) static weak var miniWindow: NSWindow?
    private static weak var hiddenMain: NSWindow?

    public static var isActive: Bool { miniWindow?.isVisible == true }

    /// True when `window` is the mini-player window (key-monitor role).
    public static func isMiniWindow(_ window: NSWindow?) -> Bool {
        guard let window, let miniWindow else { return false }
        return window === miniWindow
    }

    private static func mainWindow() -> NSWindow? {
        NSApp.windows.first { $0.identifier?.rawValue == mainID && $0 !== miniWindow }
    }

    /// Shows the mini player and hides the main window.
    public static func enter(openWindow: OpenWindowAction) {
        let main = mainWindow() ?? NSApp.keyWindow.flatMap { $0 === miniWindow ? nil : $0 }
        openWindow(id: miniID)
        if let main, main.isVisible, main.styleMask.contains(.titled), main.canHide {
            main.orderOut(nil)
            hiddenMain = main
            DisplayClock.shared.refreshDriverSource()
        }
        NSApp.activate(ignoringOtherApps: true)
    }

    /// Closes the mini player and brings the main window back.
    public static func exit(openWindow: OpenWindowAction) {
        let main = hiddenMain ?? mainWindow()
        hiddenMain = nil
        if let main {
            main.makeKeyAndOrderFront(nil)
        } else {
            openWindow(id: mainID)  // a closed Window scene reopens
        }
        NSApp.activate(ignoringOtherApps: true)
        miniWindow?.orderOut(nil)
        DisplayClock.shared.refreshDriverSource()
    }

    public static func toggle(openWindow: OpenWindowAction) {
        isActive ? exit(openWindow: openWindow) : enter(openWindow: openWindow)
    }

    /// Finder / Dock opened a file: keep the mini player in front when it
    /// is the active surface, instead of popping the main window up.
    public static func frontIfActive() -> Bool {
        guard isActive, let mini = miniWindow else { return false }
        mini.orderFrontRegardless()
        return true
    }
}

// MARK: - View

public struct MiniPlayerView: View {
    public static let size = CGSize(width: 360, height: 96)
    static let corner: CGFloat = 14

    @Environment(PlayerViewModel.self) private var shell
    @Environment(\.openWindow) private var openWindow
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @AppStorage("miniPlayerPinned") private var pinned = true
    @State private var hovering = false
    @State private var shortSkipPopoverOpen = false
    @State private var dropTargeted = false
    @State private var showVolume = false
    @State private var gain = 0.0

    public init() {}

    /// 工具列可見條件：懸停或短曲跳過 Popover 開啟中（開著 Popover
    /// 移開滑鼠時，工具列與按鈕不會消失）。
    private var showTopTools: Bool {
        hovering || shortSkipPopoverOpen
    }

    private var canPlay: Bool {
        shell.hasSong || !shell.queueCoordinator.queue.queue.isEmpty || shell.transport.isPlaying
    }

    public var body: some View {
        VStack(spacing: 0) {
            topStrip
                .frame(height: 22)
            mainRow
                .frame(height: 44)
            MiniSeekRow(showVolume: $showVolume, gain: $gain)
                .frame(height: 20)
                .padding(.top, 4)
        }
        .padding(.horizontal, DesignTokens.space12)
        .padding(.bottom, 6)
        .frame(width: Self.size.width, height: Self.size.height)
        .background(.regularMaterial)
        .overlay {
            if dropTargeted {
                RoundedRectangle(cornerRadius: Self.corner)
                    .strokeBorder(DesignTokens.accentAmber, lineWidth: 2)
                    .allowsHitTesting(false)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: Self.corner))
        .overlay(alignment: .top) {
            miniToast
                .padding(.top, 2)
                .frame(maxWidth: Self.size.width - DesignTokens.space12 * 2)
        }
        .animation(.easeOut(duration: 0.15), value: shell.toasts.toasts.last?.id)
        .overlay {
            RoundedRectangle(cornerRadius: Self.corner)
                .strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.5)
                .allowsHitTesting(false)
        }
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .animation(.easeOut(duration: 0.15), value: showTopTools)
        .onDrop(of: [.fileURL], isTargeted: $dropTargeted) { providers in
            Task { await shell.open(urls: await MIDIFileIntake.urls(from: providers)) }
            return true
        }
        .contextMenu { menu }
        .background(MiniWindowConfigurator(pinned: pinned))
        .environment(\.midiUIActive, shell.miniPlayerUIActive)
        .background(WindowVisibilityReporter { shell.setWindowVisible(.miniPlayer, $0) })
        .onAppear { gain = shell.sliderGainDB }
        .onChange(of: gain) { _, value in
            if value != shell.sliderGainDB { shell.scheduleMasterGain(value) }
        }
        .onChange(of: shell.sliderGainDB) { _, value in
            if abs(gain - value) > 0.01 { gain = value }
        }
    }

    // MARK: Top strip (status in the middle, tools fade in on hover)

    private var statusLine: String {
        guard let i = shell.queueCoordinator.queueIndex, let n = shell.queueCoordinator.queueCount
        else { return "" }
        return "\(i) / \(n)"
    }

    private var topStrip: some View {
        HStack(spacing: DesignTokens.space4) {
            stripButton("xmark", on: false, label: L10n.tr("ui.be7a6872ca")) {
                MiniPlayerMode.miniWindow?.close()
            }
            .opacity(showTopTools ? 1 : 0)
            .allowsHitTesting(showTopTools)
            .frame(width: 56, alignment: .leading)
            Spacer(minLength: 0)
            HStack(spacing: 6) {
                if !statusLine.isEmpty {
                    Text(statusLine)
                        .font(DesignTokens.auxFont)
                        .foregroundStyle(Color.secondary)
                        .lineLimit(1)
                }
                shortSkipIdleBadge
            }
            .fixedSize()
            .opacity(showTopTools ? 0 : 1)
            .overlay {
                // Same box, swapped content: hover tools replace the status.
                HStack(spacing: DesignTokens.space4) {
                    stripButton(
                        "shuffle", on: shell.queueCoordinator.queue.shuffleEnabled,
                        label: L10n.tr("ui.96f8065ea8")
                    ) { shell.queueCoordinator.toggleShuffle() }
                    stripButton(
                        shell.queueCoordinator.queue.repeatMode == .one ? "repeat.1" : "repeat",
                        on: shell.queueCoordinator.queue.repeatMode != .off,
                        label: L10n.tr("ui.945ef04d63")
                    ) { shell.queueCoordinator.cycleQueueRepeat() }
                    ShortSkipControl(
                        compact: true, arrowEdge: .top,
                        onPopoverPresentedChange: { shortSkipPopoverOpen = $0 }
                    )
                    .miniNoDrag("strip-short-skip")
                }
                .fixedSize()
                .opacity(showTopTools ? 1 : 0)
                .allowsHitTesting(showTopTools)
            }
            Spacer(minLength: 0)
            HStack(spacing: DesignTokens.space4) {
                stripButton(
                    pinned ? "pin.fill" : "pin", on: pinned,
                    label: pinned ? L10n.tr("ui.a385a15d13") : L10n.tr("ui.15a2114495")
                ) { pinned.toggle() }
                .opacity(showTopTools ? 1 : 0)
                .allowsHitTesting(showTopTools)
                // The tile used to be the "back to main window" button; the
                // expand control now stays visible even without hovering.
                stripButton(
                    "arrow.up.left.and.arrow.down.right", on: false, label: L10n.tr("ui.7225bebcb8")
                ) { MiniPlayerMode.exit(openWindow: openWindow) }
            }
            .frame(width: 56, alignment: .trailing)
        }
        .padding(.top, 2)
    }

    /// 閒置態的短曲跳過狀態膠囊（啟用時顯示於曲數旁）：一眼掌握門檻。
    @ViewBuilder private var shortSkipIdleBadge: some View {
        if shell.queueCoordinator.effectiveShortTrackSkip.enabled {
            HStack(spacing: 2) {
                Image(systemName: "timer")
                    .font(.system(size: 9, weight: .semibold))
                Text("≤\(shell.queueCoordinator.effectiveShortTrackSkip.thresholdSeconds)s")
                    .font(.system(size: 10, weight: .semibold))
                    .monospacedDigit()
                    .lineLimit(1)
                    .fixedSize()
            }
            .foregroundStyle(DesignTokens.accentAmber)
            .padding(.horizontal, 5)
            .frame(height: 16)
            .background(Capsule().fill(DesignTokens.accentAmber.opacity(0.16)))
            .overlay(
                Capsule().strokeBorder(DesignTokens.accentAmber.opacity(0.35), lineWidth: 0.5)
            )
            .accessibilityLabel(L10n.tr("shortSkip.button"))
        }
    }

    /// 精簡 Toast 浮層：主視窗在 Mini Player 模式卸載 ToastHost，這裡
    /// 顯示最新一則（單行截斷、點擊關閉），讓「沒有超過 N 秒的曲目」
    /// 等提示在 Mini Player 也可見且不撐大視窗。
    @ViewBuilder private var miniToast: some View {
        if let toast = shell.toasts.toasts.last {
            Button {
                shell.toasts.dismiss(id: toast.id)
            } label: {
                Text(toast.text)
                    .font(DesignTokens.auxFont)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .padding(.horizontal, DesignTokens.space8)
                    .padding(.vertical, 3)
                    .glassCapsule(.l2)
                    .foregroundStyle(Color.primary)
            }
            .buttonStyle(.plain)
            .miniNoDrag("toast")
            .transition(.opacity)
        }
    }

    private func stripButton(
        _ icon: String, on: Bool, label: String, action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(on ? DesignTokens.accentAmber : Color.secondary)
                .frame(width: 24, height: 20)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
        .help(label)
        .miniNoDrag("strip-" + label)
    }

    // MARK: Tile + title + transport

    private var mainRow: some View {
        HStack(spacing: DesignTokens.space12) {
            titleBlock
                .frame(maxWidth: .infinity, alignment: .leading)

            transport
        }
    }

    /// Effective STD for the current song (song override > lock > detected),
    /// or nil when idle. Reuses the LCD's formatter so both surfaces agree.
    private var standardTag: String? {
        guard shell.hasSong else { return nil }
        let value = RetroLCDFormatting.telemetry(shell.retroLCDInput).standard
        return value == "--" ? nil : value
    }

    private var titleBlock: some View {
        VStack(alignment: .leading, spacing: 2) {
            if shell.hasSong || !shell.queueCoordinator.queue.queue.isEmpty {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    MarqueeLabel(
                        text: shell.songTitle ?? shell.queueCoordinator.queue.currentItem?.title
                            ?? L10n.tr("ui.e6f221f665"),
                        font: DesignTokens.bodyFont.weight(.semibold)
                    )
                    .trackPathHelp(
                        shell.songMetadata?.url?.path ?? shell.queueCoordinator.queue.currentItem?
                            .fallbackPath ?? "")
                    if let tag = standardTag {
                        Text(tag)
                            .font(.system(size: 9, weight: .medium, design: .monospaced))
                            .foregroundStyle(Color.secondary)
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)
                            .frame(width: 40, height: 15)
                            .overlay(
                                Capsule().strokeBorder(
                                    Color.secondary.opacity(0.28), lineWidth: 0.5)
                            )
                            .accessibilityLabel(L10n.tr("ui.7e18f95942", "\(tag)"))
                    }
                }
                Text(shell.engineLine ?? " ")
                    .font(DesignTokens.auxFont)
                    .foregroundStyle(Color.secondary)
                    .lineLimit(1)
            } else {
                Button {
                    Task { await shell.openDocument() }
                } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(L10n.tr("ui.4a37ace58f"))
                            .font(DesignTokens.bodyFont.weight(.semibold))
                            .lineLimit(1)
                        Text(L10n.tr("ui.a3169afc9a"))
                            .font(DesignTokens.auxFont)
                            .foregroundStyle(Color.secondary)
                    }
                }
                .buttonStyle(.plain)
                .miniNoDrag("open-file")
            }
        }
    }

    private var transport: some View {
        HStack(spacing: DesignTokens.space4) {
            transportButton("backward.fill", size: 14, label: DesignTokens.Copy.previous) {
                Task { await shell.queueCoordinator.stepPrevious() }
            }
            transportButton(
                shell.transport.isPlaying ? "pause.fill" : "play.fill", size: 22,
                label: shell.transport.isPlaying ? DesignTokens.Copy.pause : DesignTokens.Copy.play
            ) {
                Task { await shell.transport.togglePlay() }
            }
            transportButton("forward.fill", size: 14, label: DesignTokens.Copy.next) {
                Task { await shell.queueCoordinator.stepNext() }
            }
        }
        .disabled(!canPlay)
        .miniNoDrag("transport")
    }

    private func transportButton(
        _ icon: String, size: CGFloat, label: String, action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: size, weight: .semibold))
                .foregroundStyle(Color.primary.opacity(0.82))
                .frame(width: 32, height: 34)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }

    // MARK: Context menu

    @ViewBuilder private var menu: some View {
        Button(pinned ? L10n.tr("ui.a385a15d13") : L10n.tr("ui.15a2114495")) { pinned.toggle() }
        Divider()
        Button(
            shell.queueCoordinator.queue.shuffleEnabled
                ? L10n.tr("ui.edb11b6db0") : L10n.tr("copy.shuffle")
        ) { shell.queueCoordinator.toggleShuffle() }
        Button(L10n.tr("ui.5415d40190")) { shell.queueCoordinator.cycleQueueRepeat() }
        shortSkipMenuToggle
        Divider()
        Button(L10n.tr("copy.openFile")) { Task { await shell.openDocument() } }
        Button(L10n.tr("ui.7225bebcb8")) { MiniPlayerMode.exit(openWindow: openWindow) }
    }

    /// 右鍵選單的跳過短曲切換（與系統「播放」選單一致）：啟用時顯示
    /// 勾選與目前門檻。
    @ViewBuilder private var shortSkipMenuToggle: some View {
        let preference = shell.queueCoordinator.effectiveShortTrackSkip
        if preference.enabled {
            Button {
                shell.queueCoordinator.setShortTrackSkipEnabled(false)
            } label: {
                Label(
                    L10n.tr(
                        "format.label", L10n.tr("shortSkip.toggle"),
                        "≤\(preference.thresholdSeconds)s"),
                    systemImage: "checkmark")
            }
        } else {
            Button(L10n.tr("shortSkip.toggle")) {
                shell.queueCoordinator.setShortTrackSkipEnabled(true)
            }
        }
    }
}

// MARK: - Seek row (elapsed, bar, remaining, volume)

private struct MiniSeekRow: View {
    @Environment(PlayerViewModel.self) private var shell
    @Binding var showVolume: Bool
    @Binding var gain: Double

    @State private var dragging = false
    @State private var dragFraction = 0.0
    @State private var barHover = false

    private var duration: Double? {
        guard let d = shell.durationSeconds, d > 0 else { return nil }
        return d
    }

    private var currentFraction: Double {
        guard let d = duration else { return 0 }
        return min(max(shell.displaySeconds / d, 0), 1)
    }

    private var shownSeconds: Double {
        dragging ? dragFraction * (duration ?? 0) : shell.displaySeconds
    }

    var body: some View {
        HStack(spacing: DesignTokens.space8) {
            Text(DesignTokens.Copy.formatClock(shownSeconds))
                .frame(width: 38, alignment: .leading)
            bar
            Text(remainingText)
                .frame(width: 42, alignment: .trailing)
            Button {
                showVolume.toggle()
            } label: {
                Image(systemName: volumeIcon)
                    .font(.system(size: 11))
                    .foregroundStyle(Color.secondary)
                    .frame(width: 22, height: 20)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(L10n.tr("ui.1aa999a596"))
            .miniNoDrag("volume")
            .popover(isPresented: $showVolume, arrowEdge: .bottom) {
                VStack(spacing: DesignTokens.space8) {
                    Slider(value: $gain, in: -60...6)
                        .frame(width: 150)
                        .accessibilityLabel(L10n.tr("ui.1aa999a596"))
                    Text(String(format: "%+.0f dB", gain))
                        .font(DesignTokens.auxFont)
                        .foregroundStyle(Color.secondary)
                        .monospacedDigit()
                        .frame(width: 52)
                }
                .padding(DesignTokens.space12)
            }
        }
        .font(DesignTokens.auxFont)
        .foregroundStyle(Color.secondary)
        .monospacedDigit()
    }

    private var remainingText: String {
        guard let d = duration else { return "--:--" }
        return "-" + DesignTokens.Copy.formatClock(max(0, d - shownSeconds))
    }

    private var volumeIcon: String {
        if shell.isMasterMuted { return "speaker.slash.fill" }
        return switch gain {
        case ..<(-40): "speaker.fill"
        case ..<(-20): "speaker.wave.1.fill"
        case ..<(-8): "speaker.wave.2.fill"
        default: "speaker.wave.3.fill"
        }
    }

    private var bar: some View {
        GeometryReader { geo in
            let active = barHover || dragging
            let height: CGFloat = active ? 6 : 4
            let fraction = dragging ? dragFraction : currentFraction
            ZStack(alignment: .leading) {
                Capsule().fill(Color.primary.opacity(0.14))
                if let loop = shell.transport.loopRange {
                    Capsule()
                        .fill(DesignTokens.accentAmber.opacity(0.28))
                        .padding(.leading, geo.size.width * loop.lowerBound)
                        .padding(.trailing, geo.size.width * (1 - loop.upperBound))
                }
                Capsule()
                    .fill(DesignTokens.accentAmber)
                    .frame(width: max(0, geo.size.width * fraction))
            }
            .frame(height: height)
            .frame(maxHeight: .infinity)
            .animation(.easeOut(duration: 0.12), value: active)
            .contentShape(Rectangle())
            .onHover { barHover = $0 }
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        guard duration != nil else { return }
                        dragging = true
                        dragFraction = clamp(value.location.x / max(1, geo.size.width))
                    }
                    .onEnded { value in
                        let f = clamp(value.location.x / max(1, geo.size.width))
                        if duration != nil { Task { await shell.transport.seek(fraction: f) } }
                        dragging = false
                    }
            )
        }
        .miniNoDrag("seek")
        .accessibilityElement()
        .accessibilityLabel(DesignTokens.Copy.progressLabel)
        .accessibilityValue(DesignTokens.Copy.formatClock(shownSeconds))
        .accessibilityAdjustableAction { direction in
            Task {
                await shell.transport.seekBy(
                    seconds: direction == .increment
                        ? DesignTokens.seekStepShort : -DesignTokens.seekStepShort)
            }
        }
    }

    private func clamp(_ v: CGFloat) -> Double { Double(min(max(v, 0), 1)) }
}

// MARK: - Controls that must not start a window drag

/// Frames (in window coordinates) of everything clickable in the strip. A
/// press outside all of them is background and drags the window.
@MainActor
final class MiniNoDragZones {
    static let shared = MiniNoDragZones()
    private var zones: [String: CGRect] = [:]

    func set(_ id: String, _ rect: CGRect) { zones[id] = rect }
    func remove(_ id: String) { zones[id] = nil }
    func contains(_ point: CGPoint) -> Bool { zones.values.contains { $0.contains(point) } }
}

extension View {
    /// Marks this view as a control: presses on it never move the window.
    fileprivate func miniNoDrag(_ id: String) -> some View {
        onGeometryChange(for: CGRect.self) {
            $0.frame(in: .global)
        } action: { rect in
            MiniNoDragZones.shared.set(id, rect)
        }
        .onDisappear { MiniNoDragZones.shared.remove(id) }
    }
}

// MARK: - NSWindow tweaks (borderless strip, floating level)

private struct MiniWindowConfigurator: NSViewRepresentable {
    let pinned: Bool

    func makeNSView(context: Context) -> ConfigView { ConfigView() }

    func updateNSView(_ view: ConfigView, context: Context) {
        view.pinned = pinned
        view.apply()
    }

    final class ConfigView: NSView {
        var pinned = true

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let window else {
                if let dragMonitor { NSEvent.removeMonitor(dragMonitor) }
                dragMonitor = nil
                return
            }
            MiniPlayerMode.miniWindow = window
            window.isMovableByWindowBackground = false
            installDragMonitor(for: window)
            window.isOpaque = false
            window.backgroundColor = .clear
            window.hasShadow = true
            window.collectionBehavior.insert([.fullScreenAuxiliary, .fullScreenNone])
            window.setFrameAutosaveName("MiniPlayerWindow")
            applySize(window)
            apply()
        }

        /// The strip is a fixed 360x96: the autosaved frame may still hold the
        /// old 110 pt height, so pin content size and min/max explicitly.
        private func applySize(_ window: NSWindow) {
            let target = NSSize(
                width: MiniPlayerView.size.width, height: MiniPlayerView.size.height)
            if window.contentLayoutRect.size != target {
                window.setContentSize(target)
            }
            window.minSize = target
            window.maxSize = target
        }

        func apply() {
            if let window { applySize(window) }
            window?.level = pinned ? .floating : .normal
        }

        // MARK: Manual window drag
        //
        // The strip is borderless, so nothing moves it by default. Instead of
        // relying on SwiftUI's window-drag gesture (which never moved the
        // window in real use), we watch mouse events for this window and move
        // it ourselves. A press on a control (button, seek bar, volume) is
        // left alone: those register their frames in `MiniNoDragZones`.

        private var dragMonitor: Any?
        /// Pointer position (CG global space, origin top-left) and window
        /// origin captured at mouse-down. Every drag step is measured from
        /// these two fixed anchors, so a late or coalesced event cannot make
        /// the window overshoot.
        private var dragStartPointer: CGPoint?
        private var dragStartOrigin: NSPoint = .zero

        private func installDragMonitor(for window: NSWindow) {
            if let dragMonitor { NSEvent.removeMonitor(dragMonitor) }
            dragMonitor = NSEvent.addLocalMonitorForEvents(
                matching: [.leftMouseDown, .leftMouseDragged, .leftMouseUp]
            ) { [weak self, weak window] event in
                guard let self, let window, event.window === window else { return event }
                switch event.type {
                case .leftMouseDown:
                    self.dragStartPointer = nil
                    if self.pressIsOnBackground(event, in: window) {
                        self.dragStartPointer = Self.globalPointer(event)
                        self.dragStartOrigin = window.frame.origin
                    }
                case .leftMouseDragged:
                    if let start = self.dragStartPointer {
                        let now = Self.globalPointer(event)
                        // CG space grows downward, AppKit screen space upward.
                        window.setFrameOrigin(
                            NSPoint(
                                x: self.dragStartOrigin.x + (now.x - start.x),
                                y: self.dragStartOrigin.y - (now.y - start.y)))
                        return nil
                    }
                case .leftMouseUp:
                    self.dragStartPointer = nil
                default:
                    break
                }
                return event
            }
        }

        private static func globalPointer(_ event: NSEvent) -> CGPoint {
            if let cg = event.cgEvent { return cg.location }
            let p = NSEvent.mouseLocation
            let top = NSScreen.screens.first?.frame.maxY ?? 0
            return CGPoint(x: p.x, y: top - p.y)
        }

        /// True when the press is not on a control. Controls register their
        /// frames in `MiniNoDragZones` (window coordinates, origin top-left).
        private func pressIsOnBackground(_ event: NSEvent, in window: NSWindow) -> Bool {
            let pointer = Self.globalPointer(event)
            let topOfScreen = NSScreen.screens.first?.frame.maxY ?? 0
            let local = CGPoint(
                x: pointer.x - window.frame.minX,
                y: pointer.y - (topOfScreen - window.frame.maxY))
            return !MiniNoDragZones.shared.contains(local)
        }
    }
}
