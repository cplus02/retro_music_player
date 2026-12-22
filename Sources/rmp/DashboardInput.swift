// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

extension Session {
    func focusPane(_ pane: Pane) { focus = pane }

    func prompt(_ prefix: String) {
        input = prefix
        if prefix == "/" {
            focusPane(.monitor)
            screen = .library
            category = ""
            searchLibrary("")
        }
    }

    private func edit(_ key: String, line: String) async {
        var line = line
        let search = line.first == "/"
        switch key {
        case "escape":
            input = nil
            if search { searchLibrary("") }
            return
        case "enter":
            input = nil
            guard !search else { return }
            guard let args = Self.tokenize(line.dropFirst()) else {
                setMessage("引號尚未關閉", error: true)
                return
            }
            guard !args.isEmpty else { return }
            if args.contains("--yes"), Self.permitted(args) {
                await confirm(args, args.joined(separator: " "))
            } else {
                await execute(args)
            }
            return
        case "backspace": if line.count > 1 { line.removeLast() }
        default: if key.count == 1 { line += key } else { return }
        }
        input = line
        if search { searchLibrary(String(line.dropFirst())) }
    }

    // A command is an argument vector, never a shell program.
    static func tokenize(_ line: Substring) -> [String]? {
        var args: [String] = []
        var field = ""
        var quote: Character?
        var escaped = false
        var started = false
        for ch in line {
            if escaped {
                field.append(ch)
                escaped = false
            } else if ch == "\\" && quote != "'" {
                escaped = true
            } else if let q = quote {
                if ch == q { quote = nil } else { field.append(ch) }
            } else if ch == "'" || ch == "\"" {
                quote = ch
            } else if ch.isWhitespace {
                if started {
                    args.append(field)
                    field = ""
                    started = false
                }
                continue
            } else {
                field.append(ch)
            }
            started = true
        }
        guard quote == nil else { return nil }
        if escaped { field.append("\\") }
        if started { args.append(field) }
        return args
    }

    private func openCommands() async {
        do {
            guard let lines = try await RMP.call(["help"], launch: false) as? [String] else {
                throw CocoaError(.fileReadCorruptFile)
            }
            commandRows = lines.compactMap { line in
                // Export help also includes indented options and explanatory prose.
                guard line.first?.isLowercase == true, line != "watch" else { return nil }
                let usage = line.components(separatedBy: "  ")[0]
                let args = usage.split(separator: " ", maxSplits: 2).prefix(2).map(String.init)
                return Self.permitted(args) ? usage : nil
            }
            commandIndex = 0
        } catch { setMessage(error.localizedDescription, error: true) }
    }

    private func selectCommand(_ key: String) {
        let page = max(1, overlay?.h ?? 1)
        let last = commandRows.count - 1
        switch key {
        case "up", "k": commandIndex = max(0, commandIndex - 1)
        case "down", "j": commandIndex = min(last, commandIndex + 1)
        case "pgup": commandIndex = max(0, commandIndex - page)
        case "pgdn": commandIndex = min(last, commandIndex + page)
        case "home": commandIndex = 0
        case "end": commandIndex = last
        case "enter":
            let usage = commandRows[commandIndex]
            let prefix = usage.split(separator: " ").prefix {
                $0.first?.isLowercase == true && !$0.contains("|")
            }.joined(separator: " ")
            prompt(":" + prefix + (prefix == usage ? "" : " "))
            commandRows.removeAll()
        case "h", "escape": commandRows.removeAll()
        default: break
        }
    }

    func handle(_ key: String) async {
        if let args = pending {
            pending = nil
            if key == "enter" { await execute(args) } else { setMessage("已取消") }
            return
        }
        if var draft = loopDraft {
            switch key {
            case "escape": loopDraft = nil
            case "backspace":
                if !draft.digits.isEmpty { draft.digits.removeLast() }
                loopDraft = draft
            case "enter", "i", "I":
                let value: String
                if key == "enter" {
                    guard let n = Int(draft.digits) else { return }
                    value = n == 0 ? "off" : String(n)
                } else {
                    value = "infinite"
                }
                await updateStatus()
                guard connected, loopDraft != nil else { return }
                loopDraft = nil
                await execute(["loop", value])
            default:
                if key.count == 1, let ch = key.first, ch.isASCII, ch.isNumber,
                    let n = Int(draft.digits + key)
                {
                    draft.digits = String(n)
                    loopDraft = draft
                }
            }
            return
        }
        if let input {
            await edit(key, line: input)
            return
        }
        if controls.active {
            await controls.handle(key, session: self)
            return
        }
        if key == "Q" {
            await execute(["quit"])
            return
        }
        if key == "q" {
            quit = true
            return
        }
        if !commandRows.isEmpty {
            selectCommand(key)
            return
        }
        if showHelp {
            showHelp = false
            return
        }
        message = ""
        switch key {
        case "?": showHelp = true
        case "h": await openCommands()
        case "y", "g", "E", "t": await controls.open(key, session: self)
        case ":", "/": prompt(key)
        case "F", "f": maximized.toggle()
        case "escape" where maximized: maximized = false
        case "escape", "esc": showRoll()
        case "tab", "backtab":
            let all = Pane.allCases
            focusPane(all[(focus.rawValue + (key == "tab" ? 0 : all.count - 2)) % all.count])
        case "1", "2", "3", "4":
            if let number = Int(key), let pane = Pane(rawValue: number) { focusPane(pane) }
        case "v", "i":
            focusPane(.monitor)
            screen = .monitor
            if key == "v" {
                monitor = monitor == .mixer ? .roll : .mixer
            } else {
                monitor = monitor == .instrument ? .roll : .instrument
            }
        default:
            let oldFocus = focus
            if await browseKey(key) {
                if oldFocus == .nav && key == "enter" { focusPane(.monitor) }
                return
            }
            await playerKey(key)
        }
    }

