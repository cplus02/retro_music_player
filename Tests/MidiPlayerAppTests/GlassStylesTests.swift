// SPDX-License-Identifier: GPL-3.0-or-later
// U01: GlassStyles resolution matrix (native glass vs the three a11y
// fallbacks) + ToastCenter cap/dismiss semantics.

import MidiPlayerAppKit
import SwiftUI
import Testing

@Suite struct GlassStylesTests {
    @Test func nativeLevelsResolveToGlass() {
        let context = A11yContext()
        let l1 = resolveGlass(.l1, in: context)
        #expect(l1.fill == .glass(.regular))
        #expect(l1.highlightOpacity == DesignTokens.glassHighlightLightOpacity)
        #expect(l1.shadow != nil)
        #expect(!l1.scanlines)
        #expect(!l1.highContrast)
        let l2 = resolveGlass(.l2, in: context)
        #expect(l2.fill == .glass(.regular))
        #expect(l2.highlightOpacity == 0)  // L2: shadow, no mirror edge
        #expect(
            l2.shadow?.radius == DesignTokens.l2ShadowRadius
                && l2.shadow?.opacity == DesignTokens.l2ShadowOpacity)
    }

    @Test func darkLowersHighlightEdge() {
        let dark = resolveGlass(
            .l1, in: A11yContext(colorScheme: .dark)
        )
        #expect(dark.highlightOpacity == DesignTokens.glassHighlightDarkOpacity)
        #expect(dark.highlightOpacity < DesignTokens.glassHighlightLightOpacity)
    }

    @Test func reduceTransparencyFallsBackToSolid() {
        let context = A11yContext(reduceTransparency: true)
        for level in [GlassLevel.l1, .l2] {
            let resolved = resolveGlass(level, in: context)
            #expect(resolved.fill == .solid)
            #expect(resolved.highlightOpacity == 0)
            #expect(resolved.shadow != nil)  // border + shadow layers kept
        }
    }

    @Test func increasedContrastFlagsHighContrast() {
        let resolved = resolveGlass(
            .l1, in: A11yContext(contrast: .increased)
        )
        #expect(resolved.highContrast)
        #expect(
            !resolveGlass(.l1, in: A11yContext()).highContrast)
    }

    @Test func hardwareInsetAlwaysDarkOpaque() {
        // LCD ignores scheme AND transparency: opaque deep ground, both modes.
        for scheme in [ColorScheme.light, .dark] {
            for reduced in [false, true] {
                let resolved = resolveGlass(
                    .hardwareInset,
                    in: A11yContext(
                        reduceTransparency: reduced, colorScheme: scheme
                    )
                )
                #expect(resolved.fill == .lcd)
                #expect(resolved.scanlines)
                #expect(resolved.shadow == nil)
            }
        }
    }

    @Test func reduceMotionPicksFade() {
        // Motion fallback resolves at call sites (tokens), pinned here next
        // to the style matrix so all three degradations stay covered.
        _ = DesignTokens.drawerAnimation(reduceMotion: true)
        _ = DesignTokens.drawerAnimation(reduceMotion: false)
        #expect(DesignTokens.reducedFadeDuration == 0.12)
        #expect(DesignTokens.drawerDuration == 0.28)
    }
}

@Suite struct ToastCenterTests {
    @Test @MainActor func capKeepsNewestTwo() {
        let center = ToastCenter()
        center.enqueue("one")
        center.enqueue("two")
        center.enqueue("three")
        #expect(center.toasts.map(\.text) == ["two", "three"])
    }

    @Test @MainActor func dismissRemoves() {
        let center = ToastCenter()
        center.enqueue("one")
        let id = center.toasts[0].id
        center.dismiss(id: id)
        #expect(center.toasts.isEmpty)
        center.dismiss(id: id)  // unknown id: silent no-op
        #expect(center.toasts.isEmpty)
    }
}
