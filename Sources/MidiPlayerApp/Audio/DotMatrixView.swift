// SPDX-License-Identifier: GPL-3.0-or-later
// U05: fixed 16x16 dot-matrix view — one Canvas, subscribes DIRECTLY to its
// SpectrumAnalyzer (never through PlayerViewModel, so 60 fps frames don't
// redraw the window). Decorative for VoiceOver.
//
// Retro LCD look: the 16x16 grid is always drawn on a centred SQUARE (cells
// are never stretched), every cell has a dim unlit pixel behind it, and lit
// pixels get a soft phosphor halo (large views only, to stay cheap at 60 fps).

import MidiCompat
import MidiEngineKit
import SwiftUI

public struct DotMatrixView: View {
    /// What the view shows when there is no hardware dot-matrix frame.
    public enum Mode: Sendable {
        /// Live 16-band spectrum (hardware frame has priority). Default.
        case spectrumOrHardware
        /// Static music-note emblem (hardware frame has priority).
        case hardwareOrEmblem
        /// SC-88 style: hardware SysEx dots (priority) → with a song the
        /// 16-channel MIDI part level matrix → idle `♪` standby pattern.
        case hardwareOrPartMeters(hasSong: Bool)
        /// Retro LCD: hardware SysEx dots (priority) → with a song playing or
        /// paused a beat-driven 16x16 animation → static `♪` standby.
        case hardwareOrAnimation(DotMatrixAnimationSelection)
    }

    /// What is drawn for a frame (pure; unit-tested for priority/fallback).
    public enum Content: Equatable, Sendable {
        case hardware
        case spectrum
        case partMeters
        case animation
        case emblem
    }

    public static func content(for frame: SpectrumFrame, mode: Mode) -> Content {
        if frame.hardware != nil { return .hardware }
        switch mode {
        case .spectrumOrHardware: return .spectrum
        case .hardwareOrEmblem: return .emblem
        case .hardwareOrPartMeters(let hasSong): return hasSong ? .partMeters : .emblem
        case .hardwareOrAnimation(let selection):
            return selection.activity == .stopped ? .emblem : .animation
        }
    }

    private let analyzer: SpectrumAnalyzer
    private let tint: Color
    private let mode: Mode

    public init(analyzer: SpectrumAnalyzer, tint: Color, mode: Mode = .spectrumOrHardware) {
        self.analyzer = analyzer
        self.tint = tint
        self.mode = mode
    }

    /// 16x16 eighth-note emblem (`#` = lit), row 0 on top.
    static let emblemRows: [String] = [
        "................",
        "................",
        "..........##....",
        "..........#.#...",
        "..........#.....",
        "..........#.....",
        "..........#.....",
        "..........#.....",
        "..........#.....",
        "..........#.....",
        "..........#.....",
        ".......####.....",
        "......#####.....",
        "......#####.....",
        ".......###......",
        "................",
    ]

    public var body: some View {
        Canvas { context, size in
            let frame = analyzer.frame
            let grid = Self.gridRect(in: size)
            drawUnlit(in: &context, grid: grid)
            switch Self.content(for: frame, mode: mode) {
            case .hardware:
                if let hardware = frame.hardware {
                    drawHardware(hardware, in: &context, grid: grid)
                }
            case .spectrum:
                drawSpectrum(cells: frame.cells, peaks: frame.peaks, in: &context, grid: grid)
            case .partMeters:
                // Same geometry as the spectrum: 16 columns = MIDI channels.
                drawSpectrum(
                    cells: frame.partCells, peaks: frame.partPeaks, in: &context, grid: grid)
            case .animation:
                if case .hardwareOrAnimation(let selection) = mode,
                    let rows = selection.rows(cells: frame.cells)
                {
                    drawRows(rows, in: &context, grid: grid)
                } else {
                    drawEmblem(in: &context, grid: grid)
                }
            case .emblem:
                drawEmblem(in: &context, grid: grid)
            }
        }
        .accessibilityHidden(true)
    }

    // MARK: Geometry

    /// Centred square: cells stay 1:1 whatever the proposed size is.
    static func gridRect(in size: CGSize) -> CGRect {
        let side = min(size.width, size.height)
        return CGRect(
            x: (size.width - side) / 2, y: (size.height - side) / 2, width: side, height: side)
    }

    /// Gap between neighbouring pixels (fraction of one cell).
    private static let gapRatio: CGFloat = 0.18

    private func cellRect(col: Int, row: Int, grid: CGRect) -> CGRect {
        let cell = grid.width / CGFloat(DesignTokens.dotCellsPerSide)
        let inset = cell * Self.gapRatio / 2
        return CGRect(
            x: grid.minX + CGFloat(col) * cell + inset,
            y: grid.minY + CGFloat(row) * cell + inset,
            width: cell - inset * 2, height: cell - inset * 2
        )
    }

    private func path(_ rect: CGRect) -> Path {
        Path(roundedRect: rect, cornerRadius: max(0.5, rect.width * 0.14))
    }

    // MARK: Drawing

    /// All 256 unlit pixels (the physical LCD grid, visible even when idle).
    private func drawUnlit(in context: inout GraphicsContext, grid: CGRect) {
        let shading = GraphicsContext.Shading.color(tint.opacity(0.10))
        for col in 0..<DesignTokens.dotCellsPerSide {
            for row in 0..<DesignTokens.dotCellsPerSide {
                context.fill(path(cellRect(col: col, row: row, grid: grid)), with: shading)
            }
        }
    }

    private func lit(
        _ rect: CGRect, opacity: Double = 1, glow: Bool, in context: inout GraphicsContext
    ) {
        if glow {
            let halo = rect.insetBy(dx: -rect.width * 0.35, dy: -rect.height * 0.35)
            context.fill(path(halo), with: .color(tint.opacity(0.16 * opacity)))
        }
        context.fill(path(rect), with: .color(tint.opacity(opacity)))
    }

