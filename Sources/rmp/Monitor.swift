// SPDX-License-Identifier: GPL-3.0-or-later
// Monitor panes + LCD. Draw-only: all state arrives via Session fields
// (status / channels / spectrum / notes) populated by the main loop;
// the only interaction hook is channelAt for mouse clicks.
import Foundation

// MARK: - Shared layout helpers

private struct MonLayout {
    var headerH = 0
    var labelW = 0
    var meterW = 0
    var laneH = 1
    var visible = 1
    var offset = 0
    var plotX = 0
    var plotY = 0
    var plotW = 0
}

private struct MonNote {
    var lane: Int
    var pitch: Int
    var start: Double
    var end: Double
}

// 5x7 dot-matrix glyphs: 7 rows of 5-bit patterns, bit 4 = leftmost.
private let monGlyphs: [Character: [UInt8]] = [
    "A": [0x0E, 0x11, 0x11, 0x1F, 0x11, 0x11, 0x11],
    "B": [0x1E, 0x11, 0x11, 0x1E, 0x11, 0x11, 0x1E],
    "C": [0x0E, 0x11, 0x10, 0x10, 0x10, 0x11, 0x0E],
    "D": [0x1E, 0x11, 0x11, 0x11, 0x11, 0x11, 0x1E],
    "E": [0x1F, 0x10, 0x10, 0x1E, 0x10, 0x10, 0x1F],
    "F": [0x1F, 0x10, 0x10, 0x1E, 0x10, 0x10, 0x10],
    "G": [0x0E, 0x11, 0x10, 0x17, 0x11, 0x11, 0x0F],
    "H": [0x11, 0x11, 0x1F, 0x11, 0x11, 0x11, 0x11],
    "I": [0x0E, 0x04, 0x04, 0x04, 0x04, 0x04, 0x0E],
    "J": [0x07, 0x02, 0x02, 0x02, 0x02, 0x12, 0x0C],
    "K": [0x11, 0x12, 0x14, 0x18, 0x14, 0x12, 0x11],
    "L": [0x10, 0x10, 0x10, 0x10, 0x10, 0x10, 0x1F],
    "M": [0x11, 0x1B, 0x15, 0x15, 0x11, 0x11, 0x11],
    "N": [0x11, 0x19, 0x15, 0x13, 0x11, 0x11, 0x11],
    "O": [0x0E, 0x11, 0x11, 0x11, 0x11, 0x11, 0x0E],
    "P": [0x1E, 0x11, 0x11, 0x1E, 0x10, 0x10, 0x10],
    "Q": [0x0E, 0x11, 0x11, 0x11, 0x15, 0x12, 0x0D],
    "R": [0x1E, 0x11, 0x11, 0x1E, 0x14, 0x12, 0x11],
    "S": [0x0F, 0x10, 0x10, 0x0E, 0x01, 0x01, 0x1E],
    "T": [0x1F, 0x04, 0x04, 0x04, 0x04, 0x04, 0x04],
    "U": [0x11, 0x11, 0x11, 0x11, 0x11, 0x11, 0x0E],
    "V": [0x11, 0x11, 0x11, 0x11, 0x11, 0x0A, 0x04],
    "W": [0x11, 0x11, 0x11, 0x15, 0x15, 0x1B, 0x11],
    "X": [0x11, 0x0A, 0x04, 0x04, 0x04, 0x0A, 0x11],
    "Y": [0x11, 0x11, 0x0A, 0x04, 0x04, 0x04, 0x04],
    "Z": [0x1F, 0x01, 0x02, 0x04, 0x08, 0x10, 0x1F],
    "0": [0x0E, 0x11, 0x13, 0x15, 0x19, 0x11, 0x0E],
    "1": [0x04, 0x0C, 0x04, 0x04, 0x04, 0x04, 0x0E],
    "2": [0x0E, 0x11, 0x01, 0x06, 0x08, 0x10, 0x1F],
    "3": [0x1F, 0x02, 0x04, 0x02, 0x01, 0x11, 0x0E],
    "4": [0x02, 0x06, 0x0A, 0x12, 0x1F, 0x02, 0x02],
    "5": [0x1F, 0x10, 0x1E, 0x01, 0x01, 0x11, 0x0E],
    "6": [0x06, 0x08, 0x10, 0x1E, 0x11, 0x11, 0x0E],
    "7": [0x1F, 0x01, 0x02, 0x04, 0x08, 0x08, 0x08],
    "8": [0x0E, 0x11, 0x11, 0x0E, 0x11, 0x11, 0x0E],
    "9": [0x0E, 0x11, 0x11, 0x0F, 0x01, 0x02, 0x0C],
    " ": [0, 0, 0, 0, 0, 0, 0], "-": [0, 0, 0, 0x1F, 0, 0, 0],
    ".": [0, 0, 0, 0, 0, 0, 0x04], ":": [0, 0x04, 0, 0, 0, 0x04, 0],
    "/": [0x01, 0x02, 0x02, 0x04, 0x08, 0x08, 0x10], "_": [0, 0, 0, 0, 0, 0, 0x1F],
    "'": [0x04, 0x04, 0x08, 0, 0, 0, 0], "(": [0x02, 0x04, 0x08, 0x08, 0x08, 0x04, 0x02],
    ")": [0x08, 0x04, 0x02, 0x02, 0x02, 0x04, 0x08],
    "+": [0, 0x04, 0x04, 0x1F, 0x04, 0x04, 0],
]

