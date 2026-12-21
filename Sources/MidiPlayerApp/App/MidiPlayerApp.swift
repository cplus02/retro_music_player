// SPDX-License-Identifier: GPL-3.0-or-later
// app entry — window sizing (1180x760 default, 960x620 min,
// fullscreen), view-model environment + focused-value bridge.
// single-window system open handling (.onOpenURL + AppDelegate
// application(_:open:)) reuses the one main window + same PlayerViewModel /
// MIDIPlayerEngine; dev-run loads the freshly rendered AppIcon for preview.
// The main window is a single `Window` scene: a WindowGroup opened (and
// restored) one more full player window per Finder open, stacked exactly on
// top of each other, each rendering the whole UI.

import AppKit
import Foundation
import MidiPlayerAppKit
import RMPWire
import SwiftUI

@MainActor
private final class ControlInbox {
    private var service: PlayerControlService?
    private var waiting: [CheckedContinuation<PlayerControlService, Never>] = []

    func start(_ service: PlayerControlService) {
        self.service = service
        for request in waiting { request.resume(returning: service) }
        waiting.removeAll()
    }

    func reply(to data: Data) async -> RMPWire.Reply {
        if let service { return await service.reply(to: data) }
        let ready = await withCheckedContinuation { waiting.append($0) }
        return await ready.reply(to: data)
    }
}

/// Bridges NSApplication open events to the single shared ViewModel.
/// SwiftUI's `.onOpenURL` covers most launches, but the delegate guarantees
/// cold-start + multi-file batches arrive together without opening a second
/// window (v1.8 B3).
final class OpenBridge: NSObject, NSApplicationDelegate {
    @MainActor static var headless = CommandLine.arguments.contains("--headless")
    @MainActor static var open: OpenWindowAction?
    @MainActor static var onLaunch: (() -> Void)?

    func applicationWillFinishLaunching(_ notification: Notification) {
        if Self.headless { NSApp.setActivationPolicy(.accessory) }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // A previous windowless session can leave no scene for macOS to
        // restore. A foreground launch must still show a player.
        if !Self.headless,
            !NSApp.windows.contains(where: {
                let id = $0.identifier?.rawValue
                return (id == MiniPlayerMode.mainID || id == MiniPlayerMode.miniID)
                    && ($0.isVisible || $0.isMiniaturized)
            })
        {
            Self.open?(id: MiniPlayerMode.mainID)
        }
        Self.onLaunch?()
        Self.onLaunch = nil
    }

    @MainActor static func present(mini: Bool = false) {
        guard let open else { return }
        if headless {
            headless = false
            NSApp.setActivationPolicy(.regular)
        }
        if mini {
            MiniPlayerMode.enter(openWindow: open)
        } else {
            MiniPlayerMode.exit(openWindow: open)
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool)
        -> Bool
    {
        guard !flag else { return true }
        Self.present()
        return false
    }

    @MainActor static var pendingURLs: [URL] = []
    @MainActor static var deliver: (([URL]) -> Void)?
    @MainActor static var onFlushSession: (() -> Void)?
    @MainActor static var coalesceTask: Task<Void, Never>?

    func applicationWillResignActive(_ notification: Notification) {
        MainActor.assumeIsolated { Self.onFlushSession?() }
    }

    func applicationWillTerminate(_ notification: Notification) {
        MainActor.assumeIsolated {
            Self.onFlushSession?()
            SystemNowPlayingBridge.uninstallIfNeeded()
            KeyboardShortcutMonitor.uninstall()
        }
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        Task { @MainActor in
            if Self.headless { Self.present() }
            if let deliver = Self.deliver {
                deliver(urls)
            } else {
                Self.pendingURLs.append(contentsOf: urls)
            }
        }
    }
}

@main
struct MidiPlayerApp: App {
    @NSApplicationDelegateAdaptor(OpenBridge.self) private var bridge
    @State private var viewModel: PlayerViewModel
    @State private var commandActions: AppCommandActions
    @Environment(\.openWindow) private var openWindow

