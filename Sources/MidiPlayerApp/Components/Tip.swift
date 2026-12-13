// SPDX-License-Identifier: GPL-3.0-or-later
// U01: Tip (D7 flyover) + the icon-button every toolbar/control icon uses
// (each carries a tip and a VoiceOver label, enforced by construction).

import SwiftUI

/// Hover 0.6s flyover / keyboard-focus tip wrapper (design package p.12).
public struct Tip<Content: View>: View {
    private let text: String
    private let content: Content
    @State private var hovering = false
    @State private var focused = false
    @State private var hoverTask: Task<Void, Never>?
    @State private var showDelayed = false
    @FocusState private var focusState: Bool

    public init(_ text: String, @ViewBuilder content: () -> Content) {
        self.text = text
        self.content = content()
    }

    public var body: some View {
        // No .focusable(): native controls (Button etc.) already take
        // keyboard focus; @FocusState observes it for the focus tip.
        content
            .focused($focusState)
            .onChange(of: focusState) { _, focused in self.focused = focused }
            .onHover { hovering in
                self.hovering = hovering
                hoverTask?.cancel()
                hoverTask = nil
                if hovering {
                    hoverTask = Task { @MainActor in
                        try? await Task.sleep(for: .seconds(DesignTokens.tipDelay))
                        guard !Task.isCancelled else { return }
                        showDelayed = true
                    }
                } else {
                    showDelayed = false
                }
            }
            .popover(isPresented: tipVisible, arrowEdge: .bottom) {
                Text(text)
                    .font(DesignTokens.bodyFont)
                    .padding(DesignTokens.space8)
                    .presentationCompactAdaptation(.popover)
            }
    }

    private var tipVisible: Binding<Bool> {
        Binding(
            get: { focused || showDelayed },
            set: {
                if !$0 {
                    focused = false
                    showDelayed = false
                }
            }
        )
    }
}

extension View {
    /// Attaches a D7 tip to any control.
    public func tip(_ text: String) -> some View {
        Tip(text) { self }
    }
}

/// Toolbar/control icon button: glass capsule look, tip + label by force.
public struct TipIconButton: View {
    public enum Size: Sendable {
        /// 38pt transport secondary.
        case secondary
        /// 48pt transport primary.
        case primary
        /// 28pt heat zone, compact glyph (toolbar).
        case toolbar

        var diameter: CGFloat {
            switch self {
            case .secondary: DesignTokens.secondaryButtonSize
            case .primary: DesignTokens.playButtonSize
            case .toolbar: DesignTokens.minHeatSize
            }
        }
    }

    private let icon: String
    private let label: String
    private let tipText: String
    private let size: Size
    private let selected: Bool
    private let disabled: Bool
    private let action: () -> Void

    public init(
        icon: String, label: String, tip tipText: String, size: Size = .toolbar,
        selected: Bool = false, disabled: Bool = false, action: @escaping () -> Void
    ) {
        self.icon = icon
        self.label = label
        self.tipText = tipText
        self.size = size
        self.selected = selected
        self.disabled = disabled
        self.action = action
    }

    public var body: some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: glyphSize, weight: .medium))
                .foregroundStyle(
                    disabled
                        ? Color.secondary.opacity(DesignTokens.disabledGlyphOpacity)
                        : selected ? DesignTokens.accentAmber : Color.primary
                )
                .frame(width: size.diameter, height: size.diameter)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .accessibilityLabel(label)
        .tip(tipText)
    }

    private var glyphSize: CGFloat {
        switch size {
        case .primary: DesignTokens.playGlyphSize
        case .secondary: DesignTokens.secondaryGlyphSize
        case .toolbar: DesignTokens.toolbarGlyphSize
        }
    }
}

/// ⓘ info button opening the same tip as a popover (for non-hover contexts).
public struct InfoTipButton: View {
    private let text: String
    private let label: String
    @State private var shown = false

    public init(_ text: String, label: String) {
        self.text = text
        self.label = label
    }

    public var body: some View {
        Button {
            shown.toggle()
        } label: {
            Image(systemName: "info.circle")
                .font(.system(size: DesignTokens.infoGlyphSize))
                .foregroundStyle(Color.secondary)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
        .popover(isPresented: $shown, arrowEdge: .bottom) {
            Text(text)
                .font(DesignTokens.bodyFont)
                .padding(DesignTokens.space8)
                .presentationCompactAdaptation(.popover)
        }
    }
}
