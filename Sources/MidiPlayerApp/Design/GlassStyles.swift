// SPDX-License-Identifier: GPL-3.0-or-later
// U01: Liquid Glass material levels on the native macOS 27 SDK
// (View.glassEffect + Glass.regular/clear, verified in SDK headers) plus the
// three a11y fallbacks. Style resolution is a pure function (unit-tested);
// motion fallback resolves via DesignTokens motion pickers at call sites.

import SwiftUI

/// Glass material level (design package p.11).
public enum GlassLevel: Sendable, Hashable {
    /// Window base wash (handled by L0Background, not the panel modifier).
    case l0
    /// Glass panel + 1px mirror highlight on the top edge.
    case l1
    /// Floating glass + deep shadow.
    case l2
    /// Opaque LCD hardware inset (always dark, both schemes).
    case hardwareInset
}

/// Style-relevant environment snapshot (motion resolves separately).
public struct A11yContext: Sendable, Equatable {
    public var reduceTransparency: Bool
    public var contrast: ColorSchemeContrast
    public var colorScheme: ColorScheme

    public init(
        reduceTransparency: Bool = false,
        contrast: ColorSchemeContrast = .standard,
        colorScheme: ColorScheme = .light
    ) {
        self.reduceTransparency = reduceTransparency
        self.contrast = contrast
        self.colorScheme = colorScheme
    }
}

public struct ShadowSpec: Sendable, Equatable {
    public var radius: CGFloat
    public var x: CGFloat
    public var y: CGFloat
    public var opacity: Double

    public init(radius: CGFloat, x: CGFloat = 0, y: CGFloat, opacity: Double) {
        self.radius = radius
        self.x = x
        self.y = y
        self.opacity = opacity
    }
}

/// Resolved style for one level + context (pure data; views render it).
public struct ResolvedGlass: Sendable, Equatable {
    public enum Fill: Sendable, Equatable {
        case glass(Glass)
        /// Reduced-transparency fallback (system window bg + border + shadow).
        case solid
        /// Opaque LCD hardware inset.
        case lcd
    }

    public var fill: Fill
    /// 1px mirror highlight opacity (0 when the level has none).
    public var highlightOpacity: Double
    public var shadow: ShadowSpec?
    public var scanlines: Bool
    /// Increased-contrast mode: callers boost custom secondary colors
    /// (system .secondary adapts on its own).
    public var highContrast: Bool
}

/// Pure resolution: level × context → style. L0 resolves like a clear wash
/// (L0Background renders the actual gradient + material).
public func resolveGlass(_ level: GlassLevel, in context: A11yContext) -> ResolvedGlass {
    let highContrast = context.contrast == .increased
    switch level {
    case .hardwareInset:
        return ResolvedGlass(
            fill: .lcd, highlightOpacity: 0, shadow: nil, scanlines: true,
            highContrast: highContrast
        )
    case .l0:
        return ResolvedGlass(
            fill: context.reduceTransparency ? .solid : .glass(.clear),
            highlightOpacity: 0, shadow: nil, scanlines: false,
            highContrast: highContrast
        )
    case .l1, .l2:
        if context.reduceTransparency {
            let shadow =
                level == .l1
                ? ShadowSpec(
                    radius: DesignTokens.l1ShadowRadius, y: DesignTokens.l1ShadowYOffset,
                    opacity: DesignTokens.l1ShadowOpacity
                )
                : ShadowSpec(
                    radius: DesignTokens.l2ShadowRadius, y: DesignTokens.l2ShadowYOffset,
                    opacity: DesignTokens.l2ShadowOpacity
                )
            return ResolvedGlass(
                fill: .solid, highlightOpacity: 0, shadow: shadow, scanlines: false,
                highContrast: highContrast
            )
        }
        let shadow =
            level == .l1
            ? ShadowSpec(
                radius: DesignTokens.l1ShadowRadius, y: DesignTokens.l1ShadowYOffset,
                opacity: DesignTokens.l1ShadowOpacity
            )
            : ShadowSpec(
                radius: DesignTokens.l2ShadowRadius, y: DesignTokens.l2ShadowYOffset,
                opacity: DesignTokens.l2ShadowOpacity
            )
        return ResolvedGlass(
            fill: .glass(.regular),
            highlightOpacity: level == .l1
                ? (context.colorScheme == .dark
                    ? DesignTokens.glassHighlightDarkOpacity
                    : DesignTokens.glassHighlightLightOpacity) : 0,
            shadow: shadow, scanlines: false, highContrast: highContrast
        )
    }
}