    init() {
        // A separate acceptance instance can use disposable state without
        // touching the user's settings, queue or managed ROM library.
        let args = CommandLine.arguments
        let model: PlayerViewModel
        if args.contains("--l10n-check") || args.contains("--l10n-probe") {
            L10n.apply(SettingsStore().appLanguage)
        }
        if args.contains("--l10n-check") {
            print(DesignTokens.Copy.play, (0...2).map(DesignTokens.Copy.trackCount))
            exit(0)
        }
        if args.contains("--l10n-probe") {
            print(L10n.tr("l10n.probe"))
            exit(0)
        }
        // Claim the endpoint before opening stores. Clients can connect during
        // startup, but commands must wait for both the model and scene actions.
        let inbox = ControlInbox()
        let root = args.firstIndex(of: "--acceptance-root").flatMap { args.dropFirst($0 + 1).first }
        do {
            try RMPWire.serve(acceptanceRoot: root) { await inbox.reply(to: $0) }
        } catch RMPWireError.alreadyServing {
            if OpenBridge.headless { exit(0) }
            Task.detached {
                do {
                    let data = try JSONEncoder().encode(["view", "main"])
                    _ = try await RMPWire.requestExisting(data, acceptanceRoot: root)
                    exit(0)
                } catch {
                    NSLog("Cannot open existing player: %@", error.localizedDescription)
                    exit(1)
                }
            }
            dispatchMain()
        } catch {
            NSLog("rmp unavailable: %@", error.localizedDescription)
            if OpenBridge.headless { exit(1) }
        }
        if let index = args.firstIndex(of: "--acceptance-root"), index + 1 < args.count {
            let root = URL(fileURLWithPath: args[index + 1], isDirectory: true)
            let suite =
                "MIDIPlayer.Acceptance.\(root.deletingLastPathComponent().lastPathComponent)"
            guard let acceptanceDefaults = UserDefaults(suiteName: suite) else {
                // Acceptance mode must never fall back to the user's real defaults.
                fatalError("--acceptance-root: invalid defaults suite \(suite)")
            }
            let settings = SettingsStore(defaults: acceptanceDefaults)
            L10n.apply(settings.appLanguage)
            if let fontIndex = args.firstIndex(of: "--acceptance-soundfont"),
                fontIndex + 1 < args.count
            {
                settings.soundFontEntries = [
                    SoundFontEntry(url: URL(fileURLWithPath: args[fontIndex + 1]))
                ]
            }
            var acceptanceEndpoint = GitHubReleaseClient.latestReleaseAPIEndpoint
            if let urlIndex = args.firstIndex(of: "--acceptance-update-url"),
                urlIndex + 1 < args.count,
                let parsed = URL(string: args[urlIndex + 1]),
                let host = parsed.host?.lowercased(),
                parsed.scheme?.lowercased() == "http",
                host == "127.0.0.1" || host == "localhost"
            {
                acceptanceEndpoint = parsed
            }
            let acceptanceVersion: String? =
                if let verIndex = args.firstIndex(of: "--acceptance-app-version"),
                    verIndex + 1 < args.count
                {
                    args[verIndex + 1]
                } else {
                    nil
                }
            if args.contains("--acceptance-auto-check") {
                settings.automaticallyChecksForUpdates = true
            }
            let updates = UpdateCoordinator(
                settings: settings,
                client: GitHubReleaseClient(apiEndpoint: acceptanceEndpoint),
                currentVersionProvider: {
                    acceptanceVersion ?? GitHubReleaseClient.currentAppVersionString()
                })
            model = PlayerViewModel(
                settings: settings,
                playlistStore: PlaylistStore(
                    baseDirectory: root.appendingPathComponent("Playlists")),
                romLibrary: MT32ROMLibrary(directory: root.appendingPathComponent("MT32ROMs")),
                demoDirectory: root.appendingPathComponent("Demos"),
                library: LibraryStore(directory: root.appendingPathComponent("Library")),
                songPreferences: try? SongPreferencesStore(
                    url: root.appendingPathComponent("song_prefs.sqlite")),
                updates: updates)
        } else {
            let settings = SettingsStore()
            L10n.apply(settings.appLanguage)
            model = PlayerViewModel(settings: settings)
        }
        let actions = AppCommandActions()
        _viewModel = State(initialValue: model)
        _commandActions = State(initialValue: actions)
        OpenBridge.onFlushSession = { model.queueCoordinator.flushSessionNow() }
        OpenBridge.onLaunch = {
            inbox.start(PlayerControlService(vm: model, actions: actions))
        }
        if OpenBridge.headless { model.beginHeadlessSession() }
        actions.showMainWindow = { OpenBridge.present() }
        actions.enterMiniPlayer = { OpenBridge.present(mini: true) }
        actions.exitMiniPlayer = { OpenBridge.present() }
    }

