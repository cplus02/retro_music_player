// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import MidiEngineKit
import SwiftUI

extension DesignTokens {
    enum Score {
        static let nameWidth: CGFloat = 120, groupWidth: CGFloat = 84, clefWidth: CGFloat = 36
        static let controls: CGFloat = 132, meterWidth: CGFloat = 48, button: CGFloat = 22
        static let row: CGFloat = 48, compactRow: CGFloat = 36, portHeight: CGFloat = 24
        static let staffGap: CGFloat = 4, head: CGFloat = 7, activeScale: CGFloat = 1.25
        static let meterRange = 60.0
        static let cursor = 0.4, pointsPerSecond = 92.0, hold = 5.0
        static let past = 0.35, future = 0.7, quiet = 0.3, staffInk = 0.28
        static let compactLimit = 24, denseLimit = 40, radius = 2
        static let start = nameWidth + groupWidth + clefWidth
        /// Voice lamp: fixed 14pt slot at the left edge of the label, 7pt dot centred in it,
        /// so the lamp never moves with the instrument-name length.
        static let voiceLampSize: CGFloat = 7, voiceLampSlotWidth: CGFloat = 14
        /// Active-lamp blue: fixed (not the personalised system accent) so it reads the same everywhere.
        static let voiceLampActive = Color(red: 0.12, green: 0.56, blue: 1.0)
    }
}

// EngineKit currently commits one backend per song. The score uses a numeric
// backend slot, telemetry uses BackendID. Join by the routed port/channel.
struct StaffID: Hashable {
    let port: UInt8
    let channel: UInt8
    var packed: UInt16 { UInt16(port) << 8 | UInt16(channel) }
    var label: String { String(format: "Ch %02d · P%d", Int(channel) + 1, Int(port) + 1) }
}

struct ScoreLayoutModel {
    typealias S = DesignTokens.Score
    struct Row: Identifiable {
        let id: StaffID
        let key: DestinationKey?
        let part: ScorePart?
        let family: GMFamily
        let clef: ScoreClef
        var y: CGFloat = 0
        var portHeading = false
        var groupHeight: CGFloat = 0
        var groupName: String {
            switch family {
            case .woodwind: L10n.tr("ScoreLayoutModel.woodwind")
            case .brass: L10n.tr("ScoreLayoutModel.brass")
            case .percussion: L10n.tr("ScoreLayoutModel.percussion")
            case .keyboard: L10n.tr("ScoreLayoutModel.keyboard")
            case .guitarBass: L10n.tr("ScoreLayoutModel.guitarBass")
            case .synth: L10n.tr("ScoreLayoutModel.synth")
            case .strings: L10n.tr("ScoreLayoutModel.strings")
            case .other: L10n.tr("ScoreLayoutModel.other")
            }
        }
    }
    let segment: ScoreTimelineSnapshot.Segment?
    private(set) var rows: [Row] = []
    private(set) var lookup: [StaffID: Int] = [:]
    private(set) var height: CGFloat = 0
    // The sequencer buckets by onset, not by every measure a note sustains through.
    private var tailBounds: [(end: Double, through: Double)] = []
    var compact: Bool { rows.count > S.compactLimit }
    var dense: Bool { rows.count > S.denseLimit }
    var rowHeight: CGFloat { compact ? S.compactRow : S.row }

    static func partsByStaff(
        _ segment: ScoreTimelineSnapshot.Segment?, showEmpty: Bool
    ) -> [StaffID: ScorePart] {
        guard let segment else { return [:] }
        var parts = [StaffID: ScorePart](minimumCapacity: segment.timeline.parts.count)
        for part in segment.timeline.parts where showEmpty || part.noteCount > 0 {
            parts[StaffID(port: part.destPort, channel: part.destChannel)] = part
        }
        return parts
    }

