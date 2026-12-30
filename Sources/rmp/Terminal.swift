// SPDX-License-Identifier: GPL-3.0-or-later
import CRMPConsole
import Foundation
import RMPWire

typealias Row = [String: Any]
func str(_ row: Row, _ key: String) -> String { row[key] as? String ?? "" }
func num(_ row: Row, _ key: String) -> Double { (row[key] as? NSNumber)?.doubleValue ?? 0 }
func flag(_ row: Row, _ key: String) -> Bool { row[key] as? Bool ?? false }
func sourceLabel(_ id: String) -> String {
    id == "ymf262" ? "FM 音源" : id
}
func currentSourceLabel(_ status: Row) -> String {
    let active = str(status, "activeBackend")
    return sourceLabel(active.isEmpty ? str(status, "backend") : active)
}
func clockText(_ seconds: Double) -> String {
    let s = Int(max(0, seconds).rounded(.down))
    return s >= 3600
        ? String(format: "%d:%02d:%02d", s / 3600, s / 60 % 60, s % 60)
        : String(format: "%d:%02d", s / 60, s % 60)
}

enum Pane: Int, CaseIterable {
    case nav = 1
    case lcd, monitor, queue
}
enum Screen { case monitor, library, playlist }
enum Monitor { case roll, mixer, instrument }
enum Ink: Int { case normal, muted, accent, green, yellow, red, cyan, magenta, blue }

struct Box {
    let x, y, w, h: Int
    init(_ x: Int, _ y: Int, _ w: Int, _ h: Int) {
        self.x = x
        self.y = y
        self.w = w
        self.h = h
    }
    var right: Int { x + w }
    var bottom: Int { y + h }
    var inner: Box { Box(x + 1, y + 1, w - 2, h - 2) }
    func contains(_ x: Int, _ y: Int) -> Bool {
        x >= self.x && y >= self.y && x < right && y < bottom
    }
}

private enum TerminalError: LocalizedError {
    case unavailable
    var errorDescription: String? { "無法初始化終端機" }
}

@MainActor
enum Terminal {
    static func run() async throws {
        setlocale(LC_ALL, "")
        let session = Session()
        // Report cold-launch failures before taking over the screen.
        try await session.fetchFrame(launch: true)
        guard initscr() != nil else { throw TerminalError.unavailable }
        rmp_disable_byte_repeat()
        rmp_setup()
        defer { rmp_finish() }
        await session.loop()
    }
}

@MainActor
final class Session {
    var status: Row = [:]
    var lcdStart = ProcessInfo.processInfo.systemUptime
    var shortSkip: Row { status["shortTrackSkip"] as? Row ?? [:] }
    var channels: [Row] = []
    var notes: [Row] = []
    var spectrum: [Double] = []
    var peaks: [Double] = []
    var focus: Pane = .monitor
    var screen: Screen = .monitor
    var monitor: Monitor = .roll
    var maximized = false
    var channelIndex = 0
    var queueRows: [Row] = []
    var libraryRows: [Row] = []
    var playlistRows: [Row] = []
    var playlistItemRows: [Row] = []
    var queueCurrentID: String?
    var openPlaylistID: String?
    var openPlaylistName = ""
    var libraryQuery = ""
    var category = ""
    var navIndex = 0
    var trackIndex = 0
    var queueIndex = 0
    var browser = BrowserState()
    let controls = Controls()
    var input: String?
    var loopDraft: (path: String, digits: String)?
    var pending: [String]?
    var message = ""
    var messageIsError = false
    var messageUntil = ContinuousClock.now
    var showHelp = false
    var commandRows: [String] = []
    var commandIndex = 0
    var quit = false
    var panes: [Pane: Box] = [:]
    var overlay: Box?
    var transportButtons: [(Box, String)] = []
    var seekBar: Box?
    var volumeBar: Box?
    var drag: Box?
    var connected = true
    var lastRefresh = ContinuousClock.now
    var lastQueueRefresh = ContinuousClock.now
    var catalogRefreshPending = false
    var lastCatalogRefresh = ContinuousClock.now

