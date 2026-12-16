// SPDX-License-Identifier: GPL-3.0-or-later
// Retro dot-matrix animation library for the left 16x16 window of the retro
// LCD. Every animation is a plain table of 16x16 pixel frames (16 rows of 16
// characters, `#` = lit, `.` = dark) drawn with the same square LED cells,
// dim unlit pixels and phosphor halo as the rest of the panel. No image
// assets, no randomness: frame choice is a pure function of the song's beat
// position (and, for the speaker, the real low-frequency energy), so all of it
// is unit-testable without a view.

import Foundation
import MidiEngineKit

// MARK: - Styles

public enum DotMatrixAnimationStyle: String, CaseIterable, Sendable {
    /// ♪ / ♫ bounce with the beat and pixel sparkles.
    case bouncingNote
    /// Cassette with two turning reels.
    case cassette
    /// Round speaker whose concentric waves follow the bass energy.
    case pulseSpeaker
    /// Mini keyboard: keys press while notes float up.
    case miniPiano
    /// 90s sound-module classic: scrolling sine wave over twinkling stars.
    case retroWave

    public var title: String {
        switch self {
        case .bouncingNote: L10n.tr("DotMatrixAnimations.bouncingNote")
        case .cassette: L10n.tr("DotMatrixAnimations.cassette")
        case .pulseSpeaker: L10n.tr("DotMatrixAnimations.pulseSpeaker")
        case .miniPiano: L10n.tr("DotMatrixAnimations.miniPiano")
        case .retroWave: L10n.tr("DotMatrixAnimations.retroWave")
        }
    }

    /// 16 rows of 16 characters per frame.
    public var frames: [[String]] {
        switch self {
        case .bouncingNote: DotMatrixAnimationTables.bouncingNoteFrames
        case .cassette: DotMatrixAnimationTables.cassetteFrames
        case .pulseSpeaker: DotMatrixAnimationTables.pulseSpeakerFrames
        case .miniPiano: DotMatrixAnimationTables.miniPianoFrames
        case .retroWave: DotMatrixAnimationTables.retroWaveFrames
        }
    }

    public var frameCount: Int { frames.count }

    /// Frame shown when Reduce Motion is on (no flicker, still recognisable).
    public var representativeFrameIndex: Int {
        switch self {
        case .pulseSpeaker, .miniPiano: 1
        default: 0
        }
    }

    public var representativeRows: [String] { frames[representativeFrameIndex] }

    /// Beat-driven frame (every half beat advances one frame). The speaker
    /// ignores this in the live view and uses `bassLevel` instead.
    public func frameIndex(atBeat beats: Double) -> Int {
        let ticks = Int((max(beats, 0) * DotMatrixAnimationClock.framesPerBeat).rounded(.down))
        return ticks % frameCount
    }

    /// Speaker frame for a bass level (0...3).
    public func speakerRows(bassLevel: Int) -> [String] {
        let frames = DotMatrixAnimationTables.pulseSpeakerFrames
        return frames[min(max(bassLevel, 0), frames.count - 1)]
    }
}

// MARK: - Modes

/// Which animation the left window plays. Clicking the window cycles
/// `auto → 跳動音符 → 復古卡帶 → 脈衝揚聲器 → 像素琴鍵 → 星海波浪 → auto`.
public enum DotMatrixAnimationMode: Equatable, Hashable, Sendable {
    case autoCycle
    case fixed(DotMatrixAnimationStyle)

    public static let cycle: [DotMatrixAnimationMode] =
        [.autoCycle] + DotMatrixAnimationStyle.allCases.map { .fixed($0) }

    public var next: DotMatrixAnimationMode {
        let all = Self.cycle
        let index = all.firstIndex(of: self) ?? 0
        return all[(index + 1) % all.count]
    }

    public var title: String {
        switch self {
        case .autoCycle: L10n.tr("DotMatrixAnimations.autoCycle")
        case .fixed(let style): style.title
        }
    }

    public var helpText: String { L10n.tr("ui.9a68045db6", "\(title)") }
}

// MARK: - Clock

public enum DotMatrixAnimationClock {
    /// One frame per half beat.
    public static let framesPerBeat = 2.0
    /// Auto-cycle moves to the next animation every 16 beats.
    public static let beatsPerStyle = 16.0
    public static let defaultBPM = 120.0

    /// Real song tempo × the user's tempo scale; 120 when the song has no tempo.
    public static func effectiveBPM(bpm: Double?, tempoScale: Double) -> Double {
        guard let bpm, bpm > 0 else { return defaultBPM * max(tempoScale, 0.1) }
        return bpm * max(tempoScale, 0.1)
    }