    private func playerKey(_ key: String) async {
        switch key {
        case "up", "k", "down", "j", "pgup", "pgdn", "home", "end":
            let delta: Int
            switch key {
            case "up", "k": delta = -1
            case "pgup": delta = -8
            case "pgdn": delta = 8
            case "home": delta = -channels.count
            case "end": delta = channels.count
            default: delta = 1
            }
            channelIndex = max(0, min(channels.count - 1, channelIndex + delta))
        case "m", "s":
            guard focus == .monitor, screen == .monitor, channels.indices.contains(channelIndex)
            else {
                setMessage("請先選擇 MIDI 聲道，主靜音請按 M")
                return
            }
            let row = channels[channelIndex]
            let action =
                key == "m"
                ? (flag(row, "muted") ? "unmute" : "mute")
                : (flag(row, "soloed") ? "unsolo" : "solo")
            await execute([
                "channel", action, String(Int(num(row, "port"))), String(Int(num(row, "channel"))),
            ])
        case "r": await execute(["channel", "reset"])
        case " ", "p": await execute([flag(status, "isPlaying") ? "pause" : "play"])
        case "x": await execute(["stop"])
        case "b": await execute(["previous"])
        case "n", "N": await execute(["next"])
        case "left", "right": await execute(["seek", key == "left" ? "-5" : "5", "--relative"])
        case "M": await execute(["mute", flag(status, "muted") ? "off" : "on"])
        case "+", "=", "-":
            let value = min(100, max(0, Int(num(status, "volume")) + (key == "-" ? -5 : 5)))
            await execute(["volume", String(value)])
        case "<", ">":
            let tempo = num(status, "tempo") + (key == "<" ? -0.05 : 0.05)
            await execute(["tempo", String((tempo * 100).rounded() / 100)])
        case "[", "]":
            await execute([
                "transpose", String(Int(num(status, "transpose")) + (key == "[" ? -1 : 1)),
            ])
        case "S": await execute(["shuffle", "toggle"])
        case "R": await execute(["repeat", "cycle"])
        case "L":
            await updateStatus()
            guard connected, flag(status, "hasSong"), !str(status, "path").isEmpty else {
                setMessage("請先載入曲目", error: true)
                return
            }
            loopDraft = (str(status, "path"), "")
        case "u": await execute(["queue", "undo"])
        default: break
        }
    }

    func mouse(_ x: Int, _ y: Int, button: Int) async {
        if button == 3 {
            drag = nil
            return
        }
        guard input == nil, loopDraft == nil, pending == nil, !showHelp else { return }
        let wheel = button == 64 || button == 65
        if !commandRows.isEmpty {
            if wheel { selectCommand(button == 64 ? "up" : "down") }
            return
        }
        if controls.active, let overlay {
            if wheel {
                await controls.handle(button == 64 ? "up" : "down", session: self)
            } else if button == 0 {
                await controls.click(x, y, in: overlay, session: self)
            }
            return
        }
        if button == 0 {
            drag = [seekBar, volumeBar].compactMap { $0 }.first { $0.contains(x, y) }
        }
        if let drag, button == 0 || button == 32 {
            let fraction = min(1, max(0, Double(x - drag.x) / Double(drag.w - 1)))
            if drag.y == seekBar?.y {
                await execute(["seek", String(fraction * num(status, "durationSeconds"))])
            } else {
                await execute(["volume", String(Int((fraction * 100).rounded()))])
            }
            return
        }
        if wheel, volumeBar?.contains(x, y) == true {
            await handle(button == 64 ? "+" : "-")
            return
        }
        if button == 0, let (_, key) = transportButtons.first(where: { $0.0.contains(x, y) }) {
            await handle(key)
            return
        }
        guard button == 0 || wheel,
            let (pane, box) = panes.first(where: { $0.value.contains(x, y) })
        else { return }
        focusPane(pane)
        if wheel {
            await handle(button == 64 ? "up" : "down")
            return
        }
        guard box.inner.contains(x, y) else { return }
        if pane == .monitor && screen == .monitor {
            if let index = channelAt(x, y, in: box.inner) { channelIndex = index }
        } else {
            await browseClick(x, y, in: box.inner)
            if pane == .nav { focusPane(.monitor) }
        }
    }
}
