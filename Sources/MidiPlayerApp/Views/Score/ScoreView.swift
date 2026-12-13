// SPDX-License-Identifier: GPL-3.0-or-later
import MidiEngineKit
import MidiSequencer
import SwiftUI

@MainActor @Observable final class ScoreNavigation {
  var selection: StaffID?
  var center: Double?
  var lastPan = Date.distantPast
  /// Display zoom steps (0.5 / 1.0 / 2.0). Density = S.pointsPerSecond * zoom.
  var zoom: CGFloat = 1.0
  static let zoomSteps: [CGFloat] = [0.5, 1.0, 2.0]
  static func snapped(_ z: CGFloat) -> CGFloat {
    zoomSteps.min(by: { abs($0 - z) < abs($1 - z) }) ?? 1.0
  }
  func setZoom(_ z: CGFloat) { zoom = Self.snapped(z) }
  func zoomIn() {
    let next = Self.zoomSteps.first { $0 > zoom + 0.001 } ?? Self.zoomSteps.last!
    zoom = next
  }
  func zoomOut() {
    let prev = Self.zoomSteps.last { $0 < zoom - 0.001 } ?? Self.zoomSteps.first!
    zoom = prev
  }
  func reset() {
    selection = nil
    center = nil
  }
}

struct ScoreView: View {
  typealias S = DesignTokens.Score
  @Environment(PlayerViewModel.self) private var vm
  @Environment(\.accessibilityReduceMotion) private var reduced
  let nav: ScoreNavigation
  @State private var layout = ScoreLayoutModel()
  @State private var scroll = ScrollPosition()
  @State private var visibleY: CGRect = .null
  @State private var pinchBase: CGFloat?

  private func rebuild() {
    layout = ScoreLayoutModel(
      segment: vm.scoreSnapshot?.segments.first { $0.index == vm.position.segment },
      channels: vm.staffChannels, showEmpty: vm.settings.showEmptyChannels)
    if let id = nav.selection, layout.lookup[id] == nil { nav.selection = nil }
  }

  private func toggle(_ id: StaffID) {
    nav.selection = (nav.selection == id) ? nil : id
  }