extension Session {
    private var monNow: Double {
        let score = num(status, "scoreSeconds")
        return score > 0 ? score : num(status, "positionSeconds")
    }

    private func monClamp01(_ v: Double) -> Double { min(1, max(0, v)) }

    /// Horizontal bar with 1/8-cell resolution.
    private func monFracBar(_ level: Double, _ width: Int) -> String {
        guard width > 0 else { return "" }
        let eighths = Int((monClamp01(level) * Double(width) * 8).rounded())
        var s = ""
        for _ in 0..<eighths / 8 { s += "█" }
        let rem = eighths % 8
        if rem > 0, eighths / 8 < width {
            s += ["", "▏", "▎", "▍", "▌", "▋", "▊", "▉"][rem]
        }
        while s.count < width { s += " " }
        return s
    }

    // Match the GUI's -48…0 dB display range without changing the audio.
    private func monLevel(_ peak: Double) -> Double {
        peak > 0 ? monClamp01(1 + 20 * log10(peak) / 48) : 0
    }

    private func monLevelInk(_ v: Double) -> Ink {
        v > 0.85 ? .red : v > 0.65 ? .yellow : .green
    }

    private func monKey(_ row: Row) -> Int {
        let p = Int(num(row, "destPort"))
        let c = Int(num(row, "destChannel"))
        return (p > 0 ? p : Int(num(row, "port"))) * 256 + (c > 0 ? c : Int(num(row, "channel")))
    }

    /// Channel rows; when telemetry is absent, derive lanes from notes.
    private func monLanes() -> [Row] {
        if !channels.isEmpty { return channels }
        var seen: [String: Row] = [:]
        var order: [String] = []
        for n in notes {
            let k = "\(Int(num(n, "port")))x\(Int(num(n, "channel")))"
            if seen[k] == nil {
                seen[k] = [
                    "port": num(n, "port"), "channel": num(n, "channel"),
                    "presetName": "", "isDrum": false, "volume": 0.0, "pan": 64.0,
                    "peakL": 0.0, "peakR": 0.0, "muted": false, "soloed": false,
                    "program": 0.0,
                ]
                order.append(k)
            }
        }
        return order.map { seen[$0] ?? [:] }
    }

    private func monLabel(_ row: Row, _ index: Int) -> String {
        let p = Int(num(row, "port"))
        let c = Int(num(row, "channel"))
        return "P\(p > 0 ? p : 1)‧\(c > 0 ? c : index + 1)"
    }

    private func monColor(_ row: Row, _ index: Int) -> Ink {
        if flag(row, "isDrum") || Int(num(row, "channel")) == 10 { return .yellow }
        let palette: [Ink] = [.cyan, .magenta, .blue, .green, .accent, .yellow]
        let seed = Int(num(row, "port")) * 16 + Int(num(row, "channel")) + index
        return palette[((seed % palette.count) + palette.count) % palette.count]
    }

    private func monPanText(_ pan: Double) -> String {
        let p = Int(pan.rounded())
        if p < 60 { return "L\(64 - p)" }
        if p > 68 { return "R\(p - 64)" }
        return "C"
    }

    private func monPanBar(_ pan: Double, _ width: Int) -> String {
        guard width >= 3 else { return monPanText(pan) }
        var cells = [Character](repeating: "─", count: width)
        let pos = min(width - 1, max(0, Int((monClamp01(pan / 127) * Double(width - 1)).rounded())))
        cells[pos] = "●"
        if width >= 7 {
            cells[0] = "L"
            cells[width - 1] = "R"
        }
        return String(cells)
    }

    private func monNoteName(_ pitch: Int, drum: Bool) -> String {
        if drum {
            let table: [Int: String] = [
                35: "低鼓", 36: "大鼓", 38: "小鼓", 39: "拍手", 40: "小鼓*", 42: "閉鈸",
                44: "腳鈸", 45: "小鼓", 46: "開鈸", 47: "中嗵", 48: "高嗵", 49: "吊鈸",
                50: "高嗵", 51: "叮咚", 52: "中國鈸", 53: "鈴", 55: "碴鈸", 56: "牛鈴",
                57: "碎鈸", 59: "騎鈸", 60: "碎鈸*", 65: "高嗵*", 70: "沙鈴", 75: "骰鈴",
                76: "高音", 77: "木魚", 78: "音刮", 80: "啞音", 81: "開音", 82: "沙克",
                85: "卡巴沙", 92: "劃擦",
            ]
            return table[pitch] ?? "鼓"
        }
        let names = ["C", "C#", "D", "D#", "E", "F", "F#", "G", "G#", "A", "A#", "B"]
        let p = ((pitch % 12) + 12) % 12
        return "\(names[p])\(pitch / 12 - 1)"
    }