    func setMessage(_ text: String, error: Bool = false) {
        message = text
        messageIsError = error
        messageUntil = .now + .seconds(error ? 6 : 3)
    }

    func fetchFrame(launch: Bool = false) async throws {
        guard let row = try await RMP.call(["telemetry"], launch: launch) as? Row else {
            throw CocoaError(.fileReadCorruptFile)
        }
        if str(status, "lcdTitle") != str(row, "lcdTitle") { lcdStart = ProcessInfo.processInfo.systemUptime }
        status = row
        if let draft = loopDraft, draft.path != str(row, "path") {
            loopDraft = nil
            setMessage("已換曲，取消循環設定")
        }
        let nextChannels = row["channels"] as? [Row] ?? []
        if channels.count != nextChannels.count, channels.indices.contains(channelIndex) {
            let selected = channels[channelIndex]
            if let index = nextChannels.firstIndex(where: {
                num($0, "port") == num(selected, "port")
                    && num($0, "channel") == num(selected, "channel")
            }) {
                channelIndex = index
            }
        }
        channels = nextChannels
        notes = row["notes"] as? [Row] ?? []
        spectrum = row["spectrum"] as? [Double] ?? []
        peaks = row["spectrumPeaks"] as? [Double] ?? []
        channelIndex = min(channelIndex, max(0, channels.count - 1))
        connected = true
    }

    func updateStatus() async {
        let previous = status
        let reconnecting = !connected
        do {
            let previousSkip = shortSkip
            try await fetchFrame()
            if reconnecting || num(previous, "queueIndex") != num(status, "queueIndex")
                || flag(previousSkip, "enabled") != flag(shortSkip, "enabled")
                || num(previousSkip, "thresholdSeconds") != num(shortSkip, "thresholdSeconds")
                || num(previous, "queueRevision") != num(status, "queueRevision")
                || queueRows.count != Int(num(status, "queueCount"))
            {
                await loadQueue()
            }
            if reconnecting || num(previous, "libraryRevision") != num(status, "libraryRevision")
                || num(previous, "playlistRevision") != num(status, "playlistRevision")
            {
                catalogRefreshPending = true
            }
            // Coalesce incremental metadata scans instead of paging the entire
            // library for every track the GUI finishes inspecting.
            if catalogRefreshPending && .now >= lastCatalogRefresh + .seconds(1) {
                await loadBrowser()
            }
        } catch {
            connected = false
            setMessage(error.localizedDescription, error: true)
        }
        lastRefresh = .now
    }

    func loadQueue() async {
        lastQueueRefresh = .now
        do {
            guard let data = try await RMP.call(["queue", "list"]) as? Row,
                let items = data["items"] as? [Row]
            else { return }
            let selected =
                queueRows.indices.contains(queueIndex) ? str(queueRows[queueIndex], "id") : nil
            let follow = selected == nil || selected == queueCurrentID
            queueRows = items
            queueCurrentID = data["currentID"] as? String
            updateQueueFooter(data)
            let target = follow ? queueCurrentID : selected
            queueIndex =
                target.flatMap { id in items.firstIndex { str($0, "id") == id } }
                ?? min(queueIndex, max(0, items.count - 1))
        } catch { setMessage(error.localizedDescription, error: true) }
    }

    func confirm(_ args: [String], _ label: String) async {
        pending = args
        setMessage(label)
    }

    // The command prompt has the same read-only playlist boundary as the UI.
    // In particular, saving the live queue would write its source playlist.
    static func permitted(_ args: [String]) -> Bool {
        guard let verb = args.first else { return false }
        let sub = args.dropFirst().first ?? ""
        switch verb {
        case "playlist":
            if sub == "folder" {
                // Read-only sidebar load + play (through the confirm flow);
                // folder create/rename/delete stay blocked like other edits.
                return ["list", "play"].contains(args.dropFirst(2).first ?? "")
            }
            return ["list", "show", "play", "play-track", "append-to-queue"].contains(sub)
        case "queue":
            return [
                "", "list", "play", "add", "next", "move", "remove", "clear", "undo", "sort",
                "relink", "cleanup",
            ].contains(sub)
        case "library": return ["list", "search", "missing"].contains(sub)
        default: return true
        }
    }