  var body: some View {
    let states = vm.mode == .simple ? [] : layout.rows.map { StaffState($0, vm: vm) }
    // No song (or nothing to show): no staff lines, no ruler, just the hint.
    let showsScore = vm.hasSong && !states.isEmpty
    // Only build native buttons for the viewport and one overscan row.
    let padding = layout.rowHeight
    let first = states.firstIndex { $0.row.y >= visibleY.minY - padding } ?? 0
    let end = states[first...].firstIndex { $0.row.y > visibleY.maxY + padding } ?? states.count
    VStack(spacing: 0) {
      if vm.mode == .pro && showsScore {
        MeasureRuler(layout: layout, nav: nav)
      }
      GeometryReader { bounds in
        ScrollView {
          ZStack(alignment: .topLeading) {
            if vm.mode == .pro && showsScore {
              Notation(layout: layout, states: states, nav: nav, clip: visibleY)
                .allowsHitTesting(false)
            }
            ScoreInput(
              pan: pan,
              select: { y in
                if let hit = layout.rows.first(where: {
                  abs($0.y - y) < layout.rowHeight / 2
                })?.id {
                  toggle(hit)
                } else {
                  nav.selection = nil
                }
              })
            ForEach(states[first..<end], id: \.row.id) { state in
              StaffRow(state: state) { toggle(state.row.id) }
                .frame(height: layout.rowHeight).offset(y: state.row.y - layout.rowHeight / 2)
            }
            if !showsScore {
              VStack(spacing: DesignTokens.space8) {
                Image(systemName: "music.note.list")
                  .font(.system(size: 34, weight: .light))
                  .foregroundStyle(.tertiary)
                Text(DesignTokens.Copy.emptyScore).foregroundStyle(.secondary)
              }
              .frame(maxWidth: .infinity, maxHeight: .infinity)
              // Keep the hint clear of the floating transport capsule.
              .padding(.bottom, 76)
              .allowsHitTesting(false)
            }
          }.frame(height: max(bounds.size.height, layout.height))
        }
        // Bottom inset so the last rows scroll clear of (and behind) the
        // floating translucent transport capsule.
        .contentMargins(.bottom, 76, for: .scrollContent)
        .scrollPosition($scroll)
        .onAppear {
          nav.zoom = ScoreNavigation.snapped(CGFloat(vm.settings.scoreZoom))
          rebuild()
        }
        .onScrollGeometryChange(for: CGRect.self) {
          $0.visibleRect
        } action: { _, rect in
          visibleY = rect
        }
      }
      // Docked channel strip (item 16): reserves layout space, never overlays notes.
      if vm.mode == .pro, let id = nav.selection, let index = layout.lookup[id],
        states.indices.contains(index)
      {
        Divider()
        ChannelFloatBar(state: states[index]) { nav.selection = nil }
          .padding(.horizontal, DesignTokens.space8).padding(.vertical, DesignTokens.space4)
          .transition(reduced ? .opacity : .move(edge: .bottom).combined(with: .opacity))
      }
    }
    .onChange(of: vm.scoreRevision) {
      nav.reset()
      scroll.scrollTo(y: 0)
      rebuild()
    }
    .onChange(of: vm.position.segment) {
      nav.center = nil
      rebuild()
    }
    .onChange(of: vm.staffKeys) { rebuild() }
    .onChange(of: vm.settings.showEmptyChannels) { rebuild() }
    .onChange(of: nav.zoom) { _, z in vm.settings.scoreZoom = Double(z) }
    .overlay(alignment: .topTrailing) {
      if nav.center != nil {
        Button("回到播放位置") { nav.center = nil }.buttonStyle(.glass).padding(DesignTokens.space8)
      }
    }
    .task(id: nav.lastPan) {
      guard nav.center != nil else { return }
      do {
        try await Task.sleep(for: .seconds(max(0, S.hold + nav.lastPan.timeIntervalSinceNow)))
        nav.center = nil
      } catch {}
    }
    .gesture(
      MagnifyGesture()
        .onChanged { value in
          if pinchBase == nil { pinchBase = nav.zoom }
          let base = pinchBase ?? nav.zoom
          nav.zoom = min(2.0, max(0.5, base * value.magnification))
        }
        .onEnded { _ in
          nav.setZoom(nav.zoom)
          pinchBase = nil
        }
    )
    .onExitCommand { nav.selection = nil }
    .animation(
      reduced ? DesignTokens.reducedFadeAnimation : DesignTokens.modeSwitchAnimation,
      value: nav.selection
    )
    .padding(DesignTokens.space8).glassPanel(.l1)
  }

  private func pan(_ dx: CGFloat) {
    guard let seg = layout.segment else { return }
    let density = S.pointsPerSecond * max(0.5, nav.zoom)
    nav.center = min(
      seg.measures.last?.seconds ?? 0,
      max(
        seg.measures.first?.seconds ?? 0, (nav.center ?? vm.displaySeconds) - dx / density
      ))
    nav.lastPan = Date()
  }
}

// Native horizontal wheel and drag, forwarding vertical scroll to the enclosing scroll view.
private struct ScoreInput: NSViewRepresentable {
  let pan: (CGFloat) -> Void
  let select: (CGFloat) -> Void
  func makeNSView(context: Context) -> Surface { Surface() }
  func updateNSView(_ view: Surface, context: Context) { view.input = self }
  final class Surface: NSView {
    override var isFlipped: Bool { true }
    var input: ScoreInput?
    var dragged = false
    override func scrollWheel(with event: NSEvent) {
      if abs(event.scrollingDeltaX) > abs(event.scrollingDeltaY) {
        input?.pan(event.scrollingDeltaX)
      } else {
        super.scrollWheel(with: event)
      }
    }
    override func mouseDown(with event: NSEvent) { dragged = false }
    override func mouseDragged(with event: NSEvent) {
      dragged = true
      input?.pan(event.deltaX)
    }
    override func mouseUp(with event: NSEvent) {
      if !dragged { input?.select(convert(event.locationInWindow, from: nil).y) }
    }
  }
}

/// Fixed top measure ruler (item 7+9+10): never scrolls vertically,
/// shows bar numbers, loop ranges, playhead handle and zoom controls.
private struct MeasureRuler: View {
  typealias S = DesignTokens.Score
  @Environment(PlayerViewModel.self) private var vm
  @Environment(\.accessibilityReduceMotion) private var reduced
  let layout: ScoreLayoutModel
  let nav: ScoreNavigation
  @State private var preview: Double?

