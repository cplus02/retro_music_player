// SPDX-License-Identifier: GPL-3.0-or-later
// Apple Music rebuild: macOS 27 glass helpers.
// Native containers (NavigationSplitView sidebar, window toolbar, .inspector)
// already render in system glass; these helpers extend the same material to
// in-content groups (transport union, LCD capsule, stage panels) with the
// existing a11y fallbacks from GlassStyles.

import SwiftUI

/// Merges sibling glass shapes into one continuous Liquid Glass form
/// (transport cluster). Falls back to a single capsule panel when
/// reduce-transparency is on, via the existing L2 resolver.
struct GlassTransportUnion: ViewModifier {
    @Namespace private var namespace
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    func body(content: Content) -> some View {
        if reduceTransparency {
            content.glassCapsule(.l2)
        } else {
            content.glassEffectUnion(id: "transport", namespace: namespace)
        }
    }
}

extension View {
    /// Groups transport buttons into one continuous glass pill.
    /// Each child should already carry its own .glassEffect shape.
    func glassTransportUnion() -> some View {
        modifier(GlassTransportUnion())
    }

    /// Central Now Playing capsule (LCD): system glass + content.
    func nowPlayingCapsule() -> some View {
        self
            .padding(.horizontal, DesignTokens.space12)
            .padding(.vertical, DesignTokens.space4)
            .glassEffect(.regular, in: Capsule())
    }
}

/// Shared Apple Music sidebar/detail tokens (kept here so Views stay
/// literal-free; visual resolution still flows through GlassStyles).
enum AppleMusicTokens {
    static let sidebarWidth: CGFloat = 240
    static let inspectorWidth: CGFloat = 300
    static let stageMinHeight: CGFloat = 160
    static let spectrumHeight: CGFloat = 148
    static let toolbarCapsuleHeight: CGFloat = 36
}