    private func monNotes(lanes: [Row]) -> [MonNote] {
        var indexByKey: [Int: Int] = [:]
        for (i, r) in lanes.enumerated() { indexByKey[monKey(r)] = i }
        var out: [MonNote] = []
        for n in notes {
            let k = monKey(n)
            guard let lane = indexByKey[k] else { continue }
            out.append(
                MonNote(
                    lane: lane, pitch: Int(num(n, "pitch").rounded()),
                    start: num(n, "start"), end: num(n, "end")))
        }
        return out
    }

    /// Center the selected lane in the visible window when it would scroll.
    private func monOffset(count: Int, visible: Int, selected: Int) -> Int {
        guard count > 0, visible > 0 else { return 0 }
        let maxOff = max(0, count - visible)
        let centered = min(max(0, selected) - visible / 2, maxOff)
        return min(max(0, centered), maxOff)
    }

    private func monRollLayout(_ box: Box, lanes: [Row]) -> MonLayout {
        var l = MonLayout()
        l.headerH = box.h >= 6 ? 1 : 0
        var labelW = box.w >= 100 ? 24 : box.w >= 70 ? 20 : box.w >= 48 ? 15 : box.w >= 32 ? 11 : 8
        let meterW = box.w >= 80 ? 11 : box.w >= 55 ? 8 : box.w >= 36 ? 4 : 0
        labelW = min(labelW, max(6, box.w - meterW - 6))
        l.labelW = labelW
        l.meterW = meterW
        l.plotX = box.x + labelW + (labelW > 0 ? 1 : 0)
        l.plotW = max(1, box.w - labelW - meterW - (labelW > 0 ? 1 : 0))
        l.plotY = box.y + l.headerH
        let avail = max(1, box.h - l.headerH)
        l.laneH = min(4, max(1, avail / max(1, min(lanes.count, 10))))
        l.visible = max(1, avail / l.laneH)
        l.offset = monOffset(count: lanes.count, visible: l.visible, selected: channelIndex)
        return l
    }

    private func monX(_ t: Double, _ lay: MonLayout, _ t0: Double) -> Int {
        let frac = (t - t0) / 8.0
        return lay.plotX + min(lay.plotW - 1, max(0, Int((frac * Double(lay.plotW)).rounded())))
    }

    /// Draw one lane's notes. Live notes take full blocks, recent trails
    /// fade through half blocks, future notes are hatched; pitch maps
    /// vertically inside the lane.
    private func monDrawLaneNotes(
        _ laneNotes: [MonNote], lay: MonLayout, laneIndex: Int, now: Double,
        color: Ink, selected: Bool, drum: Bool
    ) {
        let laneTop = lay.plotY + (laneIndex - lay.offset) * lay.laneH
        guard laneTop + lay.laneH <= lay.plotY + lay.visible * lay.laneH else { return }
        let t0 = now - 3
        var lo = 127
        var hi = 0
        for n in laneNotes where n.end >= t0 && n.start <= now + 5 {
            lo = min(lo, n.pitch)
            hi = max(hi, n.pitch)
        }
        if lo > hi {
            lo = 60
            hi = 72
        }
        if hi - lo < 11 {
            let mid = (lo + hi) / 2
            lo = mid - 6
            hi = mid + 6
        }
        func subRow(_ pitch: Int) -> Int {
            guard lay.laneH > 1 else { return 0 }
            let f = Double(pitch - lo) / Double(max(1, hi - lo))
            return max(0, min(lay.laneH - 1, Int(((1 - f) * Double(lay.laneH - 1)).rounded())))
        }
        // Faint center line for silent lanes.
        if laneNotes.isEmpty {
            let y = laneTop + lay.laneH / 2
            put(lay.plotX, y, String(repeating: "·", count: lay.plotW), .muted, width: lay.plotW)
            return
        }
        for n in laneNotes {
            guard n.end >= t0, n.start <= now + 5 else { continue }
            let x0 = monX(n.start, lay, t0)
            let x1 = max(x0, monX(n.end, lay, t0) - (n.end > n.start ? 1 : 0))
            let y = laneTop + subRow(n.pitch)
            let live = n.start <= now && n.end >= now
            let recent = !live && n.end < now && now - n.end < 0.6
            let wdt = x1 - x0 + 1
            let glyph = live ? "█" : recent ? "▒" : n.end < now ? "░" : "━"
            put(
                x0, y, String(repeating: glyph, count: wdt), color, width: wdt,
                bold: live && selected)
            if live, wdt >= 4 {
                put(x0, y, monNoteName(n.pitch, drum: drum), color, width: wdt, bold: true)
            }
        }
    }

