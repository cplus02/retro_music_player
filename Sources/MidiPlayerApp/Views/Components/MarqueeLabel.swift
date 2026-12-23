// SPDX-License-Identifier: GPL-3.0-or-later
// MarqueeLabel: one-line label that holds still, then (~2 s after the text or
// width last changed) scrolls smoothly left in a seamless loop when the text is
// wider than its box. Text that fits never starts a TimelineView (zero redraws).

import SwiftUI

/// Pure timing/offset maths for the marquee (unit-testable, no SwiftUI state).
struct MarqueeScrollModel: Equatable {
    var initialDelay: TimeInterval = DesignTokens.marqueeHoldSeconds
    var speedPointsPerSecond: CGFloat = 36
    var loopGap: CGFloat = 36

    /// Text wider than the box (1pt tolerance) needs scrolling.
    func overflows(textWidth: CGFloat, containerWidth: CGFloat) -> Bool {
        containerWidth > 0 && textWidth > containerWidth + 1
    }

    /// Distance one loop travels: the text plus the gap before its copy.
    func distance(textWidth: CGFloat) -> CGFloat { textWidth + loopGap }

    /// Seconds of motion per loop.
    func traverse(textWidth: CGFloat) -> TimeInterval {
        Double(distance(textWidth: textWidth) / max(1, speedPointsPerSecond))
    }

    /// Full period: rest at the start, then one traverse.
    func cycle(textWidth: CGFloat) -> TimeInterval {
        initialDelay + traverse(textWidth: textWidth)
    }

    /// Leftward offset (>= 0) after `elapsed` seconds since the text last changed.
    func offset(elapsed: TimeInterval, textWidth: CGFloat, containerWidth: CGFloat) -> CGFloat {
        guard overflows(textWidth: textWidth, containerWidth: containerWidth),
            elapsed > initialDelay
        else { return 0 }
        let t = elapsed.truncatingRemainder(dividingBy: cycle(textWidth: textWidth))
        guard t > initialDelay else { return 0 }
        return min(distance(textWidth: textWidth), CGFloat(t - initialDelay) * speedPointsPerSecond)
    }
}

struct MarqueeLabel: View {
    let text: String
    var font: Font = .body
    var tracking: CGFloat = 0
    var model = MarqueeScrollModel()
    /// Width of the edge fade masks.
    var fadeWidth: CGFloat = 8

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.midiUIActive) private var uiActive
    @Environment(\.tooltipSuppliedByAncestor) private var suppliedByAncestor
    @State private var textWidth: CGFloat = 0
    @State private var containerWidth: CGFloat = 0
    @State private var startedAt = Date()

    private var scrolling: Bool {
        !reduceMotion && model.overflows(textWidth: textWidth, containerWidth: containerWidth)
    }

    private func label() -> some View {
        Text(text).font(font).tracking(tracking).lineLimit(1)
    }

    var body: some View {
        // Truncated text lays out the box (height; width = natural width, capped by the
        // proposal, so short titles never claim extra space) and is what is shown when nothing needs to scroll.
        label()
            .truncationMode(.tail)
            .opacity(scrolling ? 0 : 1)
            .onGeometryChange(for: CGFloat.self) {
                $0.size.width
            } action: { width in
                if abs(width - containerWidth) > 0.5 {
                    containerWidth = width
                    startedAt = Date()
                }
            }
            .background(alignment: .leading) {
                label().fixedSize()
                    .onGeometryChange(for: CGFloat.self) {
                        $0.size.width
                    } action: { width in
                        if abs(width - textWidth) > 0.5 {
                            textWidth = width
                            startedAt = Date()
                        }
                    }
                    .hidden()
            }
            .overlay(alignment: .leading) {
                if scrolling { scrollingContent }
            }
            .clipped()
            .onChange(of: text) { startedAt = Date() }
            // The two scrolling copies represent one accessible title.
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text(verbatim: text))
            .helpIfNotEmpty(!suppliedByAncestor && textWidth > containerWidth + 1 ? text : "")
    }

    private var scrollingContent: some View {
        DisplayTimeline(paused: scenePhase != .active || !uiActive) { date in
            let x = model.offset(
                elapsed: date.timeIntervalSince(startedAt),
                textWidth: textWidth, containerWidth: containerWidth)
            HStack(spacing: model.loopGap) {
                label().fixedSize()
                label().fixedSize()
            }
            .offset(x: -x)
            .frame(width: containerWidth, alignment: .leading)
            .mask(edgeMask(leftFade: x > 0))
        }
    }

    /// Right edge always fades (more text hidden); left edge fades once moving.
    private func edgeMask(leftFade: Bool) -> some View {
        HStack(spacing: 0) {
            LinearGradient(
                colors: [leftFade ? .clear : .black, .black], startPoint: .leading,
                endPoint: .trailing
            ).frame(width: fadeWidth)
            Rectangle().fill(.black)
            LinearGradient(colors: [.black, .clear], startPoint: .leading, endPoint: .trailing)
                .frame(width: fadeWidth)
        }
    }
}