    var body: some Scene {
        let _ = OpenBridge.open = openWindow
        let launch: SceneLaunchBehavior = OpenBridge.headless ? .suppressed : .automatic
        let restore: SceneRestorationBehavior = OpenBridge.headless ? .disabled : .automatic
        Window("Retro Music Player", id: Self.mainWindowID) {
            AppleMusicWindow()
                .focusedSceneValue(\.playerViewModel, viewModel)
                .environment(viewModel)
                .environment(\.locale, L10n.interfaceLocale)
                .environment(commandActions)
                .frame(
                    minWidth: DesignTokens.windowMinWidth,
                    minHeight: DesignTokens.windowMinHeight
                )
                .onOpenURL { url in handleOpen(urls: [url]) }
                .onAppear {
                    KeyboardShortcutMonitor.install(
                        viewModel: viewModel, actions: commandActions)
                    Task { @MainActor in
                        installDevIconIfNeeded()
                        SystemNowPlayingBridge.installIfNeeded(viewModel: viewModel)
                        applyAcceptanceShow()
                        OpenBridge.deliver = { urls in handleOpen(urls: urls) }
                        if !OpenBridge.pendingURLs.isEmpty {
                            let urls = OpenBridge.pendingURLs
                            OpenBridge.pendingURLs = []
                            handleOpen(urls: urls)
                        }
                        await viewModel.updates.checkInBackgroundIfNeeded()
                    }
                }
        }
        .defaultLaunchBehavior(launch)
        .restorationBehavior(restore)
        .defaultSize(
            width: DesignTokens.windowDefaultWidth,
            height: DesignTokens.windowDefaultHeight
        )
        .commands {
            AppCommands(viewModel: viewModel, actions: commandActions)
        }
        // Mini player: compact always-handy window (replaces vinyl mode).
        Window(L10n.tr("ui.eda31aaf1f"), id: MiniPlayerMode.miniID) {
            MiniPlayerView()
                .focusedSceneValue(\.playerViewModel, viewModel)
                .environment(viewModel)
                .environment(\.locale, L10n.interfaceLocale)
                .environment(commandActions)
                .onAppear {
                    commandActions.miniPlayerActive = true
                }
        }
        .defaultLaunchBehavior(launch)
        .restorationBehavior(restore)
        .windowStyle(.plain)
        .windowResizability(.contentSize)
        .defaultSize(width: MiniPlayerView.size.width, height: MiniPlayerView.size.height)
        // Safari-style Settings window (top icon tabs + centered forms).
        Settings {
            SafariSettingsView()
                .background(SettingsWindowMarker())
                .environment(viewModel)
                .environment(\.locale, L10n.interfaceLocale)
        }
        .restorationBehavior(restore)
        // About & open-source licenses (also a Settings tab).
        Window(L10n.tr("ui.ac20d6a80c"), id: "about-licenses") {
            AboutLicensesView()
                .environment(\.locale, L10n.interfaceLocale)
                #if DEBUG
                    .safeAreaInset(edge: .bottom) { Text(verbatim: L10n.tr("l10n.probe")) }
                #endif
        }
        .defaultLaunchBehavior(launch)
        .restorationBehavior(restore)
        .windowResizability(.contentSize)
        .defaultSize(width: 580, height: 520)
        // Non-modal Software Update check window (opened from App Menu below About).
        Window(L10n.tr("update.window.title"), id: SoftwareUpdateWindowView.windowID) {
            SoftwareUpdateWindowView()
                .environment(viewModel)
                .environment(\.locale, L10n.interfaceLocale)
        }
        .defaultLaunchBehavior(launch)
        .restorationBehavior(restore)
        .windowResizability(.contentSize)
    }

