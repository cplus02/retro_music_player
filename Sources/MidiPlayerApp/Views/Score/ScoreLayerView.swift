// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import QuartzCore
import SwiftUI

/// An absolute one-second window, not elapsed time since a view appeared.
/// Sustained notes spanning either boundary must stay in the changing pass.
enum ScorePass {
    case all
    case stable(Double)
    case changing(Double)

    var overscan: Double {
        if case .stable = self { return 1 }
        return 0
    }

    /// Stable geometry can already be one bucket old when CA starts
    /// interpolating. Reserve that distance as well as the animation lead.
    var lead: Double {
        if case .all = self { return 0 }
        return overscan + ScoreMotion.lead
    }

    func includes(start: Double, end: Double) -> Bool {
        switch self {
        case .all: true
        case .stable(let bucket): end <= bucket || start >= bucket + 1
        case .changing(let bucket): !(end <= bucket || start >= bucket + 1)
        }
    }
}

/// Both the ruler and the notes sample the same audio-derived position at the
/// same display-link target. CA fills in the display refreshes between ticks;
/// it never feeds a second time estimate back into playback or hit testing.
struct ScoreMotion {
    /// Launch with `-scoreScrollEngine canvas` to compare or fall back without
    /// changing preferences or removing the shared geometry implementation.
    static let enabled = UserDefaults.standard.string(forKey: "scoreScrollEngine") != "canvas"
    typealias S = DesignTokens.Score
    let now: Double
    let target: CFTimeInterval
    let zoom: CGFloat
    let rate: Double
    let duration: Double?

    static let lead = 1.0
    var density: CGFloat { S.pointsPerSecond * max(0.5, zoom) }
    func displacement(from anchor: Double) -> CGFloat { (anchor - now) * density }

    /// Bound extrapolation when delivery stops (sleep, stall or end of song).
    /// A seek replaces this animation, never interpolates across the jump.
    func animation(at mediaTime: CFTimeInterval) -> CABasicAnimation? {
        guard rate > 0, rate.isFinite else { return nil }
        let limit = min(0.55, Self.lead / rate, ((duration ?? .infinity) - now) / rate)
        let elapsed = mediaTime - target
        guard elapsed < limit, elapsed >= -0.1, limit > 0 else { return nil }
        let animation = CABasicAnimation(keyPath: "transform.translation.x")
        // Ask the compositor for intermediate refreshes, independently of
        // the 30 Hz cadence for note-state updates and anchor corrections.
        animation.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 60)
        animation.fromValue = -elapsed * rate * density
        animation.toValue = -limit * rate * density
        animation.beginTime = mediaTime
        animation.duration = limit - elapsed
        animation.timingFunction = CAMediaTimingFunction(name: .linear)
        animation.fillMode = .both
        animation.isRemovedOnCompletion = false
        return animation
    }
}

extension CAShapeLayer {
    /// The flipped AppKit host places sublayers top-down, but on macOS the
    /// vector content of each shape is still drawn bottom-up. Reflect only
    /// that content, not CATextLayer or the scrolling coordinate system.
    func setScoreFrame(_ rect: CGRect, scale: CGFloat) {
        bounds = CGRect(origin: .zero, size: rect.size)
        position = CGPoint(x: rect.midX, y: rect.midY)
        contentsScale = scale
        setAffineTransform(CGAffineTransform(scaleX: 1, y: -1))
    }
}

/// Layer-hosting only. Let the SwiftUI ScrollView, ScoreInput and ruler
/// gestures handle every event. The gutter, buttons and cursor never scroll.
@MainActor class ScoreLayerView: NSView {
    typealias S = DesignTokens.Score
    let viewport = CALayer()
    let scrolling = CALayer()

    override init(frame: NSRect) {
        super.init(frame: frame)
        let root = CALayer()
        root.frame = bounds
        root.isGeometryFlipped = true
        layer = root
        wantsLayer = true
        root.addSublayer(viewport)
        viewport.masksToBounds = true
        viewport.addSublayer(scrolling)
    }

    required init?(coder: NSCoder) { nil }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer?.frame = bounds
        CATransaction.commit()
    }

    func update(size: CGSize, width: CGFloat, motion: ScoreMotion, draw: () -> Void) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        viewport.frame = CGRect(x: S.start, y: 0, width: max(0, width), height: size.height)
        scrolling.frame = CGRect(x: -S.start, y: 0, width: size.width, height: size.height)
        draw()
        let t = scrolling.convertTime(CACurrentMediaTime(), from: nil)
        if let animation = motion.animation(at: t) {
            scrolling.add(animation, forKey: "scoreScroll")
        } else {
            scrolling.removeAnimation(forKey: "scoreScroll")
        }
    }
}