    private func monDrawGrid(_ lay: MonLayout, now: Double, box: Box) {
        let t0 = now - 3
        // Measure / beat grid from BPM + meter when available.
        let bpm = num(status, "bpm")
        var beatsPerBar = 4
        let meter = str(status, "meter")
        if let head = meter.split(separator: "/").first, let v = Int(head), (1...12).contains(v) {
            beatsPerBar = v
        }
        let beatDur = bpm > 0 ? 60.0 / bpm : 1.0
        let beatSpacing = beatDur / 8.0 * Double(lay.plotW)
        let drawBeats = beatSpacing >= 2
        var beatIdx = Int((t0 / beatDur).rounded(.up))
        while true {
            let t = Double(beatIdx) * beatDur
            if t > now + 5 { break }
            let x = monX(t, lay, t0)
            let isBar = ((beatIdx % beatsPerBar) + beatsPerBar) % beatsPerBar == 0
            let isSecond = abs(t - t.rounded()) < 0.001 && beatDur != 1
            if isBar || isSecond || drawBeats {
                let ink: Ink = isBar ? .normal : .muted
                let ch = isBar ? "│" : "┆"
                for y in lay.plotY..<lay.plotY + lay.visible * lay.laneH {
                    put(x, y, ch, ink, width: 1)
                }
            }
            beatIdx += 1
            if beatIdx > 100_000 { break }
        }
        // Header: second offsets, NOW marker.
        if lay.headerH == 1 {
            let hy = box.y
            if lay.plotW >= 24 {
                for off in -3...5 {
                    let label = off == 0 ? "NOW" : off > 0 ? "+\(off)" : "\(off)"
                    let x = monX(now + Double(off), lay, t0)
                    put(
                        max(
                            lay.plotX,
                            min(x - label.count / 2, lay.plotX + lay.plotW - label.count - 1)), hy,
                        label, off == 0 ? .accent : .muted,
                        width: 4, bold: off == 0)
                }
            } else {
                let x = monX(now, lay, t0)
                put(max(lay.plotX, x - 1), hy, "▼", .accent, width: 3, bold: true)
            }
            if lay.labelW >= 8 {
                put(box.x, hy, "樂器", .muted, width: lay.labelW)
            }
            if lay.meterW >= 4 {
                put(
                    box.x + box.w - lay.meterW, hy, lay.meterW >= 8 ? "L R  M S" : "MS", .muted,
                    width: lay.meterW)
            }
        }
    }

    private func monDrawPlayhead(_ lay: MonLayout, now: Double) {
        let x = monX(now, lay, now - 3)
        for y in lay.plotY..<lay.plotY + lay.visible * lay.laneH {
            put(x, y, "│", .accent, width: 1, bold: true)
        }
    }

    // MARK: - Piano roll

    private func monDrawRoll(_ box: Box) {
        let lanes = monLanes()
        if lanes.isEmpty {
            put(box.x, box.y, "尚無通道資料 — 請先載入歌曲", .muted, width: box.w)
            return
        }
        let lay = monRollLayout(box, lanes: lanes)
        let now = monNow
        monDrawGrid(lay, now: now, box: box)
        let allNotes = Dictionary(grouping: monNotes(lanes: lanes), by: \.lane)
        let anySolo = lanes.contains { flag($0, "soloed") }
        // Boundary between gutter and plot.
        if lay.labelW > 0 {
            for y in lay.plotY..<lay.plotY + lay.visible * lay.laneH {
                put(box.x + lay.labelW, y, "│", .muted, width: 1)
            }
        }
        for vi in 0..<lay.visible {
            let idx = lay.offset + vi
            guard idx < lanes.count else { break }
            let row = lanes[idx]
            let selected = idx == channelIndex
            let laneTop = lay.plotY + vi * lay.laneH
            let drum = flag(row, "isDrum") || Int(num(row, "channel")) == 10
            let color = monColor(row, idx)
            let laneNotes = allNotes[idx] ?? []
            monDrawLaneNotes(
                laneNotes, lay: lay, laneIndex: idx, now: now, color: color, selected: selected,
                drum: drum)
            // Gutter: instrument name, centered in the lane.
            let active = laneNotes.contains { $0.start <= now && $0.end >= now }
            var name = str(row, "presetName")
            if name.isEmpty { name = drum ? "鼓組" : "—" }
            let gtext = active ? "\(monLabel(row, idx)) \(name) ●" : "\(monLabel(row, idx)) \(name)"
            let gy = laneTop + lay.laneH / 2
            let dimmed = flag(row, "muted") || (anySolo && !flag(row, "soloed"))
            if selected {
                put(
                    box.x, gy, String(repeating: " ", count: lay.labelW), .accent,
                    width: lay.labelW, inverse: true)
                put(box.x, gy, gtext, .accent, width: lay.labelW, bold: true, inverse: true)
            } else {
                put(box.x, gy, gtext, dimmed ? .muted : color, width: lay.labelW, bold: drum)
            }
            // L/R meter + M/S flags on the right.
            if lay.meterW >= 4 {
                let mx = box.x + box.w - lay.meterW
                let by = laneTop + lay.laneH / 2
                let lv = monLevel(num(row, "peakL"))
                let rv = monLevel(num(row, "peakR"))
                func flagCell(_ col: Int, _ on: Bool, _ ch: String, _ ink: Ink) {
                    put(
                        mx + col, by, on ? ch : "·", on ? ink : .muted, width: 1, bold: on,
                        inverse: on)
                }
                if lay.meterW >= 11 {
                    put(mx, by, "L", .muted, width: 1)
                    put(mx + 1, by, monFracBar(lv, 3), monLevelInk(lv), width: 3)
                    put(mx + 4, by, "R", .muted, width: 1)
                    put(mx + 5, by, monFracBar(rv, 3), monLevelInk(rv), width: 3)
                    flagCell(8, flag(row, "muted"), "M", .red)
                    flagCell(9, flag(row, "soloed"), "S", .yellow)
                } else if lay.meterW >= 8 {
                    put(mx, by, "L", .muted, width: 1)
                    put(mx + 1, by, monFracBar(lv, 2), monLevelInk(lv), width: 2)
                    put(mx + 3, by, "R", .muted, width: 1)
                    put(mx + 4, by, monFracBar(rv, 2), monLevelInk(rv), width: 2)
                    flagCell(6, flag(row, "muted"), "M", .red)
                    flagCell(7, flag(row, "soloed"), "S", .yellow)
                } else {
                    let both = monClamp01(max(lv, rv))
                    put(mx, by, monFracBar(both, 2), monLevelInk(both), width: 2)
                    flagCell(2, flag(row, "muted"), "M", .red)
                    flagCell(3, flag(row, "soloed"), "S", .yellow)
                }
            }
        }
        monDrawPlayhead(lay, now: now)
    }

