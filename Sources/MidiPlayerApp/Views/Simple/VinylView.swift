// SPDX-License-Identifier: GPL-3.0-or-later
import SwiftUI

extension DesignTokens {
  enum Listening {
    static let turnSeconds = 18.0, idleSeconds = 3.0
    static let discLimit: CGFloat = 480, discFraction: CGFloat = 0.43
    static let labelFraction: CGFloat = 0.34, spindle: CGFloat = 12
    static let lcdHeight: CGFloat = 156
    static let grooves = 44, reflection = 0.16
  }
}

struct VinylView: View {
  typealias L = DesignTokens.Listening
  let playing: Bool
  @Environment(\.accessibilityReduceMotion) private var reduced
  @Environment(\.scenePhase) private var scenePhase
  @Environment(\.midiUIActive) private var uiActive
  @State private var accumulated = 0.0
  @State private var started: Date?

  var body: some View {
    GeometryReader { geo in
      let diameter = min(geo.size.width, geo.size.height)
      ZStack {
        Circle().fill(.black)
        Circle().fill(
          AngularGradient(colors: [.black, .gray, .black, .black, .gray, .black], center: .center)
        ).opacity(L.reflection)
        Canvas { c, size in
          let step = diameter * (1 - L.labelFraction) / CGFloat(2 * L.grooves)
          for i in 1..<L.grooves {
            let inset = CGFloat(i) * step
            c.stroke(
              Path(ellipseIn: CGRect(origin: .zero, size: size).insetBy(dx: inset, dy: inset)),
              with: .color(.white.opacity(L.reflection)), lineWidth: step / 4)
          }
        }
        TimelineView(.animation(paused: started == nil || scenePhase != .active || !uiActive)) { time in
          let elapsed = accumulated + (started.map { time.date.timeIntervalSince($0) } ?? 0)
          ZStack {
            Circle().fill(DesignTokens.accentAmber.gradient)
            Image(systemName: "music.note").font(DesignTokens.songTitleFont).foregroundStyle(.black)
              .offset(y: -diameter * L.labelFraction / 4)
            Circle().fill(.black).frame(width: L.spindle)
          }.frame(width: diameter * L.labelFraction)
            .rotationEffect(.degrees(elapsed * 360 / L.turnSeconds))
        }
      }.frame(width: diameter, height: diameter)
    }.aspectRatio(1, contentMode: .fit)
      .onChange(of: playing && !reduced, initial: true) { _, spin in
        let now = Date()
        if let started { accumulated += now.timeIntervalSince(started) }
        started = spin ? now : nil
      }.accessibilityHidden(true)
  }
}