  private func loopSecondsList() -> [ClosedRange<Double>] {
    var out: [ClosedRange<Double>] = []
    if let seg = layout.segment {
      let ranges: [LoopRange]
      if seg.index < vm.loopRanges.count {
        ranges = [vm.loopRanges[seg.index]]
      } else {
        ranges = vm.loopRanges
      }
      for r in ranges {
        if let s = ScoreLayoutModel.loopSeconds(r, measures: seg.measures) { out.append(s) }
      }
      if let loop = vm.loopRange, let dur = vm.durationSeconds, dur > 0 {
        let lo = max(0, loop.lowerBound) * dur, hi = min(1, loop.upperBound) * dur
        if hi > lo { out.append(lo...hi) }
      }
    }
    return out
  }

  var body: some View {
    TimelineView(
      .animation(
        minimumInterval: 1 / S.frameRate, paused: !vm.isPlaying || reduced || nav.center != nil)
    ) { time in
      let now = vm.scoreSeconds(at: time.date)
      let current = layout.measure(at: now)
      let center: Double = {
        if let c = nav.center { return c }
        if reduced, let seg = layout.segment, seg.measures.indices.contains(current) {
          return seg.measures[current].seconds
        }
        return now
      }()
      let loops = loopSecondsList()
      GeometryReader { geo in
        HStack(spacing: 0) {
          Canvas { ctx, size in
            drawRuler(&ctx, size, center: center, now: now, current: current, loops: loops)
            if let p = preview {
              let density = S.pointsPerSecond * max(0.5, nav.zoom)
              let width = max(0, size.width - S.start)
              let cursor = S.start + width * S.cursor
              let px = cursor + (p - center) * density
              var line = Path()
              line.move(to: CGPoint(x: px, y: 0))
              line.addLine(to: CGPoint(x: px, y: size.height))
              ctx.stroke(line, with: .color(DesignTokens.accentAmber), lineWidth: 1.5)
            }
          }
          .frame(height: 26)
          .contentShape(Rectangle())
          .gesture(
            DragGesture(minimumDistance: 0)
              .onChanged { value in
                let density = S.pointsPerSecond * max(0.5, nav.zoom)
                let w = max(0, geo.size.width - S.controls - S.start)
                let cursor = S.start + w * S.cursor
                guard let seg = layout.segment, seg.measures.count >= 2 else { return }
                let lo = seg.measures.first?.seconds ?? 0
                let hi = seg.measures.last?.seconds ?? 0
                preview = min(hi, max(lo, center + (value.location.x - cursor) / density))
              }
              .onEnded { value in
                let density = S.pointsPerSecond * max(0.5, nav.zoom)
                let w = max(0, geo.size.width - S.controls - S.start)
                let cursor = S.start + w * S.cursor
                guard let seg = layout.segment, seg.measures.count >= 2 else {
                  preview = nil
                  return
                }
                let lo = seg.measures.first?.seconds ?? 0
                let hi = seg.measures.last?.seconds ?? 0
                let target = min(
                  hi, max(lo, center + (value.location.x - cursor) / density))
                preview = nil
                Task { await vm.seek(to: target) }
              }
          )
          .accessibilityLabel("小節尺，拖曳可跳轉")
          HStack(spacing: 2) {
            Button("−") { nav.zoomOut() }
              .keyboardShortcut("-", modifiers: .command)
              .help("縮小（50%／100%／200%）")
            Button(Self.percent(nav.zoom)) { nav.setZoom(1.0) }
              .help("回到 100%")
              .frame(minWidth: 44)
            Button("+") { nav.zoomIn() }
              .keyboardShortcut("+", modifiers: .command)
              .help("放大（50%／100%／200%）")
          }
          .buttonStyle(.plain)
          .font(DesignTokens.auxFont)
          .frame(width: S.controls, height: 26)
        }
      }.frame(height: 26)
    }
  }

  static func percent(_ z: CGFloat) -> String {
    "\(Int((Double(z) * 100).rounded()))%"
  }

