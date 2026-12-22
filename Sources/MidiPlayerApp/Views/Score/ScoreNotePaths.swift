// SPDX-License-Identifier: GPL-3.0-or-later
import MidiEngineKit
import SwiftUI

/// Batched paths keep the number of layers independent of the note count.
struct ScoreNotePaths {
    var past = Path()
    var future = Path()
    var dimPast = Path()
    var dimFuture = Path()
    var lit = Path()
    var whiteDot = Path()
    var tailDim = Path()
    var tailQuiet = Path()
    var tailLit = Path()
    var accDim = Path()
    var accQuiet = Path()
    var accLit = Path()
}

/// Pure projection of the visible score notes into batched paths.
/// `center` / `now` are absolute song seconds, matching the `x(_:)`
/// mapping and `layout.visible(center:width:zoom:)` of the original draw.
struct ScoreProjection {
    typealias S = DesignTokens.Score
    let layout: ScoreLayoutModel
    let states: [StaffState]
    let clip: CGRect
    let zoom: CGFloat
    let transpose: Int
    private static let steps = [0, 0, 1, 1, 2, 3, 3, 4, 4, 5, 5, 6]

    func paths(size: CGSize, now: Double, center: Double, pass: ScorePass) -> ScoreNotePaths {
        var out = ScoreNotePaths()
        let density = S.pointsPerSecond * max(0.5, zoom)
        let end = size.width - S.controls
        let width = max(0, end - S.start)
        // Nothing loaded: draw nothing (ScoreView shows a plain hint instead).
        guard let seg = layout.segment, !states.isEmpty else { return out }
        let cursor = S.start + width * S.cursor
        let current = layout.measure(at: now)
        let range = layout.visible(center: center, width: width, zoom: zoom, lead: pass.lead)
        let origin = seg.measures.first?.seconds ?? 0
        let half = layout.rowHeight / 2
        let visible =
            clip.isNull ? CGRect(origin: .zero, size: size) : clip.insetBy(dx: 0, dy: -half)
        func x(_ t: Double) -> CGFloat { cursor + (t - center) * density }
        // Overscan (seconds -> points) expands the left/right culling and the
        // tail clamp so a translated stable layer still covers the viewport.
        let overscan = CGFloat(pass.overscan) * density
        let left = S.start - overscan
        let right = end + pass.lead * density
        let local = now - origin
        let tailH = S.head * 0.35
        for i in layout.noteMeasures(in: range) {
            let nearby = layout.drawMeasure(i, around: current)
            for n in seg.timeline.notesByMeasure[i] {
                guard
                    pass.includes(
                        start: origin + n.startSeconds, end: origin + n.endSeconds)
                else { continue }
                let px = x(origin + n.startSeconds)
                let ex = x(origin + n.endSeconds)
                // Long tails survive the head scrolling off the left edge (item 2).
                guard ex >= left - S.head, px <= right + S.head,
                    let index = layout.lookup[StaffID(port: n.destPort, channel: n.destChannel)],
                    states.indices.contains(index)
                else { continue }
                let headVisible = px >= left - S.head && px <= right + S.head
                let state = states[index]
                let row = state.row
                guard visible.minY <= row.y, row.y <= visible.maxY else { continue }
                let active =
                    state.playing && !state.quiet && n.startSeconds <= local && local < n.endSeconds
                guard nearby || active else { continue }
                let isDrumRow = row.clef == .percussion || n.isDrum
                let rowShift: Int = {
                    if let part = row.part {
                        return ScoreLayoutModel.octaveShift(
                            lowPitch: part.lowPitch, highPitch: part.highPitch, clef: row.clef,
                            isDrum: part.isDrum || n.isDrum)
                    }
                    return 0
                }()
                let py: CGFloat
                var drumHead: ScoreLayoutModel.DrumHead = .filled
                var overflow: Int = 0  // -1 above (▲), +1 below (▼), 0 normal
                if isDrumRow {
                    let notation = ScoreLayoutModel.drumNotation(pitch: n.pitch)
                    drumHead = notation.head
                    py = row.y - CGFloat(notation.position) * S.staffGap / 2
                } else {
                    let pitch = max(0, min(127, Int(n.pitch) + transpose + rowShift * 12))
                    let step = pitch / 12 * 7 + Self.steps[pitch % 12]
                    let offset = (row.clef == .bass ? 29 : 41) - step
                    let maxSteps = Int((half - S.head / 2) * 2 / S.staffGap)
                    if abs(offset) > maxSteps {
                        overflow = offset > 0 ? 1 : -1
                        py =
                            overflow > 0
                            ? row.y + half - S.head : row.y - half + S.head
                    } else {
                        py = row.y + CGFloat(offset) * S.staffGap / 2
                    }
                }
                let r = S.head / 2 * (active ? S.activeScale : 1)
                // Duration tails (item 1): rounded bar from head to endSeconds.
                if ex > px + r * 0.5 {
                    let tailY = py - tailH / 2
                    let startX = max(px + r * 0.4, left)
                    if active {
                        let nx = x(now)
                        if nx > startX {
                            out.tailLit.addPath(
                                Path(
                                    roundedRect: CGRect(
                                        x: startX, y: tailY, width: max(1, min(ex, nx) - startX),
                                        height: tailH),
                                    cornerRadius: tailH / 2))
                        }
                        if ex > max(nx, startX) {
                            out.tailDim.addPath(
                                Path(
                                    roundedRect: CGRect(
                                        x: max(nx, startX), y: tailY, width: ex - max(nx, startX),
                                        height: tailH),
                                    cornerRadius: tailH / 2))
                        }
                    } else if state.quiet {
                        out.tailQuiet.addPath(
                            Path(
                                roundedRect: CGRect(
                                    x: startX, y: tailY, width: max(1, ex - startX), height: tailH),
                                cornerRadius: tailH / 2))
                    } else {
                        out.tailDim.addPath(
                            Path(
                                roundedRect: CGRect(
                                    x: startX, y: tailY, width: max(1, ex - startX), height: tailH),
                                cornerRadius: tailH / 2))
                    }
                }
                // Heads, ledger lines, sharps and drum glyphs only draw while the
                // head itself is on screen; tails above already cover the rest.
                if headVisible {
                    // Overflow triangles instead of clamped wrong pitches (item 3).
                    if overflow != 0 {
                        var target = active ? out.accLit : (state.quiet ? out.accQuiet : out.accDim)
                        addTriangle(&target, cx: px, cy: py, r: r, up: overflow < 0)
                        if active {
                            out.accLit = target
                        } else if state.quiet {
                            out.accQuiet = target
                        } else {
                            out.accDim = target
                        }
                        continue
                    }
                    if isDrumRow {
                        switch drumHead {
                        case .filled:
                            addHeadTo(
                                active, state, local: local, note: n, past: &out.past,
                                future: &out.future, dimPast: &out.dimPast,
                                dimFuture: &out.dimFuture, lit: &out.lit,
                                cx: px, cy: py, rx: r, ry: r * 0.7)
                        case .dot:
                            addHeadTo(
                                active, state, local: local, note: n, past: &out.past,
                                future: &out.future, dimPast: &out.dimPast,
                                dimFuture: &out.dimFuture, lit: &out.lit,
                                cx: px, cy: py, rx: r * 0.55, ry: r * 0.4)
                        case .x:
                            if active {
                                addX(&out.accLit, cx: px, cy: py, r: r)
                            } else if state.quiet {
                                addX(&out.accQuiet, cx: px, cy: py, r: r)
                            } else {
                                addX(&out.accDim, cx: px, cy: py, r: r)
                            }
                            // Ledger for top-line cymbals.
                            if abs(Int((row.y - py) / (S.staffGap / 2))) >= 6 {
                                if active {
                                    addSeg(&out.accLit, px - S.head, py, px + S.head, py)
                                } else if state.quiet {
                                    addSeg(&out.accQuiet, px - S.head, py, px + S.head, py)
                                } else {
                                    addSeg(&out.accDim, px - S.head, py, px + S.head, py)
                                }
                            }
                        case .xCircle:
                            if active {
                                addX(&out.accLit, cx: px, cy: py, r: r)
                                out.accLit.addEllipse(
                                    in: CGRect(x: px + r + 1, y: py - r * 0.5, width: r, height: r))
                            } else if state.quiet {
                                addX(&out.accQuiet, cx: px, cy: py, r: r)
                                out.accQuiet.addEllipse(
                                    in: CGRect(x: px + r + 1, y: py - r * 0.5, width: r, height: r))
                            } else {
                                addX(&out.accDim, cx: px, cy: py, r: r)
                                out.accDim.addEllipse(
                                    in: CGRect(x: px + r + 1, y: py - r * 0.5, width: r, height: r))
                            }
                        case .diamond:
                            if active {
                                addDiamond(&out.accLit, cx: px, cy: py, r: r)
                            } else if state.quiet {
                                addDiamond(&out.accQuiet, cx: px, cy: py, r: r)
                            } else {
                                addDiamond(&out.accDim, cx: px, cy: py, r: r)
                            }
                        case .triangle:
                            if active {
                                addTriangle(&out.accLit, cx: px, cy: py, r: r, up: true)
                            } else if state.quiet {
                                addTriangle(&out.accQuiet, cx: px, cy: py, r: r, up: true)
                            } else {
                                addTriangle(&out.accDim, cx: px, cy: py, r: r, up: true)
                            }
                        }
                        continue
                    }
                    // Pitched heads + ledger + sharps.
                    let pitch = max(0, min(127, Int(n.pitch) + transpose + rowShift * 12))
                    let step = pitch / 12 * 7 + Self.steps[pitch % 12]
                    let offset = (row.clef == .bass ? 29 : 41) - step
                    for k in stride(from: 6, through: abs(offset), by: 2) {
                        let h = row.y + CGFloat(k * offset.signum()) * S.staffGap / 2
                        if active {
                            addSeg(&out.accLit, px - S.head, h, px + S.head, h)
                        } else if state.quiet {
                            addSeg(&out.accQuiet, px - S.head, h, px + S.head, h)
                        } else {
                            addSeg(&out.accDim, px - S.head, h, px + S.head, h)
                        }
                    }
                    addHeadTo(
                        active, state, local: local, note: n, past: &out.past, future: &out.future,
                        dimPast: &out.dimPast, dimFuture: &out.dimFuture, lit: &out.lit,
                        cx: px, cy: py, rx: r, ry: r * 0.7)
                    // Sharps follow the transposed (sounding) pitch, matching the head.
                    let sharpPitch = UInt8(pitch)
                    if ScoreLayoutModel.showsSharp(
                        pitch: sharpPitch, isDrum: false, compact: layout.compact, zoom: zoom)
                    {
                        if active {
                            addSharp(&out.accLit, cx: px - r - 5, cy: py)
                        } else if state.quiet {
                            addSharp(&out.accQuiet, cx: px - r - 5, cy: py)
                        } else {
                            addSharp(&out.accDim, cx: px - r - 5, cy: py)
                        }
                    } else if ScoreLayoutModel.needsSharp(pitch: sharpPitch, isDrum: false) {
                        // Compact / 50% zoom: white dot inside the head instead (item 4).
                        out.whiteDot.addEllipse(
                            in: CGRect(x: px - 1.2, y: py - 1.2, width: 2.4, height: 2.4))
                    }
                }
            }
        }
        return out
    }

