// SPDX-License-Identifier: GPL-3.0-or-later
import CRMPConsole
import Foundation

extension Session {
    func put(
        _ x: Int, _ y: Int, _ text: String, _ ink: Ink = .normal, width: Int,
        bold: Bool = false, inverse: Bool = false
    ) {
        guard width > 0, !text.isEmpty else { return }
        text.withCString {
            rmp_put(
                Int32(x), Int32(y), Int32(width), $0, Int32(ink.rawValue), bold ? 1 : 0,
                inverse ? 1 : 0)
        }
    }

    private func frame(_ box: Box, _ title: String, _ ink: Ink) -> Box {
        let line = String(repeating: "─", count: box.w - 2)
        put(box.x, box.y, "╭" + line + "╮", ink, width: box.w)
        put(box.x, box.bottom - 1, "╰" + line + "╯", ink, width: box.w)
        if !title.isEmpty { put(box.x + 2, box.y, " \(title) ", ink, width: box.w - 4, bold: true) }
        for y in (box.y + 1)..<(box.bottom - 1) {
            put(box.x, y, "│", ink, width: 1)
            put(box.right - 1, y, "│", ink, width: 1)
        }
        return box.inner
    }

    func panel(_ box: Box, _ title: String, _ pane: Pane) -> Box {
        panes[pane] = box
        let ink: Ink = focus == pane ? .accent : (pane == .lcd ? .green : .muted)
        return frame(box, "[\(pane.rawValue)] \(title)", ink)
    }

    func draw() {
        rmp_frame()
        defer { rmp_present() }
        panes.removeAll(keepingCapacity: true)
        transportButtons.removeAll(keepingCapacity: true)
        volumeBar = nil
        seekBar = nil
        overlay = nil
        let w = Int(rmp_cols())
        let h = Int(rmp_lines())
        guard w >= 58, h >= 15 else {
            put(0, 0, "RMP · 請放大至 58×15 以上 · q 離開", .yellow, width: w)
            return
        }
        let wide = w >= 110
        let footerH = h >= 25 ? 5 : 4
        let area = Box(0, 0, w, h - footerH - 1)
        if !commandRows.isEmpty {
            let title = "指令列表 \(commandIndex + 1)/\(commandRows.count)"
            let box = frame(area, title, .accent)
            overlay = box
            let start = max(0, min(commandIndex - box.h / 2, commandRows.count - box.h))
            for i in start..<min(start + box.h, commandRows.count) {
                let selected = i == commandIndex
                put(
                    box.x + 1, box.y + i - start, commandRows[i], selected ? .accent : .normal,
                    width: box.w - 2, inverse: selected)
            }
        } else if showHelp || controls.active {
            let inner = frame(area, showHelp ? "鍵盤與滑鼠" : "控制台", .accent)
            overlay = inner
            if showHelp { drawHelp(inner) } else { controls.draw(inner, session: self) }
        } else if maximized || (!wide && (focus == .nav || focus == .queue)) {
            drawPane(focus, area)
        } else {
            let left = wide ? min(31, max(19, w / 6)) : 0
            let right = wide ? min(48, max(26, w / 5)) : 0
            if wide {
                drawPane(.nav, Box(0, area.y, left, area.h))
                drawPane(.queue, Box(w - right, area.y, right, area.h))
            }
            let dotRows = (status["lcdDots"] as? [String])?.count ?? 0
            let minimum = min(area.h - 8, dotRows + 4)
            let lcd = min(14, max(5, minimum, (area.h + 1) / 3))
            drawPane(.lcd, Box(left, area.y, w - left - right, lcd))
            drawPane(.monitor, Box(left, area.y + lcd, w - left - right, area.h - lcd))
        }
        drawTransport(frame(Box(0, area.bottom, w, footerH), "", .muted))
        drawHints(w, h - 1)
    }