    // MARK: - Mixer

    private func monMixerGeom(_ box: Box, count: Int) -> (
        stripW: Int, cols: Int, offset: Int, labelRows: Int, bottomRows: Int, meterH: Int
    ) {
        let stripW = min(12, max(box.w >= 64 ? 8 : 6, box.w / max(1, count)))
        let cols = max(1, box.w / max(1, stripW))
        let offset = monOffset(count: count, visible: cols, selected: channelIndex)
        var labelRows = box.h >= 11 ? 2 : 1
        var bottomRows = box.h >= 15 ? 4 : box.h >= 9 ? 3 : 2
        var meterH = box.h - labelRows - bottomRows
        if meterH < 3 {
            labelRows = 1
            bottomRows = 2
            meterH = max(1, box.h - labelRows - bottomRows)
        }
        return (stripW, cols, offset, labelRows, bottomRows, meterH)
    }

    private func monDrawMixer(_ box: Box) {
        let lanes = monLanes()
        if lanes.isEmpty {
            put(box.x, box.y, "尚無通道資料 — 請先載入歌曲", .muted, width: box.w)
            return
        }
        let g = monMixerGeom(box, count: lanes.count)
        let anySolo = lanes.contains { flag($0, "soloed") }
        let meterTop = box.y + g.labelRows
        let bottomTop = meterTop + g.meterH
        for vi in 0..<g.cols {
            let idx = g.offset + vi
            guard idx < lanes.count else { break }
            let row = lanes[idx]
            let sx = box.x + vi * g.stripW
            let selected = idx == channelIndex
            let color = monColor(row, idx)
            let dimmed = flag(row, "muted") || (anySolo && !flag(row, "soloed"))
            // Header: channel label (preset name below when there is room).
            let label = monLabel(row, idx)
            let lx = sx + max(0, (g.stripW - label.count) / 2)
            if selected {
                put(
                    sx, box.y, String(repeating: " ", count: g.stripW), .accent, width: g.stripW,
                    inverse: true)
                put(
                    lx, box.y, label, .accent, width: g.stripW - (lx - sx), bold: true,
                    inverse: true)
            } else {
                put(
                    lx, box.y, label, dimmed ? .muted : color, width: g.stripW - (lx - sx),
                    bold: true)
            }
            if g.labelRows == 2 {
                var preset = str(row, "presetName")
                if preset.isEmpty { preset = flag(row, "isDrum") ? "鼓組" : "—" }
                let px = sx + max(0, (g.stripW - min(preset.count, g.stripW)) / 2)
                put(px, box.y + 1, preset, dimmed ? .muted : .normal, width: g.stripW - (px - sx))
            }
            // Vertical segmented stereo meter: L column + R column.
            let left = sx + max(1, (g.stripW - 3) / 2)
            for (side, key) in [(left, "peakL"), (left + 2, "peakR")] {
                let level = monLevel(num(row, key))
                for seg in 0..<g.meterH {
                    let y = meterTop + g.meterH - 1 - seg
                    let frac = (Double(seg) + 0.5) / Double(g.meterH)
                    if level >= frac {
                        let ink: Ink = frac > 0.85 ? .red : frac > 0.65 ? .yellow : .green
                        put(side, y, "█", dimmed ? .muted : ink, width: 1)
                    } else {
                        put(side, y, "·", .muted, width: 1)
                    }
                }
            }
            // Bottom: M/S flags, pan position, volume.
            let inkM: Ink = dimmed && !flag(row, "muted") ? .muted : .red
            if g.stripW >= 8 {
                put(
                    sx + 1, bottomTop, " M ", inkM, width: 3, bold: flag(row, "muted"),
                    inverse: flag(row, "muted"))
                put(
                    sx + g.stripW - 4, bottomTop, " S ", flag(row, "soloed") ? .yellow : .muted,
                    width: 3, bold: flag(row, "soloed"), inverse: flag(row, "soloed"))
            } else {
                put(
                    sx + 1, bottomTop, "M", inkM, width: 1, bold: flag(row, "muted"),
                    inverse: flag(row, "muted"))
                put(
                    sx + g.stripW - 2, bottomTop, "S", flag(row, "soloed") ? .yellow : .muted,
                    width: 1, bold: flag(row, "soloed"), inverse: flag(row, "soloed"))
            }
            if g.bottomRows >= 3 {
                let pan = num(row, "pan")
                let pw = max(3, g.stripW - 4)
                let px = sx + max(0, (g.stripW - pw) / 2)
                if g.stripW >= 8 {
                    put(
                        px, bottomTop + 1, monPanBar(pan, pw), selected ? color : .normal, width: pw
                    )
                } else {
                    let t = monPanText(pan)
                    put(
                        sx + max(0, (g.stripW - t.count) / 2), bottomTop + 1, t, .normal,
                        width: g.stripW)
                }
            }
            if g.bottomRows >= 4 {
                let volume = Int(num(row, "volume").rounded())
                let text = g.stripW >= 10 ? "音量 \(volume)" : "V\(volume)"
                put(sx + 1, bottomTop + 2, text, .muted, width: g.stripW - 2)
            }
            if vi + 1 < g.cols, idx + 1 < lanes.count {
                for y in box.y..<box.bottom { put(sx + g.stripW - 1, y, "│", .muted, width: 1) }
            }
        }
        if g.offset + g.cols < lanes.count {
            put(box.x + box.w - 1, box.y, "»", .muted, width: 1)
        }
        if g.offset > 0 {
            put(box.x, box.y, "«", .muted, width: 1)
        }
    }