    func execute(_ raw: [String]) async {
        guard Self.permitted(raw) else {
            setMessage("TUI 僅供瀏覽曲庫與播放清單，不能寫入或儲存清單。", error: true)
            return
        }

        var args = raw
        RMP.resolvePaths(&args)
        do {
            let value = try await RMP.call(args)
            if args.first == "quit" {
                quit = true
                return
            }
            if screen != .monitor,
                args[0] == "play" || args.starts(with: ["queue", "play"])
                    || args.starts(with: ["playlist", "play"])
                    || args.starts(with: ["playlist", "play-track"])
                    || args.starts(with: ["playlist", "folder", "play"])
            {
                showRoll()
            }
            if ["queue", "playlist", "play", "next", "previous", "shuffle"].contains(args[0]) {
                await loadQueue()
            }
            if let lines = value as? [String] {
                setMessage(lines.prefix(3).joined(separator: " · "))
            } else if args.starts(with: ["synth", "fm"]) {
                setMessage(PlainText.render(value).replacingOccurrences(of: "\n", with: "   "))
            } else if let row = value as? Row, let job = row["jobId"] as? String {
                setMessage("匯出工作 \(job)")
            } else {
                setMessage("完成 · \(args.prefix(2).joined(separator: " "))")
            }
            await updateStatus()
        } catch RMPWireError.notRunning where args.first == "quit" {
            quit = true
        } catch { setMessage(error.localizedDescription, error: true) }
    }

    func loop() async {
        await loadQueue()
        await loadBrowser()
        draw()
        while !quit {
            let playing = connected && flag(status, "isPlaying")
            let interval: Duration = playing ? .milliseconds(33) : .milliseconds(500)
            let remaining = ContinuousClock.now.duration(to: lastRefresh + interval)
            let ms = remaining.components.attoseconds / 1_000_000_000_000_000
            timeout(remaining > .zero ? Int32(ms + 1) : 0)
            var code: wint_t = 0
            let result = rmp_read_key(&code)
            if result == KEY_CODE_YES {
                if code == RMP_MOUSE {
                    var x: Int32 = 0
                    var y: Int32 = 0
                    let button = rmp_mouse_event(&x, &y)
                    await mouse(Int(x), Int(y), button: Int(button))
                } else if let key = Self.specialKey(Int32(code)) {
                    await handle(key)
                }
            } else if result != ERR, let scalar = UnicodeScalar(UInt32(code)) {
                switch scalar.value {
                case 3: quit = true
                case 9: await handle("tab")
                case 10, 13: await handle("enter")
                case 27: await handle("escape")
                case 8, 127: await handle("backspace")
                case 12: clear()
                case 18:
                    await loadBrowser()
                    await loadQueue()
                case 32...: await handle(String(scalar))
                default: break
                }
            }
            if quit { break }
            var repaint = result != ERR
            if .now >= lastRefresh + interval {
                await updateStatus()
                if connected && .now >= lastQueueRefresh + .seconds(3) { await loadQueue() }
                repaint = true
            }
            if repaint { draw() }
        }
    }

    static func specialKey(_ code: Int32) -> String? {
        switch code {
        case KEY_UP: "up"
        case KEY_DOWN: "down"
        case KEY_LEFT: "left"
        case KEY_RIGHT: "right"
        case KEY_HOME: "home"
        case KEY_END: "end"
        case KEY_PPAGE: "pgup"
        case KEY_NPAGE: "pgdn"
        case KEY_BTAB: "backtab"
        case KEY_BACKSPACE: "backspace"
        case KEY_ENTER: "enter"
        default: nil
        }
    }
}