    /// Acceptance-only (`--acceptance-root` runs): `--acceptance-show
    /// playlist|library|file|settings` opens one surface for screenshot review.
    @MainActor
    private func applyAcceptanceShow() {
        let args = CommandLine.arguments
        guard args.contains("--acceptance-root"),
            let i = args.firstIndex(of: "--acceptance-show"), i + 1 < args.count
        else { return }
        switch args[i + 1] {
        case "playlist": viewModel.playlistVisible = true
        case "library":
            viewModel.drawerTab = .library
            viewModel.playlistVisible = true
        case "file": viewModel.showFileSheet()
        case "settings": viewModel.settingsPinned = true
        default: break
        }
    }

    // MARK: - Single-window open

    /// Coalesces rapid successive deliveries (AppDelegate batch +
    /// per-URL .onOpenURL can double-fire for the same Finder gesture)
    /// into one sorted batch: one window, one queue update, no races.
    @MainActor
    private func handleOpen(urls: [URL]) {
        // In mini-player mode a Finder/Dock open keeps the mini player.
        if !MiniPlayerMode.frontIfActive() { bringMainWindowFront() }
        OpenBridge.pendingURLs.append(contentsOf: urls)
        OpenBridge.coalesceTask?.cancel()
        OpenBridge.coalesceTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled else { return }
            let batch = OpenBridge.pendingURLs
            OpenBridge.pendingURLs = []
            guard !batch.isEmpty else { return }
            _ = await viewModel.queueCoordinator.handleSystemOpen(urls: batch)
        }
    }

    static let mainWindowID = "main"

    /// Shows the one main window, also after it was closed (a closed
    /// `Window` scene is only ordered out).
    @MainActor
    private func bringMainWindowFront() {
        NSApp.activate(ignoringOtherApps: true)
        let main = NSApp.windows.first { $0.identifier?.rawValue == Self.mainWindowID }
        if let win = main ?? NSApp.windows.first(where: { $0.isVisible }) ?? NSApp.windows.first {
            win.makeKeyAndOrderFront(nil)
        }
    }

    /// Dev convenience (`swift run MidiPlayerApp` has no .app bundle):
    /// loads the freshly rendered master so the Dock/preview shows the icon.
    /// Runs from .onAppear: NSApp does not exist yet inside App.init.
    @MainActor
    private func installDevIconIfNeeded() {
        if NSApp.applicationIconImage != nil { return }
        if let bundled = Bundle.main.url(forResource: "AppIcon", withExtension: "icns"),
            let img = NSImage(contentsOf: bundled)
        {
            NSApp.applicationIconImage = img
            return
        }
        // Repo-relative fallback for `swift run` (executable sits in .build).
        let exe = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent()
        let candidates = [
            exe.appendingPathComponent("../../Design/AppIcon/AppIcon-1024.png"),
            URL(fileURLWithPath: "Design/AppIcon/AppIcon-1024.png"),
        ]
        for url in candidates {
            let path = url.standardizedFileURL.path
            if FileManager.default.fileExists(atPath: path),
                let img = NSImage(contentsOfFile: path)
            {
                NSApp.applicationIconImage = img
                break
            }
        }
    }
}

private struct SettingsWindowMarker: NSViewRepresentable {
    final class Marker: NSView {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            window?.identifier = NSUserInterfaceItemIdentifier(ShortcutWindowRole.settingsID)
        }
    }

    func makeNSView(context: Context) -> Marker { Marker() }
    func updateNSView(_ view: Marker, context: Context) {}
}