    private func drawPane(_ pane: Pane, _ box: Box) {
        switch pane {
        case .nav: drawNav(panel(box, "瀏覽", pane))
        case .lcd: drawLCD(panel(box, "NOW PLAYING", pane))
        case .queue: drawQueue(panel(box, "待播清單 · \(queueRows.count)", pane))
        case .monitor:
            if screen == .monitor {
                let name = monitor == .roll ? "Piano Roll" : (monitor == .mixer ? "Mixer" : "樂器資訊")
                drawMonitor(panel(box, "聲道監聽 · \(name)   v 切換  i 樂器", pane))
            } else {
                let name =
                    screen == .playlist
                    ? openPlaylistName : (category.isEmpty ? "全部曲目" : category.uppercased())
                drawTracks(
                    panel(
                        box,
                        libraryQuery.isEmpty || screen == .playlist
                            ? name : "\(name) / \(libraryQuery)", pane))
            }
        }
    }

    private func drawTransport(_ box: Box) {
        let pos = num(status, "positionSeconds")
        let duration = num(status, "durationSeconds")
        let start = clockText(pos)
        let end = clockText(duration)
        put(2, box.y, start, .green, width: 10, bold: true)
        put(box.right - end.count - 1, box.y, end, .muted, width: end.count)
        let bar = Box(start.count + 3, box.y, box.w - start.count - end.count - 4, 1)
        seekBar = bar
        let played = Int(min(1, max(0, pos / max(duration, 0.001))) * Double(bar.w - 1))
        put(bar.x, box.y, String(repeating: "─", count: bar.w), .muted, width: bar.w)
        put(bar.x, box.y, String(repeating: "━", count: played) + "●", .green, width: bar.w)
        let y = box.bottom - 1
        var x = 2
        func button(_ key: String, _ label: String, _ width: Int, _ ink: Ink = .normal) {
            put(x, y, label, ink, width: width, bold: ink == .accent)
            transportButtons.append((Box(x, y, width, 1), key))
            x += width + (box.w >= 110 ? 2 : 1)
        }
        button("b", "│◀", 3, .accent)
        button(" ", flag(status, "isPlaying") ? "❚❚" : "▶", 3, .accent)
        button("N", "▶│", 3, .accent)
        let repeatText = ["one": "單曲", "all": "全部"][str(status, "repeatMode")] ?? "關"
        let loop = str(status, "loopMode")
        let rounds = loop.hasPrefix("count:") ? "×" + loop.dropFirst(6) : (loop == "infinite" ? "∞" : "關")
        let compact = box.w < 78
        let loopLabel = compact ? "L \(rounds)" : "L 曲內 \(rounds)"
        button("L", loopLabel, compact ? 7 : 12, rounds == "關" ? .normal : .yellow)
        if !compact {
            button("R", "R 清單 \(repeatText)", 11)
            button("S", flag(status, "shuffleEnabled") ? "隨機 開" : "隨機 關", 7)
        }
        button(">", String(format: "%.2f×", num(status, "tempo")), 6, .cyan)
        button("]", String(format: "%+d st", Int(num(status, "transpose"))), 6, .cyan)
        let volume = min(100, max(0, Int(num(status, "volume"))))
        let barW = min(24, max(6, box.w / 8))
        let volX = box.right - barW - 6
        if volX - x > 26 {
            let source = currentSourceLabel(status).uppercased()
            button(
                "y", source.hasSuffix("音源") ? source : "音源 " + source,
                min(22, volX - x - 15), .green)
            button("g", flag(status, "soundStageEnabled") ? "音場 開" : "音場 關", 7, .yellow)
        }
        if volX - x >= 18, !shortSkip.isEmpty {
            let enabled = flag(shortSkip, "enabled")
            button("t", "t 短曲 \(shortSkipLabel)", 12, enabled ? .yellow : .normal)
        }
        put(volX - 4, y, "VOL", .muted, width: 3)
        volumeBar = Box(volX, y, barW, 1)
        put(volX, y, String(repeating: "░", count: barW), .muted, width: barW)
        put(volX, y, String(repeating: "▰", count: barW * volume / 100), .green, width: barW)
        put(volX + barW + 1, y, flag(status, "muted") ? "MUTE" : "\(volume)%", .green, width: 4)
    }