    init(
        segment: ScoreTimelineSnapshot.Segment? = nil,
        channels: [DestinationKey: ChannelTelemetrySnapshot] = [:], showEmpty: Bool = false
    ) {
        self.segment = segment
        guard let segment else { return }
        let origin = segment.measures.first?.seconds ?? 0
        var through = origin
        tailBounds = segment.timeline.notesByMeasure.map { notes in
            let end = origin + notes.reduce(0.0) { max($0, $1.endSeconds) }
            through = max(through, end)
            return (end, through)
        }
        let parts = Self.partsByStaff(segment, showEmpty: showEmpty)
        var keys = [StaffID: DestinationKey]()
        for key in channels.keys where channels[key]?.sourceChannels.isEmpty == false {
            keys[StaffID(port: key.destPort, channel: key.destChannel)] = key
        }
        let ports = Set(keys.keys.map(\.port) + parts.keys.map(\.port))
        var ids = Set(parts.keys)
        if showEmpty {
            for port in ports {
                for ch: UInt8 in 0..<16 { ids.insert(StaffID(port: port, channel: ch)) }
            }
        }
        rows = ids.map { id in
            let p = parts[id]
            let key = keys[id]
            let live = key.flatMap { channels[$0] }
            let drum = p?.isDrum ?? live?.isDrum ?? (id.channel == 9)
            // ActiveNoteTracker selects clef from the mean pitch of all notes, not the extrema.
            return Row(
                id: id, key: key, part: p,
                family: drum
                    ? .percussion
                    : p?.family ?? live.map { GMFamily.of(program: $0.program) } ?? .other,
                clef: drum ? .percussion : p?.clef ?? .treble)
        }.sorted {
            ($0.id.port, $0.family.sortOrder, $0.id.channel) < (
                $1.id.port, $1.family.sortOrder, $1.id.channel
            )
        }
        let step = rowHeight
        var group = 0
        for i in rows.indices {
            let newPort = i == 0 || rows[i - 1].id.port != rows[i].id.port
            if newPort && ports.count > 1 {
                rows[i].portHeading = true
                height += S.portHeight
            }
            if newPort || rows[i - 1].family != rows[i].family { group = i }
            rows[group].groupHeight += step
            rows[i].y = height + step / 2
            lookup[rows[i].id] = i
            height += step
        }
    }

    /// The prefix maximum locates sustained tails on seeks without rescanning notes.
    func noteMeasures(in visible: Range<Int>) -> some Sequence<Int> {
        let first = visible.lowerBound
        let start = segment.flatMap { $0.measures.indices.contains(first) ? $0.measures[first].seconds : nil } ?? .infinity
        var lo = 0, hi = first
        while lo < hi {
            let mid = (lo + hi) / 2
            if tailBounds[mid].through > start { hi = mid } else { lo = mid + 1 }
        }
        return (lo..<visible.upperBound).lazy.filter { $0 >= first || tailBounds[$0].end > start }
    }

