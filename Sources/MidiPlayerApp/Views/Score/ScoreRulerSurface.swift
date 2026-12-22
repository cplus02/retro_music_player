// SPDX-License-Identifier: GPL-3.0-or-later
import SwiftUI

/// Labels and tick marks ride the same animation as the bar lines. Keep
/// SwiftUI's hit region, drag preview and playhead outside this moving layer.
struct ScoreRulerSurface: NSViewRepresentable {
    typealias S = DesignTokens.Score

    let layout: ScoreLayoutModel
    let version: Int
    let motion: ScoreMotion
    let size: CGSize
    let loops: [ClosedRange<Double>]

    struct Key: Equatable {
        let version, current: Int
        let range: Range<Int>
        let zoom, scale: CGFloat
        let size: CGSize
        let scheme: ColorScheme
        let contrast: ColorSchemeContrast
        let loops: [ClosedRange<Double>]
    }

    final class Surface: ScoreLayerView {
        var key: Key?
        var anchor = 0.0
    }

    func makeNSView(context: Context) -> Surface { Surface(frame: .zero) }

    func updateNSView(_ view: Surface, context: Context) {
        render(in: view, environment: context.environment)
    }

    func render(in view: Surface, environment: EnvironmentValues) {
        let width = size.width - S.start
        guard let seg = layout.segment, width > 0 else {
            view.isHidden = true
            return
        }
        view.isHidden = false
        let range = layout.visible(center: motion.now, width: width, zoom: motion.zoom, lead: ScoreMotion.lead)
        let key = Key(
            version: version, current: layout.measure(at: motion.now), range: range,
            zoom: motion.zoom, scale: environment.displayScale, size: size,
            scheme: environment.colorScheme, contrast: environment.colorSchemeContrast, loops: loops
        )
        view.update(size: size, width: width, motion: motion) {
            if view.key != key || abs(view.anchor - motion.now) >= 1 {
                view.key = key
                view.anchor = motion.now
                view.scrolling.sublayers = nil
                let amber = DesignTokens.accentAmber.resolve(in: environment).cgColor
                func x(_ t: Double) -> CGFloat {
                    S.start + width * S.cursor + motion.displacement(from: t)
                }
                // Bound even an hours-long loop to the viewport plus the
                // maximum travel before the next rebuild and CA extrapolation.
                let pad = (1 + ScoreMotion.lead) * motion.density
                for loop in loops {
                    let edges = [x(loop.lowerBound), x(loop.upperBound)]
                    let left = max(S.start - pad, edges[0])
                    let right = min(size.width + pad, edges[1])
                    guard right > left else { continue }
                    let strip = CALayer()
                    strip.backgroundColor = amber.copy(alpha: 0.14)
                    strip.frame = CGRect(x: left, y: 0, width: right - left, height: size.height)
                    view.scrolling.addSublayer(strip)
                    for edge in edges where edge >= left && edge <= right {
                        let flag = CAShapeLayer()
                        flag.setScoreFrame(CGRect(x: edge, y: 2, width: 5, height: 6), scale: key.scale)
                        var path = Path()
                        path.move(to: .zero)
                        path.addLine(to: CGPoint(x: 5, y: 0))
                        path.addLine(to: CGPoint(x: 0, y: 6))
                        path.closeSubpath()
                        flag.path = path.cgPath
                        flag.fillColor = amber.copy(alpha: 0.8)
                        view.scrolling.addSublayer(flag)
                    }
                }
                let spacing =
                    seg.measures.count < 2
                    ? 100 : abs(x(seg.measures[1].seconds) - x(seg.measures[0].seconds))
                var ticks = Path()
                for m in range where m + 1 < seg.measures.count {
                    let px = x(seg.measures[m].seconds)
                    ticks.move(to: CGPoint(x: px, y: size.height - 6))
                    ticks.addLine(to: CGPoint(x: px, y: size.height))
                    guard spacing >= 28 || (m + 1).isMultiple(of: 4) else { continue }
                    let label = CATextLayer()
                    label.font = NSFont.systemFont(ofSize: DesignTokens.auxSize)
                    label.fontSize = DesignTokens.auxSize
                    label.string = String(m + 1)
                    label.alignmentMode = .center
                    label.contentsScale = key.scale
                    label.foregroundColor =
                        m == key.current ? amber : Color.secondary.resolve(in: environment).cgColor
                    label.frame = CGRect(x: px - 20, y: size.height / 2 - 8, width: 56, height: 16)
                    view.scrolling.addSublayer(label)
                }
                let lines = CAShapeLayer()
                lines.setScoreFrame(CGRect(origin: .zero, size: size), scale: key.scale)
                lines.path = ticks.isEmpty ? nil : ticks.cgPath
                lines.strokeColor = Color.primary.opacity(0.35).resolve(in: environment).cgColor
                view.scrolling.addSublayer(lines)
            }
            view.scrolling.position.x = size.width / 2 - S.start + motion.displacement(from: view.anchor)
        }
    }
}