    /// Style the auto-cycle plays at a beat position.
    public static func autoStyle(atBeat beats: Double) -> DotMatrixAnimationStyle {
        let styles = DotMatrixAnimationStyle.allCases
        let segment = Int((max(beats, 0) / beatsPerStyle).rounded(.down))
        return styles[segment % styles.count]
    }

    /// Beats since the current style started, so every style starts at frame 0.
    static func localBeat(_ beats: Double) -> Double {
        max(beats, 0).truncatingRemainder(dividingBy: beatsPerStyle)
    }

    public static func style(for mode: DotMatrixAnimationMode, atBeat beats: Double)
        -> DotMatrixAnimationStyle
    {
        switch mode {
        case .autoCycle: autoStyle(atBeat: beats)
        case .fixed(let style): style
        }
    }

    /// Bass level 0...3 from the average of the four lowest analyzer bands
    /// (`SpectrumFrame.cells[0..<4]`, each 0...16).
    public static func bassLevel(cells: [Int]) -> Int {
        let low = cells.prefix(4)
        guard !low.isEmpty else { return 0 }
        let average = Double(low.reduce(0, +)) / Double(low.count)
        switch average {
        case ..<1: return 0
        case ..<4: return 1
        case ..<8: return 2
        default: return 3
        }
    }
}

// MARK: - What is shown

public enum DotMatrixAnimationActivity: Equatable, Sendable {
    /// No song, idle, ready, ended, loading or failed → static ♪ standby.
    case stopped
    /// Frozen on the current frame.
    case paused
    case playing

    public static func from(hasSong: Bool, state: MIDIPlayerState) -> Self {
        guard hasSong else { return .stopped }
        switch state {
        case .playing: return .playing
        case .paused: return .paused
        default: return .stopped
        }
    }
}

/// Everything the dot view needs besides the 60 fps frame.
public struct DotMatrixAnimationSelection: Equatable, Sendable {
    public var activity: DotMatrixAnimationActivity
    /// Accumulated beat position (frozen while paused).
    public var beats: Double
    public var mode: DotMatrixAnimationMode
    public var reduceMotion: Bool

    public init(
        activity: DotMatrixAnimationActivity, beats: Double,
        mode: DotMatrixAnimationMode = .autoCycle, reduceMotion: Bool = false
    ) {
        self.activity = activity
        self.beats = beats
        self.mode = mode
        self.reduceMotion = reduceMotion
    }

    /// Style currently shown.
    public var style: DotMatrixAnimationStyle {
        DotMatrixAnimationClock.style(for: mode, atBeat: beats)
    }

    /// Rows to draw, or nil when the static standby `♪` applies.
    public func rows(cells: [Int]) -> [String]? {
        guard activity != .stopped else { return nil }
        let style = self.style
        if reduceMotion { return style.representativeRows }
        if style == .pulseSpeaker {
            return style.speakerRows(bassLevel: DotMatrixAnimationClock.bassLevel(cells: cells))
        }
        let local = mode == .autoCycle ? DotMatrixAnimationClock.localBeat(beats) : beats
        return style.frames[style.frameIndex(atBeat: local)]
    }
}

/// Accumulates beats from the real tempo while playing; frozen otherwise.
/// Reference type so the TimelineView closure can advance it without state
/// invalidation loops.
@MainActor
public final class DotMatrixPhase {
    public private(set) var beats = 0.0
    private var lastDate: Date?

    public init() {}

    /// Advances by `elapsed × bpm / 60` when `playing`; any gap longer than
    /// 0.5 s (window hidden, resume) is not counted.
    @discardableResult
    public func advance(to date: Date, bpm: Double, playing: Bool) -> Double {
        if playing {
            if let last = lastDate {
                let dt = date.timeIntervalSince(last)
                if dt > 0, dt < 0.5 { beats += dt * bpm / 60 }
            }
            lastDate = date
        } else {
            lastDate = nil
        }
        return beats
    }

    public func reset() {
        beats = 0
        lastDate = nil
    }
}

// MARK: - Frame tables