    /// Slanted (-20°) handwritten-style head added to a batched path (item 6).
    private func addHead(
        _ p: inout Path, cx: CGFloat, cy: CGFloat, rx: CGFloat, ry: CGFloat
    ) {
        let t = CGAffineTransform(translationX: cx, y: cy).rotated(by: -20 * .pi / 180)
        let m = CGMutablePath()
        m.addEllipse(in: CGRect(x: -rx, y: -ry, width: rx * 2, height: ry * 2), transform: t)
        p.addPath(Path(m))
    }

    private func addSeg(
        _ p: inout Path, _ x1: CGFloat, _ y1: CGFloat, _ x2: CGFloat, _ y2: CGFloat
    ) {
        p.move(to: CGPoint(x: x1, y: y1))
        p.addLine(to: CGPoint(x: x2, y: y2))
    }

    private func addX(_ p: inout Path, cx: CGFloat, cy: CGFloat, r: CGFloat) {
        addSeg(&p, cx - r, cy - r, cx + r, cy + r)
        addSeg(&p, cx - r, cy + r, cx + r, cy - r)
    }

    private func addDiamond(_ p: inout Path, cx: CGFloat, cy: CGFloat, r: CGFloat) {
        p.move(to: CGPoint(x: cx, y: cy - r))
        p.addLine(to: CGPoint(x: cx + r, y: cy))
        p.addLine(to: CGPoint(x: cx, y: cy + r))
        p.addLine(to: CGPoint(x: cx - r, y: cy))
        p.closeSubpath()
    }