    // MARK: - Instrument detail

    private func monDrawInstrument(_ box: Box) {
        let lanes = monLanes()
        if lanes.isEmpty {
            put(box.x, box.y, "尚無通道資料 — 請先載入歌曲", .muted, width: box.w)
            return
        }
        let sel = min(max(0, channelIndex), lanes.count - 1)
        let row = lanes[sel]
        let drum = flag(row, "isDrum") || Int(num(row, "channel")) == 10
        let color = monColor(row, sel)
        let listW = box.w >= 72 ? 26 : box.w >= 52 ? 20 : 0
        var detailX = box.x
        var detailW = box.w
        if listW > 0 {
            detailX = box.x + listW + 1
            detailW = box.w - listW - 1
            let visible = max(1, box.h)
            let off = monOffset(count: lanes.count, visible: visible, selected: sel)
            for vi in 0..<visible {
                let idx = off + vi
                guard idx < lanes.count else { break }
                let r = lanes[idx]
                let y = box.y + vi
                var txt = "\(monLabel(r, idx)) \(str(r, "presetName"))"
                if flag(r, "muted") { txt += " M" }
                if flag(r, "soloed") { txt += " S" }
                if idx == sel {
                    put(
                        box.x, y, String(repeating: " ", count: listW), .accent, width: listW,
                        inverse: true)
                    put(box.x, y, txt, .accent, width: listW, bold: true, inverse: true)
                } else {
                    put(box.x, y, txt, flag(r, "muted") ? .muted : monColor(r, idx), width: listW)
                }
            }
            for y in box.y..<box.bottom { put(box.x + listW, y, "│", .muted, width: 1) }
        }
        guard detailW >= 10, box.h >= 3 else {
            put(
                detailX, box.y, "\(monLabel(row, sel)) \(str(row, "presetName"))", color,
                width: detailW, bold: true)
            return
        }
        var y = box.y
        var preset = str(row, "presetName")
        if preset.isEmpty { preset = drum ? "鼓組" : "（未命名）" }
        put(detailX, y, "\(monLabel(row, sel)) — \(preset)", color, width: detailW, bold: true)
        y += 1
        let now = monNow
        let allNotes = monNotes(lanes: lanes).filter { $0.lane == sel }
        let live = allNotes.filter { $0.start <= now && $0.end >= now }.map { $0.pitch }
        let upcoming = allNotes.filter { $0.start > now }.sorted { $0.start < $1.start }.prefix(4)
            .map {
                "\(monNoteName($0.pitch, drum: drum)) +\((($0.start - now) * 10).rounded() / 10)"
            }
        var lines: [(String, String, Ink)] = [
            ("音色", preset, .normal),
            ("程式", drum ? "節奏聲部" : "\(Int(num(row, "program").rounded()))", .normal),
            (
                "狀態",
                [flag(row, "muted") ? "靜音" : "", flag(row, "soloed") ? "獨奏" : ""].filter {
                    !$0.isEmpty
                }.joined(separator: " · ").isEmpty
                    ? "正常"
                    : [flag(row, "muted") ? "靜音" : "", flag(row, "soloed") ? "獨奏" : ""].filter {
                        !$0.isEmpty
                    }.joined(separator: " · "), .normal
            ),
        ]
        if Int(num(row, "destChannel")) > 0 {
            lines.append(
                (
                    "輸出",
                    "P\(Int(num(row, "destPort")))‧\(Int(num(row, "destChannel"))) \(str(row, "backend"))",
                    .muted
                ))
        } else if !str(row, "backend").isEmpty {
            lines.append(("後端", str(row, "backend"), .muted))
        }
        lines.append(
            (
                "目前音符",
                live.isEmpty
                    ? "—" : live.map { monNoteName($0, drum: drum) }.joined(separator: " "), color
            ))
        lines.append(("接下來", upcoming.isEmpty ? "—" : upcoming.joined(separator: "  "), .muted))
        let labelW = 9
        for (label, value, ink) in lines {
            guard y < box.bottom else { break }
            put(detailX, y, label, .muted, width: labelW)
            put(detailX + labelW, y, value, ink, width: max(1, detailW - labelW))
            y += 1
        }
        if y < box.bottom {
            put(detailX, y, "音量", .muted, width: labelW)
            let vw = max(
                3, min(20, detailW - labelW - Int(num(row, "volume").rounded() >= 100 ? 7 : 6)))
            put(detailX + labelW, y, monFracBar(num(row, "volume") / 127, vw), .green, width: vw)
            put(
                detailX + labelW + vw + 1, y, "\(Int(num(row, "volume").rounded()))", .normal,
                width: 5)
            y += 1
        }
        if y < box.bottom {
            put(detailX, y, "左右", .muted, width: labelW)
            let pw = max(3, min(15, detailW - labelW - 5))
            put(detailX + labelW, y, monPanBar(num(row, "pan"), pw), color, width: pw)
            put(detailX + labelW + pw + 1, y, monPanText(num(row, "pan")), .normal, width: 4)
            y += 1
        }
        if y < box.bottom {
            put(detailX, y, "峰值", .muted, width: labelW)
            let bw = max(3, min(12, (detailW - labelW - 2) / 2))
            let lv = monLevel(num(row, "peakL"))
            let rv = monLevel(num(row, "peakR"))
            put(detailX + labelW, y, "L", .muted, width: 1)
            put(detailX + labelW + 1, y, monFracBar(lv, bw), monLevelInk(lv), width: bw)
            put(detailX + labelW + 1 + bw, y, "R", .muted, width: 1)
            put(detailX + labelW + 2 + bw, y, monFracBar(rv, bw), monLevelInk(rv), width: bw)
            y += 1
        }
        // Mini roll strip for the selected channel when space remains.
        let stripH = box.bottom - y
        if stripH >= 2, detailW >= 12 {
            let lay = MonLayout(
                headerH: 0, labelW: 0, meterW: 0, laneH: min(3, stripH), visible: 1, offset: sel,
                plotX: detailX, plotY: y, plotW: detailW)
            for yy in y..<box.bottom { put(detailX, yy, "┆", .muted, width: detailW) }
            monDrawLaneNotes(
                allNotes, lay: lay, laneIndex: sel, now: now, color: color, selected: true,
                drum: drum)
            let px = detailX + Int((3.0 / 8.0) * Double(detailW))
            for yy in y..<box.bottom { put(px, yy, "│", .accent, width: 1, bold: true) }
        }
    }