enum DotMatrixAnimationTables {
    // 6 frames: ♪ bounces low→high (squash shadow shrinks), then ♫; sparkles twinkle at the peaks.
    static let bouncingNoteFrames: [[String]] = [
        [
            "................",
            "................",
            "................",
            "................",
            "........##......",
            "........#.#.....",
            "........#.......",
            "........#.......",
            "........#.......",
            "........#.......",
            "........#.......",
            "......###.......",
            ".....####.......",
            ".....####.......",
            "......##........",
            "....########....",
        ],
        [
            "................",
            "................",
            "..#.....##......",
            "........#.#.....",
            "........#.......",
            "........#.......",
            "........#.......",
            "........#.......",
            "........#.......",
            "......###.......",
            ".....####.......",
            ".....####.......",
            "......##........",
            "................",
            "................",
            ".....######.....",
        ],
        [
            "........##......",
            "........#.#.#...",
            "........#.......",
            "..#.....#.......",
            ".###....#.......",
            "..#.....#.......",
            "........#....#..",
            "......###...###.",
            ".....####....#..",
            ".....####.......",
            "......##........",
            "................",
            "................",
            "................",
            "................",
            "......####......",
        ],
        [
            "................",
            "................",
            "................",
            "................",
            "................",
            "......#######...",
            "......#######...",
            "......#.....#...",
            "......#.....#...",
            "......#.....#...",
            "......#.....#...",
            "......#.....#...",
            "...####..####...",
            "...####..####...",
            "....##....##....",
            "....########....",
        ],
        [
            "................",
            "................",
            "................",
            "......########..",
            "......#######...",
            "......#.....#...",
            "......#.....#...",
            "......#.....#...",
            "......#.....#...",
            "......#.....#...",
            "...####..####...",
            "...####..####...",
            "....##....##....",
            "................",
            "................",
            ".....######.....",
        ],
        [
            "................",
            "...#..#######...",
            "......#######.#.",
            "......#.....####",
            "......#.....#.#.",
            "......#.....#...",
            ".#....#.....#...",
            "###...#.....#...",
            ".#.####..####...",
            "...####..####...",
            "....##....##....",
            "................",
            "................",
            "................",
            "................",
            "......####......",
        ],
    ]

    // 4 frames: cassette body, two reels; the spoke turns 90° per frame.
    static let cassetteFrames: [[String]] = [
        [
            "................",
            "................",
            "################",
            "#..............#",
            "#..###....###..#",
            "#.#.#.#..#.#.#.#",
            "#.#.#.####.#.#.#",
            "#.#...#..#...#.#",
            "#..###....###..#",
            "#..............#",
            "#...########...#",
            "#...#.#..#.#...#",
            "#..............#",
            "################",
            "................",
            "................",
        ],
        [
            "................",
            "................",
            "################",
            "#..............#",
            "#..###....###..#",
            "#.#...#..#...#.#",
            "#.#.######.###.#",
            "#.#...#..#...#.#",
            "#..###....###..#",
            "#..............#",
            "#...########...#",
            "#...#.#..#.#...#",
            "#..............#",
            "################",
            "................",
            "................",
        ],
        [
            "................",
            "................",
            "################",
            "#..............#",
            "#..###....###..#",
            "#.#...#..#...#.#",
            "#.#.#.####.#.#.#",
            "#.#.#.#..#.#.#.#",
            "#..###....###..#",
            "#..............#",
            "#...########...#",
            "#...#.#..#.#...#",
            "#..............#",
            "################",
            "................",
            "................",
        ],
        [
            "................",
            "................",
            "################",
            "#..............#",
            "#..###....###..#",
            "#.#...#..#...#.#",
            "#.###.######.#.#",
            "#.#...#..#...#.#",
            "#..###....###..#",
            "#..............#",
            "#...########...#",
            "#...#.#..#.#...#",
            "#..............#",
            "################",
            "................",
            "................",
        ],
    ]

    // 4 frames = 4 expansion levels (0 = rest … 3 = full thump), chosen by the real bass energy.
    static let pulseSpeakerFrames: [[String]] = [
        [
            "................",
            "................",
            "................",
            "................",
            ".....######.....",
            "....##....##....",
            "....#......#....",
            "....#..##..#....",
            "....#..##..#....",
            "....#......#....",
            "....##....##....",
            ".....######.....",
            "................",
            "................",
            "................",
            "................",
        ],
        [
            "................",
            "................",
            ".....######.....",
            "....##....##....",
            "...#.######.#...",
            "..####....####..",
            "..#.#......#.#..",
            "..#.#..##..#.#..",
            "..#.#..##..#.#..",
            "..#.#......#.#..",
            "..####....####..",
            "...#.######.#...",
            "....##....##....",
            ".....######.....",
            "................",
            "................",
        ],
        [
            ".....######.....",
            "...###....###...",
            "..##.######.##..",
            ".##.##....##.##.",
            ".#.#.######.#.#.",
            "######....######",
            "#.#.#.####.#.#.#",
            "#.#.#.####.#.#.#",
            "#.#.#.####.#.#.#",
            "#.#.#.####.#.#.#",
            "######....######",
            ".#.#.######.#.#.",
            ".##.##....##.##.",
            "..##.######.##..",
            "...###....###...",
            ".....######.....",
        ],
        [
            ".....######.....",
            "...###....###...",
            "..##.######.##..",
            ".##.##....##.##.",
            ".#.#.######.#.#.",
            "######.##.######",
            "#.#.#.####.#.#.#",
            "#.#.########.#.#",
            "#.#.########.#.#",
            "#.#.#.####.#.#.#",
            "######.##.######",
            ".#.#.######.#.#.",
            ".##.##....##.##.",
            "..##.######.##..",
            "...###....###...",
            ".....######.....",
        ],
    ]