// MARK: - Views

/// L0 window base: soft system wash + faint accent gradient (never glass).
public struct L0Background: View {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    public init() {}

    public var body: some View {
        ZStack {
            Color(nsColor: .windowBackgroundColor)
            LinearGradient(
                colors: [
                    DesignTokens.accentAmber.opacity(DesignTokens.l0WashOpacity),
                    DesignTokens.accentAmber.opacity(0),
                ],
                startPoint: .top, endPoint: .center
            )
            if !reduceTransparency {
                Rectangle().fill(.ultraThinMaterial)
            }
        }
        .ignoresSafeArea()
    }
}

private struct GlassPanelModifier<S: InsettableShape>: ViewModifier {
    let level: GlassLevel
    let shape: S
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.colorScheme) private var colorScheme

    func body(content: Content) -> some View {
        let resolved = resolveGlass(
            level,
            in: A11yContext(
                reduceTransparency: reduceTransparency, contrast: contrast,
                colorScheme: colorScheme
            )
        )
        Group {
            switch resolved.fill {
            case .glass:
                content
                    .glassEffect(.regular, in: shape)
                    .overlay { highlight(resolved: resolved) }
                    .applyShadow(resolved.shadow)
            case .solid:
                content
                    .background(shape.fill(Color(nsColor: .windowBackgroundColor)))
                    .overlay { shape.strokeBorder(Color(nsColor: .separatorColor), lineWidth: 1) }
                    .clipShape(shape)
                    .applyShadow(resolved.shadow)
            case .lcd:
                content
                    .background(shape.fill(DesignTokens.lcdBg))
                    .overlay { scanlines.mask(shape) }
                    .overlay { insetShade.mask(shape) }
                    .overlay {
                        shape.strokeBorder(
                            Color.black.opacity(DesignTokens.lcdBorderOpacity), lineWidth: 1
                        )
                    }
                    .clipShape(shape)
            }
        }
    }

    @ViewBuilder
    private func highlight(resolved: ResolvedGlass) -> some View {
        if resolved.highlightOpacity > 0 {
            VStack {
                LinearGradient(
                    colors: [
                        Color.white.opacity(resolved.highlightOpacity),
                        Color.white.opacity(0),
                    ],
                    startPoint: .top, endPoint: .bottom
                )
                .frame(height: DesignTokens.glassHighlightHeight + DesignTokens.space8)
                Spacer(minLength: 0)
            }
            .mask(shape)
            .allowsHitTesting(false)
        }
    }

    private var scanlines: some View {
        Canvas { context, size in
            var y: CGFloat = 0
            while y < size.height {
                var path = Path()
                path.move(to: CGPoint(x: 0, y: y))
                path.addLine(to: CGPoint(x: size.width, y: y))
                context.stroke(
                    path, with: .color(.black.opacity(DesignTokens.scanlineOpacity)),
                    lineWidth: 1
                )
                y += DesignTokens.scanlineSpacing
            }
        }
        .allowsHitTesting(false)
    }

    private var insetShade: some View {
        VStack(spacing: 0) {
            LinearGradient(
                colors: [
                    Color.black.opacity(DesignTokens.lcdInsetShadeOpacity), Color.black.opacity(0),
                ],
                startPoint: .top, endPoint: .bottom
            )
            .frame(height: DesignTokens.space16)
            Spacer(minLength: 0)
        }
        .allowsHitTesting(false)
    }
}

extension View {
    @ViewBuilder
    fileprivate func applyShadow(_ spec: ShadowSpec?) -> some View {
        if let spec {
            shadow(
                color: .black.opacity(spec.opacity), radius: spec.radius, x: spec.x,
                y: spec.y
            )
        } else {
            self
        }
    }
}

extension View {
    /// Applies a glass level in a rounded rectangle.
    public func glassPanel(
        _ level: GlassLevel, cornerRadius: CGFloat = DesignTokens.radiusPanel
    ) -> some View {
        modifier(
            GlassPanelModifier(level: level, shape: RoundedRectangle(cornerRadius: cornerRadius)))
    }

    /// Applies a glass level in a custom shape (capsules, one-sided rounds).
    public func glassPanel<S: InsettableShape>(_ level: GlassLevel, shape: S) -> some View {
        modifier(GlassPanelModifier(level: level, shape: shape))
    }

    /// Applies a glass level in a full capsule.
    public func glassCapsule(_ level: GlassLevel = .l2) -> some View {
        glassPanel(level, shape: Capsule())
    }
}
