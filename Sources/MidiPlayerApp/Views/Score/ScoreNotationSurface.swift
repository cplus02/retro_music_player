// SPDX-License-Identifier: GPL-3.0-or-later
import SwiftUI

extension ScoreNotePaths {
    /// The layer and Canvas paths must paint in the same order, including
    /// quiet channels, percussion accents and compact accidental dots.
    struct Mark {
        let path: KeyPath<ScoreNotePaths, Path>
        let color: Color
        let stroke: CGFloat
        init(_ path: KeyPath<ScoreNotePaths, Path>, _ color: Color, stroke: CGFloat = 0) {
            self.path = path
            self.color = color
            self.stroke = stroke
        }
    }

    @MainActor static let marks: [Mark] = {
        typealias S = DesignTokens.Score
        let amber = DesignTokens.accentAmber
        return [
            Mark(\.past, .primary.opacity(S.past)), Mark(\.future, .primary.opacity(S.future)),
            Mark(\.dimPast, .primary.opacity(S.past * S.quiet)),
            Mark(\.dimFuture, .primary.opacity(S.future * S.quiet)),
            Mark(\.lit, amber), Mark(\.whiteDot, .white.opacity(0.85)),
            Mark(\.tailDim, .primary.opacity(0.28)),
            Mark(\.tailQuiet, .primary.opacity(0.28 * S.quiet)),
            Mark(\.tailLit, amber.opacity(0.85)),
            Mark(\.accDim, .primary.opacity(0.6), stroke: 1),
            Mark(\.accQuiet, .primary.opacity(0.6 * S.quiet), stroke: 1),
            Mark(\.accLit, amber, stroke: 1.2),
        ]
    }()
}

/// A single viewport of vector geometry. No per-song bitmaps, per-note
/// layers or work queues survive a scroll, a seek or a song change.
struct ScoreNotationSurface: NSViewRepresentable {
    typealias S = DesignTokens.Score

    let projection: ScoreProjection
    let version: Int
    let motion: ScoreMotion
    let size: CGSize

    struct Key: Equatable {
        let version, transpose, measure: Int
        let bucket, zoom, scale: Double
        let range: Range<Int>
        let size: CGSize
        let clip: CGRect
        let quiet: [Bool]
        let scheme: ColorScheme
        let contrast: ColorSchemeContrast
    }

    final class Surface: ScoreLayerView {
        let bars = [CAShapeLayer(), CAShapeLayer()]
        let wash = CALayer()
        let stable = ScoreNotePaths.marks.map { _ in CAShapeLayer() }
        let changing = ScoreNotePaths.marks.map { _ in CAShapeLayer() }
        let glow = CAGradientLayer()
        let pointer = CALayer()
        var key: Key?
        var anchor = 0.0

        override init(frame: NSRect) {
            super.init(frame: frame)
            for bar in bars { scrolling.addSublayer(bar) }
            scrolling.addSublayer(wash)
            for i in stable.indices {
                scrolling.addSublayer(stable[i])
                scrolling.addSublayer(changing[i])
            }
            viewport.addSublayer(glow)
            viewport.addSublayer(pointer)
            glow.startPoint = CGPoint(x: 0, y: 0.5)
            glow.endPoint = CGPoint(x: 1, y: 0.5)
        }

        required init?(coder: NSCoder) { nil }
    }

    func makeNSView(context: Context) -> Surface { Surface(frame: .zero) }

    func updateNSView(_ view: Surface, context: Context) {
        render(in: view, environment: context.environment)
    }