  private func drawRuler(
    _ ctx: inout GraphicsContext, _ size: CGSize, center: Double, now: Double,
    current: Int, loops: [ClosedRange<Double>]
  ) {
    let density = S.pointsPerSecond * max(0.5, nav.zoom)
    let width = max(0, size.width - S.start)
    let cursor = S.start + width * S.cursor
    func x(_ t: Double) -> CGFloat { cursor + (t - center) * density }
    ctx.fill(
      Path(CGRect(x: 0, y: 0, width: size.width, height: size.height)),
      with: .color(Color.primary.opacity(0.05)))
    guard let seg = layout.segment else { return }
    for loop in loops {
      let x1 = max(S.start, x(loop.lowerBound)), x2 = min(size.width, x(loop.upperBound))
      if x2 > x1 {
        ctx.fill(
          Path(CGRect(x: x1, y: 0, width: x2 - x1, height: size.height)),
          with: .color(DesignTokens.accentAmber.opacity(0.14)))
        for fx in [x1, x2] {
          var flag = Path()
          flag.move(to: CGPoint(x: fx, y: 2))
          flag.addLine(to: CGPoint(x: fx + 5, y: 2))
          flag.addLine(to: CGPoint(x: fx, y: 8))
          flag.closeSubpath()
          ctx.fill(flag, with: .color(DesignTokens.accentAmber.opacity(0.8)))
        }
      }
    }
    let range = layout.visible(center: center, width: width, zoom: nav.zoom)
    let probe: CGFloat =
      seg.measures.count >= 2
      ? abs(x(seg.measures[1].seconds) - x(seg.measures[0].seconds)) : 100
    let step = probe < 28 ? 4 : 1
    for i in range {
      guard i + 1 < seg.measures.count else { continue }
      let px = x(seg.measures[i].seconds)
      guard px >= S.start - 20, px <= size.width else { continue }
      var tick = Path()
      tick.move(to: CGPoint(x: px, y: size.height - 6))
      tick.addLine(to: CGPoint(x: px, y: size.height))
      ctx.stroke(tick, with: .color(Color.primary.opacity(0.35)), lineWidth: 1)
      let number = i + 1
      if step == 1 || number.isMultiple(of: step) {
        ctx.draw(
          Text(String(number)).font(DesignTokens.auxFont)
            .foregroundStyle(i == current ? DesignTokens.accentAmber : Color.secondary),
          at: CGPoint(x: px + 8, y: size.height / 2 - 1))
      }
    }
    // Playhead inverted-triangle handle (item 9).
    let px = x(now)
    if px >= S.start, px <= size.width {
      var tri = Path()
      tri.move(to: CGPoint(x: px - 5, y: 0))
      tri.addLine(to: CGPoint(x: px + 5, y: 0))
      tri.addLine(to: CGPoint(x: px, y: 8))
      tri.closeSubpath()
      ctx.fill(tri, with: .color(DesignTokens.accentAmber))
    }
  }
}

private struct Notation: View {
  typealias S = DesignTokens.Score
  @Environment(PlayerViewModel.self) private var vm
  @Environment(\.colorSchemeContrast) private var contrast
  @Environment(\.accessibilityReduceMotion) private var reduced
  let layout: ScoreLayoutModel
  let states: [StaffState]
  let nav: ScoreNavigation
  let clip: CGRect
  private static let steps = [0, 0, 1, 1, 2, 3, 3, 4, 4, 5, 5, 6]