    private var shortSkipLabel: String {
        flag(shortSkip, "enabled") ? "≤\(Int(num(shortSkip, "thresholdSeconds")))s" : "關"
    }

    private func drawHints(_ width: Int, _ y: Int) {
        if let draft = loopDraft {
            let hint = "曲內輪數 \(draft.digits)▏ Enter 套用 · 0 關 · i 無限 · Esc 取消"
            put(1, y, hint, .accent, width: width - 2)
        } else if let input {
            put(1, y, String(input.suffix(max(2, width - 4))) + "▏", .accent, width: width - 2)
        } else if pending != nil {
            put(1, y, "Enter 確認 / Esc 取消 · " + message, .yellow, width: width - 2, bold: true)
        } else if !connected {
            put(1, y, "OFFLINE · " + message, .red, width: width - 2)
        } else if !commandRows.isEmpty {
            put(1, y, "↑↓ 選擇  PgUp/PgDn 翻頁  Enter 帶入指令  Esc 返回", .accent, width: width - 2)
        } else if !message.isEmpty && .now < messageUntil {
            put(1, y, message, messageIsError ? .red : .green, width: width - 2)
        } else {
            let local: String
            if controls.active || showHelp {
                local = "Esc 返回"
            } else if focus == .queue {
                local = "Enter 播放  J/K 移動  d 移除  u 復原  Y 音源  C 規格"
            } else if focus == .nav {
                local = "Enter 開啟/收合資料夾  p 清單/資料夾  Y/C 逐曲"
            } else if screen != .monitor {
                local = "Enter 播放  a 加入  n 排下一首  Y 音源  C 規格"
            } else {
                local = "m 靜音  s 獨奏  r 重設"
            }
            let skipHint =
                transportButtons.contains { $0.1 == "t" } ? "" : "t 跳過短曲 \(shortSkipLabel)  "
            put(
                1, y,
                "h 指令列表  ? 說明  │ \(local)  │ \(skipHint)Tab 切換  Space 播放  ←→ 跳轉  +/- 音量  y 全域音源  g 音場  : 指令",
                .muted,
                width: width - 2)
        }
    }

    private func drawHelp(_ box: Box) {
        let lines = [
            "1 瀏覽  2 LCD  3 中央面板  4 佇列  Tab 切換  F 放大",
            "方向鍵或 j/k 選擇  Enter 開啟 / 播放  / 即時搜尋",
            "Space 暫停 / 播放  b/N 上一首 / 下一首  x 停止",
            "←/→ 跳轉 5 秒  +/- 音量  M 主靜音  R 清單重播  S 隨機",
            "L 曲內循環：輪數 ↵ / 0 關 / i 無限  </> 速度  [/] 移調",
            "y → 0–5 切換全域音源（FM：m 模式 b 音色庫 x 重置）  g 音場  E 匯出",
            "v 捲軸 / 混音器  i 樂器（★ 自訂、FX 效果）  m 靜音  s 獨奏  r 重設",
            "t 跳過短曲：開關與秒數  » 自動跳過，仍可手動播放",
            "曲庫與清單：a 加入  n 下一首  p 清單/資料夾  資料夾 Enter 展開/收合  Y 逐曲音源  C 逐曲規格 ♪",
            "待播佇列：J/K 移動  d 移除  u 復原  Y 音源  C 規格 · 不寫回清單",
            "點選面板、雙擊曲目播放、滾輪選擇、拖曳進度與音量",
            "Ctrl-L 重繪  Ctrl-R 更新曲庫  h 指令列表  : 指令  Esc 返回",
            "q 離開介面並繼續播放  Shift+Q 完全退出播放器",
        ]
        for (i, text) in lines.prefix(box.h).enumerated() {
            put(
                box.x + 1, box.y + i * (box.h >= lines.count * 2 ? 2 : 1), text,
                i == 0 ? .accent : .normal,
                width: box.w - 2)
        }
    }
}