    func measure(at seconds: Double) -> Int {
        guard let bounds = segment?.measures else { return 0 }
        var lo = 0
        var hi = bounds.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if bounds[mid].seconds <= seconds { lo = mid + 1 } else { hi = mid }
        }
        return max(0, min(lo - 1, bounds.count - 2))
    }

    // MARK: - Wave B refinement pure helpers (unit-tested, no SwiftUI)

    /// GM drum standard notation: staff position (middle line = 0, +up) + head shape.
    /// Coordinates: display y = rowY - pos * staffGap / 2 (positive = up).
    enum DrumHead: String, Sendable, Equatable {
        case filled, x, xCircle, diamond, triangle, dot
    }

    /// Staff position + head for a GM drum key. Non-listed keys map to `0 / .dot`.
    static func drumNotation(pitch: UInt8) -> (position: Int, head: DrumHead) {
        switch pitch {
        case 35, 36: return (-3, .filled)
        case 37: return (1, .x)
        case 38, 40: return (1, .filled)
        case 41, 43: return (-1, .filled)
        case 44: return (-5, .x)
        case 42: return (5, .x)
        case 46: return (5, .xCircle)
        case 45, 47: return (2, .filled)
        case 48, 50: return (3, .filled)
        case 51, 59: return (4, .x)
        case 53: return (4, .diamond)
        case 49, 52, 55, 57: return (6, .x)
        case 56: return (3, .triangle)
        case 54: return (5, .triangle)
        default: return (0, .dot)
        }
    }

    /// Octave transposition (in octaves) applied to a whole row for display.
    /// Treble avg > 84 (C6) drops 1 octave (`8va`), > 96 (C7) drops 2 (`15ma`);
    /// bass avg < 36 (C2) rises 1 octave (`8vb`). Drums never transpose.
    static func octaveShift(
        lowPitch: UInt8, highPitch: UInt8, clef: ScoreClef, isDrum: Bool
    ) -> Int {
        if isDrum || clef == .percussion { return 0 }
        let avg = (Int(lowPitch) + Int(highPitch)) / 2
        if clef == .bass {
            return avg < 36 ? 1 : 0
        }
        if avg > 96 { return -2 }
        if avg > 84 { return -1 }
        return 0
    }

    /// Engraved octave mark for a row (`8va` / `15ma` / `8vb`), if any.
    static func octaveMark(
        lowPitch: UInt8, highPitch: UInt8, clef: ScoreClef, isDrum: Bool
    ) -> String? {
        switch octaveShift(lowPitch: lowPitch, highPitch: highPitch, clef: clef, isDrum: isDrum) {
        case -2: return "15ma"
        case -1: return "8va"
        case 1: return "8vb"
        default: return nil
        }
    }

    /// Whether a pitched note needs a sharp sign (black keys, drums excluded).
    static func needsSharp(pitch: UInt8, isDrum: Bool) -> Bool {
        if isDrum { return false }
        return [1, 3, 6, 8, 10].contains(pitch % 12)
    }

    /// Whether the sharp is actually drawn (compact rows or <= 50% zoom hide it;
    /// the head then carries a white dot instead to avoid overlap).
    static func showsSharp(pitch: UInt8, isDrum: Bool, compact: Bool, zoom: CGFloat) -> Bool {
        needsSharp(pitch: pitch, isDrum: isDrum) && !compact && zoom > 0.5
    }

    /// Zoom-aware visible measure range. `zoom` defaults to 1.0 so existing
    /// callers keep working; density is `S.pointsPerSecond * zoom`.
    func visible(center: Double, width: CGFloat, zoom: CGFloat = 1.0, lead: Double = 0) -> Range<Int> {
        guard let segment else { return 0..<0 }
        let density = max(1, S.pointsPerSecond * max(0.25, zoom))
        let span = width / density
        let count = min(segment.timeline.notesByMeasure.count, max(0, segment.measures.count - 1))
        let start = min(count, measure(at: center - span * S.cursor))
        return start..<max(start, min(count, measure(at: center + span * (1 - S.cursor) + lead) + 1))
    }

    /// Song seconds for a tick by interpolating measure boundaries.
    static func seconds(atTick tick: UInt32, measures: [MeasureBoundary]) -> Double {
        guard measures.count >= 2 else { return measures.first?.seconds ?? 0 }
        if tick <= measures[0].tick { return measures[0].seconds }
        for i in 1..<measures.count {
            if tick <= measures[i].tick {
                let t0 = measures[i - 1].tick
                let t1 = measures[i].tick
                let s0 = measures[i - 1].seconds
                let s1 = measures[i].seconds
                guard t1 > t0 else { return s1 }
                let f = Double(tick - t0) / Double(t1 - t0)
                return s0 + f * (s1 - s0)
            }
        }
        return measures.last?.seconds ?? 0
    }

    /// Loop tick-range converted to song seconds for the ruler overlay.
    static func loopSeconds(
        _ range: LoopRange, measures: [MeasureBoundary]
    ) -> ClosedRange<Double>? {
        guard range.enabled, range.endTick > range.startTick else { return nil }
        let lo = seconds(atTick: range.startTick, measures: measures)
        let hi = seconds(atTick: range.endTick, measures: measures)
        guard hi > lo else { return nil }
        return lo...hi
    }

    /// Low-saturation family colors (sRGB hex) for brackets + channel bars.
    /// The staff face itself stays monochrome.
    static func familyHex(_ family: GMFamily) -> Int {
        switch family {
        case .woodwind: return 0x7FA3B8
        case .brass: return 0xC2A06B
        case .percussion: return 0xA08FA8
        case .keyboard: return 0x8DB49A
        case .guitarBass: return 0xC08E7E
        case .synth: return 0x8E9CC0
        case .strings: return 0xA9B183
        case .other: return 0x9AA0A6
        }
    }

    func drawMeasure(_ index: Int, around current: Int) -> Bool {
        !dense || abs(index - current) <= S.radius
    }
}