  var body: some View {
    TimelineView(
      .animation(
        minimumInterval: 1 / S.frameRate, paused: !vm.isPlaying || reduced || nav.center != nil)
    ) { time in
      let now = vm.scoreSeconds(at: time.date)
      Canvas { context, size in
        draw(&context, size, now)
      }
    }.accessibilityHidden(true)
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

  private func addSeg(_ p: inout Path, _ x1: CGFloat, _ y1: CGFloat, _ x2: CGFloat, _ y2: CGFloat) {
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

  private func draw(_ ctx: inout GraphicsContext, _ size: CGSize, _ now: Double) {
    let ink = Color.primary.opacity(contrast == .increased ? 1 : S.staffInk)
    let density = S.pointsPerSecond * max(0.5, nav.zoom)
    let end = size.width - S.controls
    let width = max(0, end - S.start)
    let amber = DesignTokens.accentAmber
    func line(
      _ c: inout GraphicsContext, _ x: CGFloat, _ y: CGFloat, _ x2: CGFloat, _ y2: CGFloat,
      _ color: Color, _ thickness: CGFloat = 1
    ) {
      var p = Path()
      p.move(to: CGPoint(x: x, y: y))
      p.addLine(to: CGPoint(x: x2, y: y2))
      c.stroke(p, with: .color(color), lineWidth: thickness)
    }
    func staff(_ c: inout GraphicsContext, _ y: CGFloat) {
      for i in -2...2 {
        let h = y + CGFloat(i) * S.staffGap
        line(&c, S.start, h, end, h, ink)
      }
    }
    // Nothing loaded: draw nothing (ScoreView shows a plain hint instead).
    guard let seg = layout.segment, !states.isEmpty else { return }
    let cursor = S.start + width * S.cursor
    let current = layout.measure(at: now)
    let center =
      nav.center
      ?? (reduced ? (seg.measures.isEmpty ? now : seg.measures[current].seconds) : now)
    let range = layout.visible(center: center, width: width, zoom: nav.zoom)
    let origin = seg.measures.first?.seconds ?? 0
    let half = layout.rowHeight / 2
    let visible = clip.isNull ? CGRect(origin: .zero, size: size) : clip.insetBy(dx: 0, dy: -half)
    func x(_ t: Double) -> CGFloat { cursor + (t - center) * density }
    for state in states {
      let row = state.row
      let y = row.y
      guard y + row.groupHeight >= visible.minY, y - S.portHeight <= visible.maxY else { continue }
      if row.portHeading {
        // Section-header style (item 18): bold small label + full-width divider.
        ctx.draw(
          Text("Port \(Int(row.id.port)+1)").font(DesignTokens.auxFont.bold()),
          at: CGPoint(x: DesignTokens.space8, y: y - half - S.portHeight / 2), anchor: .leading)
        line(
          &ctx, S.groupWidth, y - half - S.portHeight / 2, size.width - DesignTokens.space8,
          y - half - S.portHeight / 2, Color.primary.opacity(0.18))
      }
      if row.groupHeight > 0 {
        let top = y - half + DesignTokens.space4
        let bottom = y - half + row.groupHeight - DesignTokens.space4
        let bx = S.groupWidth - DesignTokens.space8
        let family = DesignTokens.color(hex: ScoreLayoutModel.familyHex(row.family))
        line(&ctx, bx, top, bx, bottom, family, 2)
        for h in [top, bottom] { line(&ctx, bx, h, bx + DesignTokens.space4, h, family, 2) }
        ctx.draw(
          Text(row.groupName).font(DesignTokens.auxFont),
          at: CGPoint(x: DesignTokens.space4, y: (top + bottom) / 2), anchor: .leading)
      }
      guard visible.minY <= y, y <= visible.maxY else { continue }
      var c = ctx
      if state.quiet { c.opacity = S.quiet }
      if nav.selection == row.id {
        c.fill(
          Path(
            roundedRect: CGRect(
              x: S.groupWidth, y: y - half, width: size.width - S.groupWidth,
              height: layout.rowHeight), cornerRadius: DesignTokens.radiusWidget),
          with: .color(amber.opacity(DesignTokens.selectedPillOpacity)))
      }
      staff(&c, y)
      let glyph = row.clef == .treble ? "𝄞" : row.clef == .bass ? "𝄢" : "Ⅱ"
      c.draw(
        Text(glyph).font(.system(size: DesignTokens.timeSize)),
        at: CGPoint(x: S.start - S.clefWidth / 2, y: y))
      // Octave marks beside the clef (item 3).
      if let part = row.part,
        let mark = ScoreLayoutModel.octaveMark(
          lowPitch: part.lowPitch, highPitch: part.highPitch, clef: row.clef,
          isDrum: part.isDrum)
      {
        c.draw(
          Text(mark).font(.system(size: 8, weight: .semibold))
            .foregroundStyle(Color.secondary),
          at: CGPoint(x: S.start - S.clefWidth / 2 + 14, y: y - 11))
      }
      for i in range where layout.drawMeasure(i, around: current) {
        let px = x(seg.measures[i].seconds)
        guard px >= S.start, px <= end else { continue }
        line(&c, px, y - S.staffGap * 2, px, y + S.staffGap * 2, ink)
      }
    }
    ctx.clip(to: Path(CGRect(x: S.start, y: 0, width: width, height: size.height)))
    // Current-measure wash (item 8): one fill across the full height.
    if seg.measures.count >= 2, current + 1 < seg.measures.count {
      let x1 = max(S.start, x(seg.measures[current].seconds))
      let x2 = min(S.start + width, x(seg.measures[current + 1].seconds))
      if x2 > x1 {
        ctx.fill(
          Path(CGRect(x: x1, y: 0, width: x2 - x1, height: size.height)),
          with: .color(amber.opacity(0.06)))
      }
    }
    let local = now - origin
    // Batched paths (fixed draw count, independent of note count).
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
    let transpose = vm.transpose
    let tailH = S.head * 0.35
    for i in range {
      let nearby = layout.drawMeasure(i, around: current)
      for n in seg.timeline.notesByMeasure[i] {
        let px = x(origin + n.startSeconds)
        let ex = x(origin + n.endSeconds)
        // Long tails survive the head scrolling off the left edge (item 2).
        guard ex >= S.start - S.head, px <= end + S.head,
          let index = layout.lookup[StaffID(port: n.destPort, channel: n.destChannel)],
          states.indices.contains(index)
        else { continue }
        let headVisible = px >= S.start - S.head && px <= end + S.head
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
          let startX = max(px + r * 0.4, S.start)
          if active {
            let nx = x(now)
            if nx > startX {
              tailLit.addPath(
                Path(roundedRect: CGRect(
                  x: startX, y: tailY, width: max(1, min(ex, nx) - startX), height: tailH),
                cornerRadius: tailH / 2))
            }
            if ex > max(nx, startX) {
              tailDim.addPath(
                Path(roundedRect: CGRect(
                  x: max(nx, startX), y: tailY, width: ex - max(nx, startX), height: tailH),
                cornerRadius: tailH / 2))
            }
          } else if state.quiet {
            tailQuiet.addPath(
              Path(roundedRect: CGRect(
                x: startX, y: tailY, width: max(1, ex - startX), height: tailH),
              cornerRadius: tailH / 2))
          } else {
            tailDim.addPath(
              Path(roundedRect: CGRect(
                x: startX, y: tailY, width: max(1, ex - startX), height: tailH),
              cornerRadius: tailH / 2))
          }
        }
        // Heads, ledger lines, sharps and drum glyphs only draw while the
        // head itself is on screen; tails above already cover the rest.
        if headVisible {
        // Overflow triangles instead of clamped wrong pitches (item 3).
        if overflow != 0 {
          var target = active ? accLit : (state.quiet ? accQuiet : accDim)
          addTriangle(&target, cx: px, cy: py, r: r, up: overflow < 0)
          if active { accLit = target } else if state.quiet { accQuiet = target } else {
            accDim = target
          }
          continue
        }
        if isDrumRow {
          switch drumHead {
          case .filled:
            addHeadTo(
              active, state, local: local, note: n, past: &past, future: &future,
              dimPast: &dimPast, dimFuture: &dimFuture, lit: &lit,
              cx: px, cy: py, rx: r, ry: r * 0.7)
          case .dot:
            addHeadTo(
              active, state, local: local, note: n, past: &past, future: &future,
              dimPast: &dimPast, dimFuture: &dimFuture, lit: &lit,
              cx: px, cy: py, rx: r * 0.55, ry: r * 0.4)
          case .x:
            if active { addX(&accLit, cx: px, cy: py, r: r) } else if state.quiet {
              addX(&accQuiet, cx: px, cy: py, r: r)
            } else { addX(&accDim, cx: px, cy: py, r: r) }
            // Ledger for top-line cymbals.
            if abs(Int((row.y - py) / (S.staffGap / 2))) >= 6 {
              if active { addSeg(&accLit, px - S.head, py, px + S.head, py) } else if state.quiet {
                addSeg(&accQuiet, px - S.head, py, px + S.head, py)
              } else { addSeg(&accDim, px - S.head, py, px + S.head, py) }
            }
          case .xCircle:
            if active {
              addX(&accLit, cx: px, cy: py, r: r)
              accLit.addEllipse(in: CGRect(x: px + r + 1, y: py - r * 0.5, width: r, height: r))
            } else if state.quiet {
              addX(&accQuiet, cx: px, cy: py, r: r)
              accQuiet.addEllipse(in: CGRect(x: px + r + 1, y: py - r * 0.5, width: r, height: r))
            } else {
              addX(&accDim, cx: px, cy: py, r: r)
              accDim.addEllipse(in: CGRect(x: px + r + 1, y: py - r * 0.5, width: r, height: r))
            }
          case .diamond:
            if active { addDiamond(&accLit, cx: px, cy: py, r: r) } else if state.quiet {
              addDiamond(&accQuiet, cx: px, cy: py, r: r)
            } else { addDiamond(&accDim, cx: px, cy: py, r: r) }
          case .triangle:
            if active { addTriangle(&accLit, cx: px, cy: py, r: r, up: true) } else if state.quiet {
              addTriangle(&accQuiet, cx: px, cy: py, r: r, up: true)
            } else { addTriangle(&accDim, cx: px, cy: py, r: r, up: true) }
          }
          continue
        }
        // Pitched heads + ledger + sharps.
        let pitch = max(0, min(127, Int(n.pitch) + transpose + rowShift * 12))
        let step = pitch / 12 * 7 + Self.steps[pitch % 12]
        let offset = (row.clef == .bass ? 29 : 41) - step
        for k in stride(from: 6, through: abs(offset), by: 2) {
          let h = row.y + CGFloat(k * offset.signum()) * S.staffGap / 2
          if active { addSeg(&accLit, px - S.head, h, px + S.head, h) } else if state.quiet {
            addSeg(&accQuiet, px - S.head, h, px + S.head, h)
          } else { addSeg(&accDim, px - S.head, h, px + S.head, h) }
        }
        addHeadTo(
          active, state, local: local, note: n, past: &past, future: &future,
          dimPast: &dimPast, dimFuture: &dimFuture, lit: &lit,
          cx: px, cy: py, rx: r, ry: r * 0.7)
        // Sharps follow the transposed (sounding) pitch, matching the head.
        let sharpPitch = UInt8(pitch)
        if ScoreLayoutModel.showsSharp(
          pitch: sharpPitch, isDrum: false, compact: layout.compact, zoom: nav.zoom)
        {
          if active { addSharp(&accLit, cx: px - r - 5, cy: py) } else if state.quiet {
            addSharp(&accQuiet, cx: px - r - 5, cy: py)
          } else { addSharp(&accDim, cx: px - r - 5, cy: py) }
        } else if ScoreLayoutModel.needsSharp(pitch: sharpPitch, isDrum: false) {
          // Compact / 50% zoom: white dot inside the head instead (item 4).
          whiteDot.addEllipse(in: CGRect(x: px - 1.2, y: py - 1.2, width: 2.4, height: 2.4))
        }
        }
      }
    }
    ctx.fill(past, with: .color(.primary.opacity(S.past)))
    ctx.fill(future, with: .color(.primary.opacity(S.future)))
    ctx.fill(dimPast, with: .color(.primary.opacity(S.past * S.quiet)))
    ctx.fill(dimFuture, with: .color(.primary.opacity(S.future * S.quiet)))
    ctx.fill(lit, with: .color(amber))
    ctx.fill(whiteDot, with: .color(.white.opacity(0.85)))
    ctx.fill(tailDim, with: .color(.primary.opacity(0.28)))
    ctx.fill(tailQuiet, with: .color(.primary.opacity(0.28 * S.quiet)))
    ctx.fill(tailLit, with: .color(amber.opacity(0.85)))
    ctx.stroke(accDim, with: .color(.primary.opacity(0.6)), lineWidth: 1)
    ctx.stroke(accQuiet, with: .color(.primary.opacity(0.6 * S.quiet)), lineWidth: 1)
    ctx.stroke(accLit, with: .color(amber), lineWidth: 1.2)
    // Playhead glow + line (item 9).
    ctx.fill(
      Path(CGRect(x: cursor - 12, y: 0, width: 12, height: size.height)),
      with: .linearGradient(
        Gradient(colors: [amber.opacity(0), amber.opacity(0.25)]),
        startPoint: CGPoint(x: cursor - 12, y: 0), endPoint: CGPoint(x: cursor, y: 0)))
    line(&ctx, cursor, 0, cursor, size.height, amber, 2)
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
      if local >= n.endSeconds { addHead(&dimPast, cx: cx, cy: cy, rx: rx, ry: ry) } else {
        addHead(&dimFuture, cx: cx, cy: cy, rx: rx, ry: ry)
      }
    } else if local >= n.endSeconds {
      addHead(&past, cx: cx, cy: cy, rx: rx, ry: ry)
    } else {
      addHead(&future, cx: cx, cy: cy, rx: rx, ry: ry)
    }
  }
}

extension Int {
  fileprivate func signum() -> Int { self == 0 ? 0 : (self > 0 ? 1 : -1) }
}