    // MARK: - Public

    func drawMonitor(_ box: Box) {
        guard box.w > 0, box.h > 0 else { return }
        if box.w < 6 || box.h < 2 {
            put(
                box.x, box.y,
                monLanes().isEmpty
                    ? "監控"
                    : monLabel(
                        monLanes()[min(max(0, channelIndex), monLanes().count - 1)], channelIndex),
                .accent, width: box.w, bold: true)
            return
        }
        switch monitor {
        case .roll: monDrawRoll(box)
        case .mixer: monDrawMixer(box)
        case .instrument: monDrawInstrument(box)
        }
    }

    /// Map a click inside the monitor's inner box to a channels index.
    func channelAt(_ x: Int, _ y: Int, in box: Box) -> Int? {
        guard x >= box.x, x < box.right, y >= box.y, y < box.bottom else { return nil }
        let lanes = monLanes()
        guard !lanes.isEmpty else { return nil }
        switch monitor {
        case .roll:
            let lay = monRollLayout(box, lanes: lanes)
            guard y >= lay.plotY else { return nil }
            let vi = (y - lay.plotY) / max(1, lay.laneH)
            let idx = lay.offset + vi
            return idx < lanes.count ? idx : nil
        case .mixer:
            let g = monMixerGeom(box, count: lanes.count)
            let vi = (x - box.x) / max(1, g.stripW)
            let idx = g.offset + vi
            return idx < lanes.count ? idx : nil
        case .instrument:
            let listW = box.w >= 72 ? 26 : box.w >= 52 ? 20 : 0
            guard listW > 0, x < box.x + listW else { return nil }
            let visible = max(1, box.h)
            let off = monOffset(count: lanes.count, visible: visible, selected: channelIndex)
            let idx = off + (y - box.y)
            return idx < lanes.count ? idx : nil
        }
    }