    func render(in view: Surface, environment: EnvironmentValues) {
        let layout = projection.layout
        let width = size.width - S.controls - S.start
        guard let segment = layout.segment, width > 0, size.height > 0 else {
            view.isHidden = true
            return
        }
        view.isHidden = false
        let now = motion.now
        let current = layout.measure(at: now)
        let range = layout.visible(center: now, width: width, zoom: motion.zoom, lead: ScoreMotion.lead)
        let key = Key(
            version: version, transpose: projection.transpose, measure: current,
            bucket: floor(now), zoom: motion.zoom, scale: environment.displayScale,
            range: range, size: size, clip: projection.clip, quiet: projection.states.map(\.quiet),
            scheme: environment.colorScheme, contrast: environment.colorSchemeContrast)
        view.update(size: size, width: width, motion: motion) {
            if view.key != key {
                view.anchor = now
                view.key = key
                rebuild(view, key: key, width: width, environment: environment)
            }
            let dx = motion.displacement(from: view.anchor)
            let live = projection.paths(
                size: size, now: now, center: now, pass: .changing(key.bucket))
            for i in view.stable.indices {
                view.stable[i].position.x = size.width / 2 + dx
                let path = live[keyPath: ScoreNotePaths.marks[i].path]
                view.changing[i].path = path.isEmpty ? nil : path.cgPath
            }
            for bar in view.bars { bar.position.x = size.width / 2 + dx }
            if segment.measures.indices.contains(current + 1) {
                let a = motion.displacement(from: segment.measures[current].seconds)
                let b = motion.displacement(from: segment.measures[current + 1].seconds)
                view.wash.frame = CGRect(
                    x: S.start + width * S.cursor + a, y: 0,
                    width: max(0, b - a), height: size.height)
            } else {
                view.wash.frame = .zero
            }
        }
    }

    private func rebuild(_ view: Surface, key: Key, width: CGFloat, environment: EnvironmentValues)
    {
        guard let segment = projection.layout.segment else { return }
        let cursor = width * S.cursor
        let amber = DesignTokens.accentAmber.resolve(in: environment).cgColor
        view.wash.backgroundColor = amber.copy(alpha: 0.06)
        view.glow.frame = CGRect(x: cursor - 12, y: 0, width: 12, height: size.height)
        view.glow.colors = [amber.copy(alpha: 0) ?? amber, amber.copy(alpha: 0.25) ?? amber]
        view.pointer.frame = CGRect(x: cursor - 1, y: 0, width: 2, height: size.height)
        view.pointer.backgroundColor = amber
        let box = CGRect(origin: .zero, size: size)
        let notes = projection.paths(
            size: size, now: motion.now, center: motion.now, pass: .stable(key.bucket))
        for (i, mark) in ScoreNotePaths.marks.enumerated() {
            let color = mark.color.resolve(in: environment).cgColor
            for layer in [view.stable[i], view.changing[i]] {
                layer.setScoreFrame(box, scale: key.scale)
                layer.fillColor = mark.stroke == 0 ? color : nil
                layer.strokeColor = mark.stroke > 0 ? color : nil
                layer.lineWidth = mark.stroke
            }
            // Path().cgPath can contain an empty subpath. Clear the previous
            // shape explicitly when seeking into a rest.
            let path = notes[keyPath: mark.path]
            view.stable[i].path = path.isEmpty ? nil : path.cgPath
        }
        let half = projection.layout.rowHeight / 2
        let visible = key.clip.isNull ? box : key.clip.insetBy(dx: 0, dy: -half)
        let ink = key.contrast == .increased ? 1 : S.staffInk
        for (i, bar) in view.bars.enumerated() {
            bar.setScoreFrame(box, scale: key.scale)
            bar.fillColor = nil
            bar.strokeColor =
                Color.primary.opacity(ink * (i == 0 ? 1 : S.quiet)).resolve(in: environment).cgColor
            var path = Path()
            for state in projection.states where state.quiet == (i == 1) {
                let y = state.row.y
                guard visible.minY <= y, y <= visible.maxY else { continue }
                for m in key.range where projection.layout.drawMeasure(m, around: key.measure) {
                    let x =
                        S.start + cursor + motion.displacement(from: segment.measures[m].seconds)
                    path.move(to: CGPoint(x: x, y: y - S.staffGap * 2))
                    path.addLine(to: CGPoint(x: x, y: y + S.staffGap * 2))
                }
            }
            bar.path = path.isEmpty ? nil : path.cgPath
        }
    }
}