    // 6 frames: a 4-key mini piano; the pressed key moves while two notes float up.
    static let miniPianoFrames: [[String]] = [
        [
            "............##..",
            "............#...",
            "............#...",
            ".....##....##...",
            ".....#.....##...",
            ".....#..........",
            "....##..........",
            "....##..........",
            "................",
            "################",
            "#####.###.###..#",
            "#####.###.###..#",
            "#####.###.###..#",
            "####...#...#...#",
            "####...#...#...#",
            "################",
        ],
        [
            "................",
            "................",
            ".....##.........",
            ".....#..........",
            ".....#..........",
            "....##..........",
            "....##..........",
            "................",
            "................",
            "################",
            "#.###.#######..#",
            "#.###.#######..#",
            "#.###.#######..#",
            "#..#...#####...#",
            "#..#...#####...#",
            "################",
        ],
        [
            "................",
            ".....##.........",
            ".....#..........",
            ".....#..........",
            "....##..........",
            "....##..........",
            "................",
            "................",
            "................",
            "################",
            "#.#######.###..#",
            "#.#######.###..#",
            "#.#######.###..#",
            "#..#####...#...#",
            "#..#####...#...#",
            "################",
        ],
        [
            ".....##.........",
            ".....#..........",
            ".....#..........",
            "....##......##..",
            "....##......#...",
            "............#...",
            "...........##...",
            "...........##...",
            "................",
            "################",
            "#.###.###.######",
            "#.###.###.######",
            "#.###.###.######",
            "#..#...#...#####",
            "#..#...#...#####",
            "################",
        ],
        [
            "................",
            "................",
            "............##..",
            "............#...",
            "............#...",
            "...........##...",
            "...........##...",
            "................",
            "................",
            "################",
            "#.###.#######..#",
            "#.###.#######..#",
            "#.###.#######..#",
            "#..#...#####...#",
            "#..#...#####...#",
            "################",
        ],
        [
            "................",
            "............##..",
            "............#...",
            "............#...",
            "...........##...",
            "...........##...",
            "................",
            "................",
            "................",
            "################",
            "#.#######.###..#",
            "#.#######.###..#",
            "#.#######.###..#",
            "#..#####...#...#",
            "#..#####...#...#",
            "################",
        ],
    ]

    // 6 frames: scrolling sine wave (period 12, 2 px per frame → seamless loop) + twinkling stars.
    static let retroWaveFrames: [[String]] = [
        [
            "..#.............",
            ".###............",
            "..#.............",
            ".....#..........",
            "........###.....",
            ".......#####....",
            ".......#...#....",
            "#.....#.....#...",
            "#.....#.....#...",
            ".#...#.......#..",
            ".#####.......###",
            "..###.........##",
            "................",
            "............#...",
            "...........###..",
            "............#...",
        ],
        [
            "................",
            "................",
            ".............#..",
            "................",
            "......###.......",
            ".....#####......",
            ".....#...#......",
            "....#.....#.....",
            "....#.....#.....",
            "...#.......#...#",
            "####.......#####",
            "###.........###.",
            "................",
            "................",
            ".......#........",
            "......###.......",
        ],
        [
            ".........#......",
            "................",
            "................",
            "................",
            "....###.........",
            "...#####.......#",
            "...#...#.......#",
            "..#.....#.....#.",
            "..#.....#.....#.",
            ".#.......#...#..",
            "##.......#####..",
            "#.........###...",
            "..............#.",
            ".#..............",
            "###.............",
            ".#..............",
        ],
        [
            "................",
            "..#.............",
            ".....#..........",
            "....###.........",
            "..####........##",
            ".#####.......###",
            ".#...#.......#..",
            "#.....#.....#...",
            "#.....#.....#...",
            ".......#...#....",
            ".......#####....",
            "........###.....",
            "................",
            "................",
            "............#...",
            "................",
        ],
        [
            "................",
            ".............#..",
            "............###.",
            ".............#..",
            "###.........###.",
            "####.......#####",
            "...#.......#...#",
            "....#.....#.....",
            "....#.....#.....",
            ".....#...#......",
            ".....#####......",
            "......###.......",
            "................",
            "................",
            "................",
            ".......#........",
        ],
        [
            "........###.....",
            ".........#......",
            "................",
            "................",
            "#.........###...",
            "##.......#####..",
            ".#.......#...#..",
            "..#.....#.....#.",
            "..#.....#.....#.",
            "...#...#.......#",
            "...#####.......#",
            "....###.......#.",
            ".............###",
            "..............#.",
            ".#..............",
            "................",
        ],
    ]
}