    // MARK: - LCD

    private func monStateText() -> String {
        switch str(status, "state") {
        case "playing": return "播放中"
        case "paused": return "已暫停"
        case "ready": return "已就緒"
        case "loading": return "載入中"
        case "ended": return "已結束"
        case "failed": return "失敗"
        default: return "待命"
        }
    }

    // Compress each 5×7 glyph into three columns and two rows of Braille cells.
    private func dotTitle(_ title: String, in box: Box) -> Bool {
        guard box.h >= 5, title.utf8.count * 3 <= box.w else { return false }
        let chars = title.uppercased()
        guard chars.allSatisfy({ monGlyphs[$0] != nil }) else { return false }
        let dots = [1, 2, 4, 64, 8, 16, 32, 128]
        for y in 0..<2 {
            var line = ""
            for ch in chars {
                guard let glyph = monGlyphs[ch] else { continue }
                for x in 0..<3 {
                    var bits = 0
                    for col in 0...1 where x * 2 + col < 5 {
                        for row in 0..<4 where y * 4 + row < 7 {
                            if glyph[y * 4 + row] & (1 << (4 - x * 2 - col)) != 0 {
                                bits |= dots[4 * col + row]
                            }
                        }
                    }
                    line.unicodeScalars.append(UnicodeScalar(0x2800 + bits)!)
                }
            }
            put(box.x, box.y + (box.h - 2) / 2 + y, line, .green, width: box.w, bold: true)
        }
        return true
    }

    func drawLCD(_ box: Box) {
        let bands = spectrum.count
        let specW = box.w >= 43 ? min(box.w / 2, bands * 3) : 0
        let left = Box(box.x + 1, box.y, box.w - specW - 2, box.h)
        let title = flag(status, "hasSong") ? str(status, "title") : "RETRO MUSIC PLAYER"
        let backend = str(status, "activeBackend")
        let name = backend.isEmpty ? str(status, "backend") : backend
        let state = "● \(monStateText())  \(name.uppercased())  \(str(status, "meter"))"
        put(
            left.x, left.y, state + (flag(status, "customTimbre") ? "  自訂音色" : ""), .green,
            width: left.w)
        if !dotTitle(title, in: left) {
            put(left.x, left.y + left.h / 2, title, .green, width: left.w, bold: true)
        }
        let bpm = Int(num(status, "bpm").rounded())
        let info =
            bpm > 0
            ? "\(bpm) BPM  小節 \(Int(num(status, "bar")))  發聲 \(Int(num(status, "voices")))"
            : "1 瀏覽曲庫  ·  / 搜尋曲目"
        put(left.x, left.bottom - 1, info, .green, width: left.w)
        guard specW > 0 else { return }
        let sx = box.right - specW
        let height = box.h - (box.h >= 5 ? 1 : 0)
        let bars = [" ", "▁", "▂", "▃", "▄", "▅", "▆", "▇", "█"]
        // GUI bands are already logarithmic and have a 300 ms peak hold.
        for i in 0..<bands {
            let x = sx + i * specW / bands
            let width = max(1, sx + (i + 1) * specW / bands - x - (specW >= bands * 2 ? 1 : 0))
            let value = Int((spectrum[i] * Double(height * 8)).rounded())
            let peak = peaks.indices.contains(i) ? Int(ceil(peaks[i] * Double(height))) - 1 : -1
            for r in 0..<height {
                let cell = min(8, max(0, value - 8 * r))
                let held = r == peak && cell == 0
                let glyph = held ? "━" : cell == 0 ? "·" : bars[cell]
                put(
                    x, box.y + height - 1 - r, String(repeating: glyph, count: width),
                    held ? .yellow : cell == 0 ? .muted : .green, width: width)
            }
        }
        if height < box.h {
            put(sx, box.bottom - 1, "40", .muted, width: 2)
            put(sx + specW / 2 - 1, box.bottom - 1, "700", .muted, width: 3)
            put(box.right - 4, box.bottom - 1, "12k", .muted, width: 3)
        }
    }
}