    private func addTriangle(
        _ p: inout Path, cx: CGFloat, cy: CGFloat, r: CGFloat, up: Bool
    ) {
        if up {
            p.move(to: CGPoint(x: cx - r, y: cy + r * 0.8))
            p.addLine(to: CGPoint(x: cx + r, y: cy + r * 0.8))
            p.addLine(to: CGPoint(x: cx, y: cy - r * 0.9))
        } else {
            p.move(to: CGPoint(x: cx - r, y: cy - r * 0.8))
            p.addLine(to: CGPoint(x: cx + r, y: cy - r * 0.8))
            p.addLine(to: CGPoint(x: cx, y: cy + r * 0.9))
        }
        p.closeSubpath()
    }

    private func addSharp(_ p: inout Path, cx: CGFloat, cy: CGFloat) {
        addSeg(&p, cx - 1.5, cy - 4, cx - 1.5, cy + 4)
        addSeg(&p, cx + 1.5, cy - 4, cx + 1.5, cy + 4)
        addSeg(&p, cx - 3.2, cy - 1.2, cx + 3.2, cy - 1.7)
        addSeg(&p, cx - 3.2, cy + 1.7, cx + 3.2, cy + 1.2)
    }

    /// Adds a slanted head to the right batched path (keeps draw count fixed).
    private func addHeadTo(
        _ active: Bool, _ state: StaffState, local: Double, note n: ScoreNoteSpan,
        past: inout Path, future: inout Path, dimPast: inout Path, dimFuture: inout Path,
        lit: inout Path, cx: CGFloat, cy: CGFloat, rx: CGFloat, ry: CGFloat
    ) {
        if active {
            addHead(&lit, cx: cx, cy: cy, rx: rx, ry: ry)
        } else if state.quiet {
            if local >= n.endSeconds {
                addHead(&dimPast, cx: cx, cy: cy, rx: rx, ry: ry)
            } else {
                addHead(&dimFuture, cx: cx, cy: cy, rx: rx, ry: ry)
            }
        } else if local >= n.endSeconds {
            addHead(&past, cx: cx, cy: cy, rx: rx, ry: ry)
        } else {
            addHead(&future, cx: cx, cy: cy, rx: rx, ry: ry)
        }
    }
}
