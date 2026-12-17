// SPDX-License-Identifier: GPL-3.0-or-later
// Toast (p.12) — operation results auto-dismiss in 2.5s, max 2 stacked
// (oldest drops). Engine-error wiring lands in SettingsStore; the center API is final.

import SwiftUI

/// One toast message (identity by id; equatable for tests).
public struct ToastMessage: Sendable, Equatable, Identifiable {
    public var id: UUID
    public var text: String
    public var action: ToastAction?
    /// 次要動作（例如「不再提醒」），顯示在主要動作右邊。
    public var secondary: ToastAction?

    public init(
        id: UUID = UUID(), text: String, action: ToastAction? = nil,
        secondary: ToastAction? = nil
    ) {
        self.id = id
        self.text = text
        self.action = action
        self.secondary = secondary
    }
}

public enum ToastAction: Sendable, Hashable {
    case switchMT32, switchAutomatic, muteBackendHint, applyMT32, openMT32, openROMSettings, openSoundFont,
        undoDeleteList, undoQueue
    var title: String {
        switch self {
        case .undoDeleteList, .undoQueue: DesignTokens.Copy.undo
        case .switchMT32: L10n.tr("Toast.switchMT32")
        case .switchAutomatic: L10n.tr("Toast.switchAutomatic")
        case .muteBackendHint: L10n.tr("Toast.muteBackendHint")
        case .applyMT32: L10n.tr("Toast.applyMT32")
        case .openMT32, .openROMSettings, .openSoundFont: L10n.tr("ui.d212a02d2b")
        }
    }
}

/// Toast stack state. Queues cap at `toastMaxCount` (oldest drops first);
/// each toast self-dismisses after `toastLifetime`.
@MainActor
@Observable
public final class ToastCenter {
    public private(set) var toasts: [ToastMessage] = []

    public init() {}

    public func enqueue(_ text: String, action: ToastAction? = nil, secondary: ToastAction? = nil) {
        toasts.append(ToastMessage(text: text, action: action, secondary: secondary))
        while toasts.count > DesignTokens.toastMaxCount {
            toasts.removeFirst()
        }
        let id = toasts.last?.id
        Task { @MainActor [weak self] in
            try? await Task.sleep(
                for: .seconds(
                    action == nil ? DesignTokens.toastLifetime : DesignTokens.toastActionLifetime))
            guard !Task.isCancelled else { return }
            if let id {
                self?.dismiss(id: id)
            }
        }
    }

    public func dismiss(id: ToastMessage.ID) {
        toasts.removeAll { $0.id == id }
    }
}

/// Floating glass toast stack (top-center overlay; L2).
public struct ToastHost: View {
    @Bindable private var center: ToastCenter
    @Environment(PlayerViewModel.self) private var player
    @Environment(\.openSettings) private var openSettings

    public init(center: ToastCenter) {
        self.center = center
    }

    public var body: some View {
        VStack(spacing: DesignTokens.space8) {
            ForEach(center.toasts) { toast in
                HStack {
                    Text(toast.text)
                    ForEach([toast.action, toast.secondary].compactMap { $0 }, id: \.self) {
                        action in
                        Button(action.title) {
                            center.dismiss(id: toast.id)
                            switch action {
                            case .switchMT32: Task { await player.setBackend(.fixed(.mt32)) }
                            case .switchAutomatic: Task { await player.setBackend(.automatic) }
                            case .muteBackendHint:
                                player.settings.backendMismatchHintEnabled = false
                            case .applyMT32: Task { await player.applyMT32Selection() }
                            case .openMT32:
                                player.settingsScrollTarget = "mt32"
                                player.settingsPinned = true
                                openSettings()
                            case .openROMSettings:
                                player.settingsScrollTarget = "rom"
                                player.settingsPinned = true
                                openSettings()
                            case .openSoundFont:
                                player.settingsScrollTarget = "soundfonts"
                                player.settingsPinned = true
                                openSettings()
                            case .undoDeleteList: player.queueCoordinator.restoreDeletedList()
                            case .undoQueue: player.queueCoordinator.undoQueueRemove()
                            }
                        }
                    }
                }
                .font(DesignTokens.bodyFont)
                .foregroundStyle(Color.primary)
                .padding(.horizontal, DesignTokens.space16)
                .padding(.vertical, DesignTokens.space8)
                .glassCapsule(.l2)
                .transition(.opacity.combined(with: .move(edge: .top)))
                .onTapGesture { center.dismiss(id: toast.id) }
                .accessibilityAddTraits(.isStaticText)
            }
        }
        .animation(DesignTokens.modeSwitchAnimation, value: center.toasts)
    }
}