    private func drawSpectrum(
        cells: [Int], peaks: [Int], in context: inout GraphicsContext, grid: CGRect
    ) {
        let side = DesignTokens.dotCellsPerSide
        let glow = grid.width >= 40
        for col in 0..<side {
            let level = col < cells.count ? cells[col] : 0
            let peak = col < peaks.count ? peaks[col] : 0
            // Row 0 is the TOP; level n lights the bottom n rows.
            let litFrom = side - level
            for row in 0..<side {
                let rect = cellRect(col: col, row: row, grid: grid)
                if row >= litFrom {
                    lit(rect, glow: glow, in: &context)
                } else if row == litFrom - 1, peak > level {
                    // Hold dot hovers just above the bar, dimmer.
                    lit(rect, opacity: DesignTokens.dotPeakOpacity, glow: false, in: &context)
                } else if row == side - 1 {
                    // Baseline: bottom cell always glows faintly.
                    lit(rect, opacity: DesignTokens.dotBaselineOpacity, glow: false, in: &context)
                }
            }
        }
    }

    private func drawHardware(
        _ matrix: DotMatrix16, in context: inout GraphicsContext, grid: CGRect
    ) {
        let glow = grid.width >= 40
        for col in 0..<DesignTokens.dotCellsPerSide {
            for row in 0..<DesignTokens.dotCellsPerSide where matrix.isSet(x: col, y: row) {
                lit(cellRect(col: col, row: row, grid: grid), glow: glow, in: &context)
            }
        }
    }

    private func drawEmblem(in context: inout GraphicsContext, grid: CGRect) {
        drawRows(Self.emblemRows, in: &context, grid: grid)
    }

    /// 16 rows × 16 characters, `#` = lit pixel.
    private func drawRows(_ rows: [String], in context: inout GraphicsContext, grid: CGRect) {
        let glow = grid.width >= 40
        for (row, line) in rows.enumerated() where row < DesignTokens.dotCellsPerSide {
            for (col, ch) in line.enumerated() where ch == "#" && col < DesignTokens.dotCellsPerSide {
                lit(cellRect(col: col, row: row, grid: grid), glow: glow, in: &context)
            }
        }
    }
}

/// 12 pt caption under the retro dot block (`SYSEX DOT` / `CH 1-16` /
/// `STANDBY`). Reads the analyzer itself so its host view never subscribes
/// to the 60 fps frame.
public struct DotMatrixCaption: View {
    public static let height: CGFloat = 12

    private let analyzer: SpectrumAnalyzer
    private let tint: Color
    private let hasSong: Bool

    public init(analyzer: SpectrumAnalyzer, tint: Color, hasSong: Bool) {
        self.analyzer = analyzer
        self.tint = tint
        self.hasSong = hasSong
    }

    public static func text(hardware: Bool, hasSong: Bool) -> String {
        if hardware { return "SYSEX DOT" }
        return hasSong ? "CH 1-16" : "STANDBY"
    }

    public var body: some View {
        Text(Self.text(hardware: analyzer.frame.hardware != nil, hasSong: hasSong))
            .font(.system(size: 8, design: .monospaced))
            .foregroundStyle(tint.opacity(0.55))
            .lineLimit(1)
            .frame(maxWidth: .infinity, minHeight: Self.height, maxHeight: Self.height)
            .accessibilityHidden(true)
    }
}

/// The retro LCD's left window: a `DotMatrixView` in animation mode plus the
/// clock that drives it. Only this small view ticks (TimelineView, ~20 fps and
/// only while playing); the parent LCD never subscribes to frames. Clicking
/// cycles the animation mode.
public struct RetroDotAnimationView: View {
    private let analyzer: SpectrumAnalyzer
    private let tint: Color
    private let hasSong: Bool
    private let state: MIDIPlayerState
    private let bpm: Double?
    private let tempoScale: Double

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.midiUIActive) private var uiActive
    @State private var mode: DotMatrixAnimationMode = .autoCycle
    @State private var phase = DotMatrixPhase()

    public init(
        analyzer: SpectrumAnalyzer, tint: Color, hasSong: Bool, state: MIDIPlayerState,
        bpm: Double?, tempoScale: Double
    ) {
        self.analyzer = analyzer
        self.tint = tint
        self.hasSong = hasSong
        self.state = state
        self.bpm = bpm
        self.tempoScale = tempoScale
    }

    public var body: some View {
        let activity = DotMatrixAnimationActivity.from(hasSong: hasSong, state: state)
        let running = activity == .playing && !reduceMotion
        TimelineView(.animation(minimumInterval: 1.0 / 20.0, paused: !running || scenePhase != .active || !uiActive)) { timeline in
            let beats = advance(date: timeline.date, activity: activity, running: running)
            DotMatrixView(
                analyzer: analyzer, tint: tint,
                mode: .hardwareOrAnimation(
                    DotMatrixAnimationSelection(
                        activity: activity, beats: beats, mode: mode, reduceMotion: reduceMotion)))
        }
        .contentShape(Rectangle())
        .onTapGesture { mode = mode.next }
        .help(mode.helpText)
    }

    private func advance(
        date: Date, activity: DotMatrixAnimationActivity, running: Bool
    ) -> Double {
        if activity == .stopped {
            if phase.beats != 0 { phase.reset() }
            return 0
        }
        let effective = DotMatrixAnimationClock.effectiveBPM(bpm: bpm, tempoScale: tempoScale)
        return phase.advance(to: date, bpm: effective, playing: running)
    }
}
