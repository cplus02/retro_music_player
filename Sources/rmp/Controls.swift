// SPDX-License-Identifier: GPL-3.0-or-later
// Overlay panels for the TUI: synth switching, persistent mixer controls,
// and audio export configuration / job watching. Every action goes through
// the same `rmp` CLI surface as one-shot mode. Destructive actions (mixer
// reset, export cancel) hand off to Session.confirm, which needs a
// second Enter from the main loop — so the overlay closes first.
import Foundation

@MainActor
final class Controls {
    var active = false

    private enum Mode {
        case synth
        case skip
        case soundstage
        case export
    }

    private enum ExportScope: Int, CaseIterable {
        case current
        case queue
        case library
        case track
        case playlist

        var token: String {
            switch self {
            case .current: "current"
            case .queue: "queue"
            case .library: "library"
            case .track: "track"
            case .playlist: "playlist"
            }
        }

        var label: String {
            switch self {
            case .current: "目前歌曲"
            case .queue: "播放佇列"
            case .library: "曲庫"
            case .track: "所選曲目"
            case .playlist: "播放清單"
            }
        }
    }

    private struct OverlayItem {
        let id: String
        let label: String
        let value: String
    }

    // Header occupies title / info / notice rows above the list.
    private let headerRows = 3

    private var mode: Mode = .synth
    private var selected = 0
    private var scrollOffset = 0
    private var notice = ""
    private var noticeIsError = false

    // Synth state (rows come from `synth list`).
    private var synthRows: [Row] = []
    // FM state (`synth fm` dict); empty means the server has no FM
    // surface (older servers), in which case no FM rows are shown
    // and plain synth use keeps working untouched.
    private var fm: Row = [:]
    private var fluid: Row = [:]
    private var fmBankDraft = ""
    private var skipDraft = ""

    // SoundStage state (dictionary comes from `soundstage status`).
    private var stage: Row = [:]

    // Export form fields. Bit depth / bitrate / resolution are only sent
    // once the user has cycled them; untouched means "server default".
    private var scope: ExportScope = .current
    private var outputPath = ""
    private var roundsText = "1"
    private var fadeText = "0"
    private var limitText = "0"
    private var formatIndex = 0
    private var bitDepthIndex = 1  // 24
    private var bitDepthTouched = false
    private var bitrateIndex = 1  // 256
    private var bitrateTouched = false
    private var resolutionIndex = 0  // 1080p
    private var resolutionTouched = false
    private var applyIndex = 0  // 0 server default, 1 on, 2 off
    private var jobs: [Row] = []
    private var pollTask: Task<Void, Never>?

    // Text editing (append-at-end model; the TUI hides its own cursor).
    private var editingID: String?
    private var editingBackup = ""

    private static let formats = ["wav", "flac", "m4a", "alac", "aiff", "mp4"]
    private static let bitDepths = ["16", "24", "float"]
    private static let bitrates = ["192", "256", "320"]
    private static let resolutions = ["1080p", "720p"]
    private static let applyLabels = ["伺服器預設", "開啟", "關閉"]

    private static let textFields = ["output", "rounds", "fade", "limit"]

    // MARK: - Open / close

    func open(_ key: String, session: Session) async {
        pollTask?.cancel()
        pollTask = nil
        editingID = nil
        editingBackup = ""
        notice = ""
        noticeIsError = false
        selected = 0
        scrollOffset = 0
        switch key {
        case "t":
            mode = .skip
            active = true
            skipDraft = ""
            await session.updateStatus()
        case "y":
            mode = .synth
            active = true
            await refreshSynthRows(session: session, announce: false)
            await refreshFM(session: session)
            await refreshFluid(session: session)
            if let i = synthRows.firstIndex(where: { flag($0, "selected") }) {
                selected = i
            }
        case "g":
            mode = .soundstage
            active = true
            await refreshStage(session: session, announce: false)
        case "E":
            mode = .export
            active = true
            await session.updateStatus()
            await refreshJobs(session: session, announce: false)
            startPolling(session: session)
        default:
            active = false
        }
    }

    private func close() {
        active = false
        editingID = nil
        editingBackup = ""
        pollTask?.cancel()
        pollTask = nil
    }

    // MARK: - Key handling

    func handle(_ key: String, session: Session) async {
        guard active else { return }
        if editingID != nil {
            await handleEditing(key, session: session)
            return
        }
        // synth list follows the app’s sound-source menu. Never index the FM controls below it.
        if mode == .synth, key.count == 1, let index = Int(key),
            (0...5).contains(index), synthRows.indices.contains(index)
        {
            await applySynth(str(synthRows[index], "id"), session: session)
            return
        }
        if mode == .skip, selected == 1 {
            if key.count == 1, let digit = key.first, digit.isASCII, digit.isNumber {
                if skipDraft.count < 3 { skipDraft += key }
                return
            }
            if key == "backspace", !skipDraft.isEmpty {
                skipDraft.removeLast()
                return
            }
        }
        switch key {
        case "Q": await session.execute(["quit"])
        case "escape":
            close()
        case "up":
            moveSelection(by: -1, session: session)
        case "down", "tab":
            moveSelection(by: 1, session: session)
        case "left":
            await adjustSelected(by: -1, session: session)
        case "right":
            await adjustSelected(by: 1, session: session)
        case "enter":
            await activateSelected(session: session)
        case "backspace":
            break
        case " ":
            if mode != .export { await activateSelected(session: session) }
        case "r":
            await refreshCurrent(session: session)
        case "m" where mode == .synth && !fm.isEmpty:
            await toggleFMMode(session: session)
        case "b" where mode == .synth && !fm.isEmpty:
            if let index = currentItems(session: session).firstIndex(where: { $0.id == "fmBank" }) {
                selected = index
                beginEditing("fmBank")
            }
        case "x" where mode == .synth && !fm.isEmpty:
            await resetFMBank(session: session)
        case "p" where mode == .synth && !fluid.isEmpty:
            await toggleFluidProFX(session: session)
        case "u" where mode == .synth && !fluid.isEmpty:
            await toggleFluidGUMapping(session: session)
        case "q" where mode == .synth && !fluid.isEmpty:
            await toggleFluidQuality(session: session)
        case "c" where mode == .export:
            await cancelSelectedJob(session: session)
        default:
            break
        }
    }

    func click(_ x: Int, _ y: Int, in box: Box, session: Session) async {
        guard active, box.w > 0, box.h > headerRows + 1 else { return }
        guard x >= box.x, x < box.right, y >= box.y, y < box.bottom else { return }
        if editingID != nil {
            guard await finishEditing(session: session) else { return }
        }
        let listTop = box.y + headerRows
        guard y >= listTop, y < box.bottom - 1 else { return }  // last row is hints
        let items = currentItems(session: session)
        let index = scrollOffset + (y - listTop)
        guard items.indices.contains(index) else { return }
        let wasSelected = index == selected
        selected = index
        let id = items[index].id
        if Self.textFields.contains(id) || id == "fmBank" {
            beginEditing(id)
        } else if wasSelected {
            await activateSelected(session: session)
        }
    }

    // MARK: - Editing

    private func fieldValue(_ id: String) -> String {
        switch id {
        case "output": outputPath
        case "rounds": roundsText
        case "fade": fadeText
        case "limit": limitText
        case "fmBank": fmBankDraft
        default: ""
        }
    }

    private func setFieldValue(_ id: String, _ value: String) {
        switch id {
        case "output": outputPath = value
        case "rounds": roundsText = value
        case "fade": fadeText = value
        case "limit": limitText = value
        case "fmBank": fmBankDraft = value
        default: break
        }
    }

    private func beginEditing(_ id: String) {
        editingID = id
        editingBackup = fieldValue(id)
        if id == "fmBank" { fmBankDraft = "" }
    }

    /// Validates numeric fields in place; paths accept any text.
    /// The FM bank path must be absolute and .wopl-suffixed (spaces ok).
    /// Returns false (and keeps editing) when the value is unusable.
    private func validateEditingField(session: Session) -> Bool {
        guard let id = editingID else { return true }
        let text = fieldValue(id)
        switch id {
        case "rounds":
            guard let rounds = Int(text), (1...99).contains(rounds) else {
                setNotice("迴圈次數必須是 1 到 99 的整數", error: true, session: session)
                return false
            }
        case "fade", "limit":
            guard let value = Double(text), value.isFinite, value >= 0 else {
                setNotice(
                    id == "fade" ? "淡出秒數必須是不小於 0 的數字" : "長度上限必須是不小於 0 的數字（0 表示不限制）",
                    error: true, session: session)
                return false
            }
        case "fmBank":
            let path = text.trimmingCharacters(in: .whitespaces)
            guard path.hasPrefix("/") else {
                setNotice("FM 音色庫請輸入絕對路徑（/ 開頭）", error: true, session: session)
                return false
            }
            guard path.lowercased().hasSuffix(".wopl") else {
                setNotice("FM 音色庫路徑必須以 .wopl 結尾", error: true, session: session)
                return false
            }
        default:
            break
        }
        return true
    }

    /// Ends the current edit, committing the FM bank path when that is
    /// the field being edited. Returns true when editing has ended.
    private func finishEditing(session: Session) async -> Bool {
        guard editingID != nil else { return true }
        guard validateEditingField(session: session) else { return false }
        if editingID == "fmBank" {
            return await commitFMBank(session: session)
        }
        editingID = nil
        editingBackup = ""
        return true
    }

    private func handleEditing(_ key: String, session: Session) async {
        guard let id = editingID else { return }
        switch key {
        case "escape":
            setFieldValue(id, editingBackup)
            editingID = nil
            editingBackup = ""
        case "enter":
            _ = await finishEditing(session: session)
        case "tab":
            // The FM bank is the only synth-mode text field: Tab commits.
            if id == "fmBank" {
                _ = await finishEditing(session: session)
                return
            }
            guard validateEditingField(session: session) else { return }
            editingID = nil
            editingBackup = ""
            // Jump straight into the next text field.
            let items = currentItems(session: session)
            guard let current = items.firstIndex(where: { $0.id == id }) else { return }
            for step in 1...items.count {
                let candidate = items[(current + step) % items.count]
                if Self.textFields.contains(candidate.id) {
                    selected = (current + step) % items.count
                    beginEditing(candidate.id)
                    break
                }
            }
        case "backspace":
            var value = fieldValue(id)
            if !value.isEmpty {
                value.removeLast()
                setFieldValue(id, value)
            }
        case "up", "down", "left", "right":
            break
        default:
            setFieldValue(id, fieldValue(id) + key)
        }
    }

    // MARK: - Selection helpers

    private func moveSelection(by delta: Int, session: Session) {
        let count = currentItems(session: session).count
        guard count > 0 else { return }
        selected = ((selected + delta) % count + count) % count
    }

    private func selectedItem(session: Session) -> OverlayItem? {
        let items = currentItems(session: session)
        guard items.indices.contains(selected) else { return nil }
        return items[selected]
    }

    private func selectedJobID(session: Session) -> String? {
        guard let item = selectedItem(session: session), item.id.hasPrefix("job:") else {
            return nil
        }
        let id = String(item.id.dropFirst(4))
        return id.isEmpty ? nil : id
    }

    // MARK: - Refresh (real CLI reads)

    private func setNotice(_ text: String, error: Bool = false, session: Session) {
        notice = text
        noticeIsError = error
        session.setMessage(text, error: error)
    }

    private func callDict(_ args: [String]) async throws -> Row {
        let result = try await RMP.call(args)
        return (result as? Row) ?? [:]
    }

    private func callRows(_ args: [String]) async throws -> [Row] {
        let result = try await RMP.call(args)
        if let rows = result as? [Row] { return rows }
        if let array = result as? [Any] { return array.compactMap { $0 as? Row } }
        return []
    }

    private func refreshCurrent(session: Session) async {
        switch mode {
        case .skip:
            skipDraft = ""
            await session.updateStatus()
        case .synth:
            let hadFM = !fm.isEmpty
            await refreshSynthRows(session: session, announce: false)
            let fmOK = await refreshFM(session: session)
            await refreshFluid(session: session)
            if fmOK {
                setNotice("已重新整理合成器清單與 FM 狀態", session: session)
            } else if hadFM {
                setNotice("FM 狀態：無法重新整理", error: true, session: session)
            } else {
                // Server without the FM surface: keep the plain notice.
                setNotice("已重新整理合成器清單（共 \(synthRows.count) 項）", session: session)
            }
        case .soundstage:
            await refreshStage(session: session, announce: true)
        case .export:
            await session.updateStatus()
            await refreshJobs(session: session, announce: true)
        }
    }

    private func refreshSynthRows(session: Session, announce: Bool) async {
        do {
            synthRows = try await callRows(["synth", "list"])
            if announce {
                setNotice("已重新整理合成器清單（共 \(synthRows.count) 項）", session: session)
            }
        } catch {
            if announce {
                setNotice("合成器清單：\(error.localizedDescription)", error: true, session: session)
            }
        }
    }

    /// Loads `synth fm status`. Returns false when the server has no
    /// FM surface (older servers) or the call fails; the previous FM
    /// state is kept on failure so the overlay does not flicker rows.
    @discardableResult
    private func refreshFM(session: Session) async -> Bool {
        do {
            let dict = try await callDict(["synth", "fm", "status"])
            guard !dict.isEmpty else { return false }
            fm = dict
            fmBankDraft = str(fm, "bankPath")
            return true
        } catch {
            return false
        }
    }

    @discardableResult
    private func refreshFluid(session: Session) async -> Bool {
        do {
            let dict = try await callDict(["synth", "fluidsynth", "status"])
            guard !dict.isEmpty else {
                fluid = [:]
                return false
            }
            fluid = dict
            return true
        } catch {
            fluid = [:]
            return false
        }
    }

    private func toggleFluidProFX(session: Session) async {
        guard !fluid.isEmpty else { return }
        do {
            let dict = try await callDict(["synth", "fluidsynth", "profx", "toggle"])
            if !dict.isEmpty { fluid = dict }
            let state = flag(fluid, "proFX") ? "開啟" : "關閉"
            setNotice("FluidSynth ProFX 已\(state)（已寫入設定）", session: session)
        } catch {
            setNotice("套用失敗：\(error.localizedDescription)", error: true, session: session)
            await refreshFluid(session: session)
        }
    }

    private func toggleFluidGUMapping(session: Session) async {
        guard !fluid.isEmpty else { return }
        do {
            let dict = try await callDict(["synth", "fluidsynth", "gu-mapping", "toggle"])
            if !dict.isEmpty { fluid = dict }
            let state = flag(fluid, "generalUserMapping") ? "開啟" : "關閉"
            setNotice("GeneralUser 專屬對應已\(state)（已寫入設定）", session: session)
        } catch {
            setNotice("套用失敗：\(error.localizedDescription)", error: true, session: session)
            await refreshFluid(session: session)
        }
    }

    private func toggleFluidQuality(session: Session) async {
        guard !fluid.isEmpty else { return }
        do {
            let dict = try await callDict(["synth", "fluidsynth", "quality", "toggle"])
            if !dict.isEmpty { fluid = dict }
            let state = fluidQualityLabel(fluid)
            setNotice("FluidSynth 音質已設為\(state)（已寫入設定）", session: session)
        } catch {
            setNotice("套用失敗：\(error.localizedDescription)", error: true, session: session)
            await refreshFluid(session: session)
        }
    }

    private func applyFM(_ args: [String], _ success: String, session: Session) async {
        do {
            let dict = try await callDict(args)
            if !dict.isEmpty {
                fm = dict
                fmBankDraft = str(fm, "bankPath")
            }
            setNotice(success, session: session)
        } catch {
            setNotice("套用失敗：\(error.localizedDescription)", error: true, session: session)
            await refreshFM(session: session)
        }
    }

    private func toggleFMMode(session: Session) async {
        guard !fm.isEmpty else { return }
        let next = str(fm, "mode") == "professional" ? "original" : "professional"
        await applyFM(
            ["synth", "fm", "mode", next],
            "FM 模式已切換為\(fmModeLabel(next))（已寫入設定）", session: session)
    }

    private func resetFMBank(session: Session) async {
        guard !fm.isEmpty else { return }
        await applyFM(
            ["synth", "fm", "bank", "reset"],
            "FM 音色庫已重置為內建 DMXOPL3（已寫入設定）", session: session)
    }

    /// Commits the edited bank path (one argv element, spaces intact).
    /// Returns true when editing ended; on failure editing stays open.
    private func commitFMBank(session: Session) async -> Bool {
        let path = fmBankDraft.trimmingCharacters(in: .whitespaces)
        fmBankDraft = path
        do {
            let dict = try await callDict(["synth", "fm", "bank", path])
            if !dict.isEmpty {
                fm = dict
                fmBankDraft = str(fm, "bankPath")
                if fmBankDraft.isEmpty { fmBankDraft = path }
            }
            editingID = nil
            editingBackup = ""
            setNotice("FM 音色庫已套用（已寫入設定）：\(path)", session: session)
            return true
        } catch {
            setNotice(
                "套用 FM 音色庫失敗：\(error.localizedDescription)", error: true,
                session: session)
            return false
        }
    }

    private func refreshStage(session: Session, announce: Bool) async {
        do {
            stage = try await callDict(["soundstage", "status"])
            guard stage["reverbMix"] != nil else {
                stage = [:]
                setNotice("目前的播放器不支援新版音場，請更新播放器", error: true, session: session)
                return
            }
            if announce {
                setNotice("已重新整理 SoundStage 狀態", session: session)
            }
        } catch {
            stage = [:]
            if announce {
                setNotice(
                    "音場狀態：\(error.localizedDescription)", error: true, session: session)
            }
        }
    }

    private func refreshJobs(session: Session, announce: Bool) async {
        let keepJobID = selectedJobID(session: session)
        do {
            let dict = try await callDict(["export", "jobs"])
            if let rows = dict["jobs"] as? [Row] {
                jobs = rows
            } else if let array = dict["jobs"] as? [Any] {
                jobs = array.compactMap { $0 as? Row }
            }
            if let keepJobID,
                let index = jobs.firstIndex(where: { str($0, "id") == keepJobID })
            {
                selected = settingsItemCount + index
            }
            if announce {
                setNotice("已重新整理匯出工作（共 \(jobs.count) 項）", session: session)
            }
        } catch {
            if announce {
                setNotice("匯出工作：\(error.localizedDescription)", error: true, session: session)
            }
        }
    }

    /// Real job-status refresh while the export overlay is open; the
    /// main loop redraws on its own tick, this only keeps data fresh.
    private func startPolling(session: Session) {
        pollTask?.cancel()
        pollTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard let self, !Task.isCancelled, self.active, self.mode == .export else { break }
                await self.refreshJobs(session: session, announce: false)
            }
        }
    }

    // MARK: - Activation / adjustment

    private func activateSelected(session: Session) async {
        guard let item = selectedItem(session: session) else { return }
        switch mode {
        case .skip:
            if item.id == "threshold", !skipDraft.isEmpty {
                await setSkipThreshold(Int(skipDraft) ?? 0, session: session)
            } else if item.id == "threshold" {
                selected = 0
            } else {
                await session.execute([
                    "skip-short", flag(session.shortSkip, "enabled") ? "off" : "on",
                ])
            }
        case .synth:
            if item.id == "fm:mode" {
                await toggleFMMode(session: session)
            } else if item.id == "fmBank" {
                beginEditing(item.id)
            } else if item.id == "fm:resetBank" {
                await resetFMBank(session: session)
            } else if item.id == "fluidProFX" {
                await toggleFluidProFX(session: session)
            } else if item.id == "fluidGUMapping" {
                await toggleFluidGUMapping(session: session)
            } else if item.id == "fluidQuality" {
                await toggleFluidQuality(session: session)
            } else if item.id.hasPrefix("synth:") {
                await applySynth(String(item.id.dropFirst(6)), session: session)
            }
        case .soundstage:
            await activateSoundStageItem(item.id, session: session)
        case .export:
            if item.id == "start" {
                await startExport(session: session)
            } else if item.id.hasPrefix("job:") {
                await refreshOneJob(String(item.id.dropFirst(4)), session: session)
            } else if Self.textFields.contains(item.id) {
                beginEditing(item.id)
            } else {
                await adjustExportItem(item.id, by: 1, session: session)
            }
        }
    }

    private func adjustSelected(by direction: Int, session: Session) async {
        guard let item = selectedItem(session: session) else { return }
        switch mode {
        case .skip:
            if item.id == "threshold" {
                let seconds = Int(skipDraft) ?? Int(num(session.shortSkip, "thresholdSeconds"))
                await setSkipThreshold(seconds + direction, session: session)
            } else {
                await session.execute(["skip-short", direction > 0 ? "on" : "off"])
            }
        case .synth:
            if item.id == "fm:mode" {
                await toggleFMMode(session: session)
            } else if item.id == "fmBank" {
                beginEditing(item.id)
            } else if item.id == "fm:resetBank" {
                if direction > 0 { await resetFMBank(session: session) }
            } else if item.id == "fluidProFX" {
                await toggleFluidProFX(session: session)
            } else if item.id == "fluidGUMapping" {
                await toggleFluidGUMapping(session: session)
            } else if item.id == "fluidQuality" {
                await toggleFluidQuality(session: session)
            } else {
                moveSelection(by: direction, session: session)
            }
        case .soundstage:
            await adjustSoundStageItem(item.id, by: direction, session: session)
        case .export:
            if Self.textFields.contains(item.id) {
                beginEditing(item.id)
            } else if item.id != "start", !item.id.hasPrefix("job:") {
                await adjustExportItem(item.id, by: direction, session: session)
            }
        }
    }

    // MARK: Short tracks

    private func setSkipThreshold(_ seconds: Int, session: Session) async {
        let low = Int(num(session.shortSkip, "minSeconds"))
        let high = Int(num(session.shortSkip, "maxSeconds"))
        guard seconds >= low, seconds <= high else {
            setNotice("請輸入 \(low) 到 \(high) 秒", error: true, session: session)
            return
        }
        skipDraft = ""
        notice = ""
        await session.execute(["skip-short", "--threshold", String(seconds)])
    }

    // MARK: Synth

    private func applySynth(_ id: String, session: Session) async {
        guard !id.isEmpty else { return }
        do {
            let status = try await callDict(["synth", "use", id])
            if status["state"] != nil { session.status = status }
            await session.updateStatus()
            await refreshSynthRows(session: session, announce: false)
            await refreshFM(session: session)
            await refreshFluid(session: session)
            if let index = synthRows.firstIndex(where: { str($0, "id") == id }) {
                selected = index
            }
            let name = synthRows.first(where: { str($0, "id") == id }).map { str($0, "name") } ?? id
            setNotice("已切換合成器：\(name)（僅本次工作階段）", session: session)
        } catch {
            setNotice("切換合成器失敗：\(error.localizedDescription)", error: true, session: session)
        }
    }

    // MARK: SoundStage

    private func applyStage(_ args: [String], _ success: String, session: Session) async {
        do {
            let dict = try await callDict(args)
            if !dict.isEmpty { stage = dict }
            setNotice(success, session: session)
        } catch {
            setNotice("套用失敗：\(error.localizedDescription)", error: true, session: session)
        }
    }

    private func clampedGain(_ value: Double) -> Double {
        min(12, max(-12, value == 0 ? 0 : value))
    }

    private func activateSoundStageItem(_ id: String, session: Session) async {
        if id == "reset" {
            await confirmStageReset(session: session)
            return
        }
        await adjustSoundStageItem(id, by: 1, session: session)
    }

    private func adjustSoundStageItem(_ id: String, by direction: Int, session: Session) async {
        let step = Double(direction)
        switch id {
        case "reset":
            if direction > 0 { await confirmStageReset(session: session) }
        case "reverbMix":
            let value = min(1, max(0, num(stage, "reverbMix") + step * 0.05))
            await applyStage(
                ["soundstage", "reverb-mix", fmt(value, 2)],
                "殘響混合比例已調整為 \(fmt(value * 100, 0))%", session: session)
        case "stereoWidth":
            let value = min(2, max(0, num(stage, "stereoWidth") + step * 0.05))
            await applyStage(
                ["soundstage", "stereo-width", fmt(value, 2)],
                "立體聲寬度已調整為 \(fmt(value, 2))", session: session)
        case "crossfeed":
            await applyStage(["soundstage", "crossfeed", "toggle"], "耳機交叉饋送已切換", session: session)
        default:
            if id.hasPrefix("band"), let band = Int(id.dropFirst(4)) {
                let gains = doubleArray(stage, "eqBands")
                let current = band < gains.count ? gains[band] : 0
                let value = clampedGain(current + step * 0.5)
                await applyStage(
                    ["soundstage", "eq-band", "\(band + 1)", fmt(value, 1)],
                    "\(bandTitles()[band]) EQ 已調整為 \(fmt(value, 1)) dB", session: session)
            }
        }
    }

    private func confirmStageReset(session: Session) async {
        close()
        await session.confirm(["soundstage", "reset"], "將音場恢復為預設值並儲存")
    }

    // MARK: Export

    private var settingsItemCount: Int { 11 }  // fields rows before job rows

    private var currentFormat: String { Self.formats[formatIndex] }

    private var bitDepthApplicable: Bool {
        ["wav", "flac", "alac", "aiff"].contains(currentFormat)
    }

    private var bitrateApplicable: Bool {
        currentFormat == "m4a" || currentFormat == "mp4"
    }

    private var bitDepthValid: Bool {
        let depth = Self.bitDepths[bitDepthIndex]
        if depth != "float" { return true }
        return currentFormat == "wav" || currentFormat == "aiff"
    }

    private func libraryTrackRow(session: Session) -> Row? {
        session.selectedLibraryTrack
    }

    private func playlistReference(session: Session) -> (id: String, name: String)? {
        session.selectedPlaylist
    }

    private func scopeDetail(session: Session) -> String {
        switch scope {
        case .current:
            if flag(session.status, "hasSong") {
                let title = str(session.status, "title")
                return title.isEmpty ? "已載入歌曲" : title
            }
            return "尚無目前歌曲"
        case .queue:
            let count =
                session.queueRows.isEmpty
                ? Int(num(session.status, "queueCount"))
                : session.queueRows.count
            return "\(count) 首"
        case .library:
            return "\(session.libraryRows.count) 首"
        case .track:
            guard let row = libraryTrackRow(session: session) else { return "曲庫尚無資料" }
            let title = str(row, "title")
            return title.isEmpty ? str(row, "id") : title
        case .playlist:
            guard let ref = playlistReference(session: session) else { return "尚無播放清單" }
            return ref.name.isEmpty ? ref.id : ref.name
        }
    }

    private func adjustExportItem(_ id: String, by direction: Int, session: Session) async {
        switch id {
        case "scope":
            let all = ExportScope.allCases
            let next = ((scope.rawValue + direction) % all.count + all.count) % all.count
            scope = all[next]
        case "format":
            formatIndex =
                ((formatIndex + direction) % Self.formats.count + Self.formats.count)
                % Self.formats.count
        case "bitDepth":
            bitDepthIndex =
                ((bitDepthIndex + direction) % Self.bitDepths.count + Self.bitDepths.count)
                % Self.bitDepths.count
            bitDepthTouched = true
        case "bitrate":
            bitrateIndex =
                ((bitrateIndex + direction) % Self.bitrates.count + Self.bitrates.count)
                % Self.bitrates.count
            bitrateTouched = true
        case "resolution":
            resolutionIndex =
                ((resolutionIndex + direction) % Self.resolutions.count + Self.resolutions.count)
                % Self.resolutions.count
            resolutionTouched = true
        case "applyPerf":
            applyIndex =
                ((applyIndex + direction) % Self.applyLabels.count + Self.applyLabels.count)
                % Self.applyLabels.count
        default:
            break
        }
    }

    private func startExport(session: Session) async {
        let output = outputPath.trimmingCharacters(in: .whitespaces)
        guard !output.isEmpty else {
            setNotice("請先輸入輸出路徑", error: true, session: session)
            if let index = currentItems(session: session).firstIndex(where: { $0.id == "output" }) {
                selected = index
            }
            beginEditing("output")
            return
        }
        guard let rounds = Int(roundsText.trimmingCharacters(in: .whitespaces)),
            (1...99).contains(rounds)
        else {
            setNotice("迴圈次數必須是 1 到 99 的整數", error: true, session: session)
            return
        }
        guard let fade = Double(fadeText.trimmingCharacters(in: .whitespaces)),
            fade.isFinite, fade >= 0
        else {
            setNotice("淡出秒數必須是不小於 0 的數字", error: true, session: session)
            return
        }
        guard let limit = Double(limitText.trimmingCharacters(in: .whitespaces)),
            limit.isFinite, limit >= 0
        else {
            setNotice("長度上限必須是不小於 0 的數字（0 表示不限制）", error: true, session: session)
            return
        }

        var args: [String]
        switch scope {
        case .current:
            args = ["export", "current"]
        case .queue:
            args = ["export", "queue"]
        case .library:
            args = ["export", "library"]
        case .track:
            guard let row = libraryTrackRow(session: session), !str(row, "id").isEmpty else {
                setNotice("請先在曲庫選擇一首要匯出的曲目", error: true, session: session)
                return
            }
            args = ["export", "track", str(row, "id")]
        case .playlist:
            guard let ref = playlistReference(session: session) else {
                setNotice("請先選擇一張播放清單", error: true, session: session)
                return
            }
            args = ["export", "playlist", ref.id]
        }
        args += [
            "--output", output, "--format", currentFormat, "--rounds", "\(rounds)", "--fade",
            trimNumber(fade),
        ]
        if limit > 0 { args += ["--limit", trimNumber(limit)] }
        if bitDepthTouched {
            guard bitDepthApplicable, bitDepthValid else {
                setNotice(
                    "位元深度 \(Self.bitDepths[bitDepthIndex]) 不適用於 \(currentFormat.uppercased()) 格式",
                    error: true, session: session)
                return
            }
            args += ["--bit-depth", Self.bitDepths[bitDepthIndex]]
        }
        if bitrateApplicable, bitrateTouched {
            args += ["--bitrate", Self.bitrates[bitrateIndex]]
        }
        if currentFormat == "mp4", resolutionTouched {
            args += ["--resolution", Self.resolutions[resolutionIndex]]
        }
        if applyIndex == 1 {
            args += ["--apply-current-performance"]
        } else if applyIndex == 2 {
            args += ["--no-apply-current-performance"]
        }
        RMP.resolvePaths(&args)
        do {
            let job = try await callDict(args)
            let jobID = str(job, "id")
            await refreshJobs(session: session, announce: false)
            if !jobID.isEmpty,
                let index = jobs.firstIndex(where: { str($0, "id") == jobID })
            {
                selected = settingsItemCount + index
            }
            let state = jobStateLabel(str(job, "state"))
            setNotice("已建立匯出工作（\(state)）：\(str(job, "output"))", session: session)
            startPolling(session: session)
        } catch {
            setNotice("建立匯出工作失敗：\(error.localizedDescription)", error: true, session: session)
        }
    }

    private func refreshOneJob(_ id: String, session: Session) async {
        guard !id.isEmpty else { return }
        do {
            let job = try await callDict(["export", "status", id])
            if let index = jobs.firstIndex(where: { str($0, "id") == id }) {
                jobs[index] = job
            }
            let errorText = str(job, "error")
            setNotice(
                "工作狀態：\(jobStateLabel(str(job, "state")))"
                    + (errorText.isEmpty ? "" : "（\(errorText)）"),
                error: !errorText.isEmpty, session: session)
        } catch {
            setNotice("查詢工作狀態失敗：\(error.localizedDescription)", error: true, session: session)
        }
    }

    private func cancelSelectedJob(session: Session) async {
        guard let id = selectedJobID(session: session) else {
            setNotice("請先選擇一項匯出工作", error: true, session: session)
            return
        }
        guard let job = jobs.first(where: { str($0, "id") == id }) else { return }
        let state = str(job, "state")
        guard state == "queued" || state == "running" else {
            setNotice("這項匯出工作已經結束", error: true, session: session)
            return
        }
        close()
        await session.confirm(["export", "cancel", id], "取消匯出工作")
    }

    // MARK: - Item builders

    private func currentItems(session: Session) -> [OverlayItem] {
        switch mode {
        case .skip:
            skipItems(session.shortSkip)
        case .synth: synthItems()
        case .soundstage: soundStageItems()
        case .export: exportItems(session: session)
        }
    }

    private func skipItems(_ skip: Row) -> [OverlayItem] {
        guard !skip.isEmpty else { return [] }
        let seconds = skipDraft.isEmpty ? "\(Int(num(skip, "thresholdSeconds")))" : skipDraft + "▏"
        return [
            OverlayItem(id: "enabled", label: "跳過短曲", value: onOff(flag(skip, "enabled"))),
            OverlayItem(id: "threshold", label: "曲長上限", value: "≤ \(seconds) 秒"),
        ]
    }

    private func synthItems() -> [OverlayItem] {
        var items = synthRows.enumerated().map { index, row in
            let id = str(row, "id")
            var value = ""
            if flag(row, "selected") { value += "已選擇" }
            if flag(row, "active") {
                value += value.isEmpty ? "實際發聲中" : " · 實際發聲中"
            }
            let name = str(row, "name")
            let label = id == "automatic" ? "自動" : (name.isEmpty ? id : name)
            let title = index < 6 ? "[\(index)] \(label)" : label
            return OverlayItem(id: "synth:" + id, label: title, value: value)
        }
        if !fm.isEmpty {
            let modeValue = fmModeLabel(str(fm, "mode"))
            items.append(OverlayItem(id: "fm:mode", label: "FM 模式", value: modeValue))
            let bankValue: String
            if editingID == "fmBank" {
                bankValue = fmBankDraft + "▏"
            } else if fmBankDraft.isEmpty {
                bankValue = "內建 DMXOPL3"
            } else {
                bankValue = fmBankDraft
            }
            items.append(OverlayItem(id: "fmBank", label: "FM 音色庫", value: bankValue))
            items.append(
                OverlayItem(id: "fm:resetBank", label: "重置 FM 音色庫", value: "內建 DMXOPL3"))
        }
        if !fluid.isEmpty {
            items.append(
                OverlayItem(
                    id: "fluidProFX", label: "FluidSynth ProFX（實驗性）[p]",
                    value: flag(fluid, "proFX") ? "開啟" : "關閉"))
            items.append(
                OverlayItem(
                    id: "fluidGUMapping", label: "GeneralUser 專屬對應（實驗性）[u]",
                    value: flag(fluid, "generalUserMapping") ? "開啟" : "關閉"))
            items.append(
                OverlayItem(
                    id: "fluidQuality", label: "FluidSynth 音質 [q]",
                    value: fluidQualityLabel(fluid)))
        }
        return items
    }

    private func fluidQualityLabel(_ dict: [String: Any]) -> String {
        (dict["quality"] as? String) == "high" ? "高音質" : "一般"
    }

    private func fmModeLabel(_ token: String) -> String {
        switch token {
        case "original": "原版"
        case "professional": "專業版"
        default: token.isEmpty ? "—" : token
        }
    }

    private func doubleValue(_ value: Any) -> Double {
        if let number = value as? NSNumber { return number.doubleValue }
        if let double = value as? Double { return double }
        if let int = value as? Int { return Double(int) }
        return Double("\(value)") ?? 0
    }

    private func doubleArray(_ row: Row, _ key: String) -> [Double] {
        if let array = row[key] as? [Any] { return array.map(doubleValue) }
        if let array = row[key] as? [Double] { return array }
        return []
    }

    private func bandTitles() -> [String] {
        if let titles = stage["bandTitles"] as? [String], titles.count == 10 { return titles }
        return (1...10).map { "#\($0)" }
    }

    private func onOff(_ on: Bool) -> String { on ? "開啟" : "關閉" }

    private func soundStageItems() -> [OverlayItem] {
        guard !stage.isEmpty else { return [] }
        let gains = doubleArray(stage, "eqBands")
        let titles = bandTitles()
        var items: [OverlayItem] = [
            OverlayItem(
                id: "reverbMix", label: "殘響混合比例",
                value: "\(fmt(num(stage, "reverbMix") * 100, 0))%"),
            OverlayItem(
                id: "stereoWidth", label: "立體聲寬度",
                value: fmt(num(stage, "stereoWidth"), 2)),
            OverlayItem(
                id: "crossfeed", label: "耳機交叉饋送",
                value: onOff(flag(stage, "headphoneCrossfeed"))),
        ]
        for band in 0..<10 {
            let gain = band < gains.count ? gains[band] : 0
            items.append(
                OverlayItem(
                    id: "band\(band)", label: "EQ \(titles[band])",
                    value: "\(fmt(gain, 1)) dB"))
        }
        items.append(OverlayItem(id: "reset", label: "恢復預設值", value: "重設並儲存音場設定"))
        return items
    }

    private func exportItems(session: Session) -> [OverlayItem] {
        let limitValue = Double(limitText)
        let outputDisplay =
            editingID == "output"
            ? outputPath + "▌"
            : (outputPath.isEmpty ? "（尚未輸入）" : outputPath)
        var items: [OverlayItem] = [
            OverlayItem(id: "scope", label: "匯出範圍", value: scopeDetail(session: session)),
            OverlayItem(id: "output", label: "輸出路徑", value: outputDisplay),
            OverlayItem(
                id: "format", label: "格式", value: currentFormat.uppercased()),
            OverlayItem(id: "rounds", label: "迴圈次數", value: "\(roundsText) 次"),
            OverlayItem(id: "fade", label: "淡出秒數", value: "\(fadeText) 秒"),
            OverlayItem(
                id: "limit", label: "長度上限",
                value: (limitValue ?? 0) > 0 ? "\(limitText) 秒" : "不限制"),
            OverlayItem(
                id: "bitDepth", label: "位元深度",
                value: bitDepthValue()),
            OverlayItem(
                id: "bitrate", label: "位元率", value: bitrateValue()),
            OverlayItem(
                id: "applyPerf", label: "套用目前演奏設定",
                value: Self.applyLabels[applyIndex]),
            OverlayItem(
                id: "resolution", label: "影片解析度",
                value: currentFormat == "mp4"
                    ? Self.resolutions[resolutionIndex] + (resolutionTouched ? "" : "（預設）")
                    : "僅 MP4 格式"),
            OverlayItem(id: "start", label: "開始匯出", value: "建立工作"),
        ]
        for job in jobs {
            items.append(jobItem(job))
        }
        return items
    }

    private func bitDepthValue() -> String {
        guard bitDepthApplicable else { return "僅無損格式" }
        var value = bitDepthTouched ? Self.bitDepths[bitDepthIndex] : "24（預設）"
        if bitDepthTouched, !bitDepthValid { value += "（不支援）" }
        return value
    }

    private func bitrateValue() -> String {
        guard bitrateApplicable else { return "僅 AAC／MP4 格式" }
        return bitrateTouched
            ? "\(Self.bitrates[bitrateIndex]) kbps"
            : "256 kbps（預設）"
    }

    private func jobItem(_ job: Row) -> OverlayItem {
        let state = str(job, "state")
        let percent = Int((min(1, max(0, num(job, "progress"))) * 100).rounded())
        let format = str(job, "format")
        let done = Int(num(job, "completed"))
        let total = Int(num(job, "total"))
        let errorText = str(job, "error")
        var value = "\(jobStateLabel(state)) \(percent)%"
        if !format.isEmpty { value += " · \(format.uppercased())" }
        if total > 0 { value += " · \(done)/\(total)" }
        let output = str(job, "output")
        if !output.isEmpty {
            value += " · " + truncate((output as NSString).lastPathComponent, limit: 28)
        }
        let shortID = String(str(job, "id").prefix(8))
        let label =
            errorText.isEmpty
            ? "工作 \(shortID)"
            : "工作 \(shortID)（\(truncate(errorText, limit: 20)))"
        return OverlayItem(id: "job:" + str(job, "id"), label: label, value: value)
    }

    // MARK: - Drawing

    func draw(_ box: Box, session: Session) {
        guard box.w > 0, box.h > 0 else { return }
        let items = currentItems(session: session)
        if selected >= items.count { selected = max(0, items.count - 1) }

        let title: String
        let info: String
        switch mode {
        case .skip:
            title = "跳過短曲 · 手動選曲仍會播放"
            let scope = ["session": "本次播放", "playlist": "播放清單", "system": "系統預設"]
            info = "目前依據：\(scope[str(session.shortSkip, "scope")] ?? "—") · 調整只在本次工作階段有效"
        case .synth:
            title = "合成器（音色後端）"
            let selection = str(session.status, "backend")
            let backend =
                selection == "automatic"
                ? "自動"
                : synthRows.first { str($0, "id") == selection }.map { str($0, "name") }
                    ?? sourceLabel(selection)
            let activeBackend = sourceLabel(str(session.status, "activeBackend"))
            info =
                "目前選擇：\(backend.isEmpty ? "—" : backend)"
                + " · 實際發聲：\(activeBackend.isEmpty ? "—" : activeBackend)"
                + (fm.isEmpty ? " · 僅本次工作階段" : " · 音源僅限本次，FM 模式與音色庫會儲存")
        case .soundstage:
            title = "音場"
            info =
                stage.isEmpty
                ? "尚未載入，按 r 重新整理"
                : "效果：\(onOff(flag(stage, "enabled"))) · 調整會自動儲存"
        case .export:
            title = "匯出"
            let running = jobs.filter {
                let state = str($0, "state")
                return state == "running" || state == "queued"
            }.count
            info = "範圍：\(scope.label) · 工作 \(jobs.count) 項，進行中 \(running) 項"
        }
        session.put(box.x, box.y, title, .accent, width: box.w, bold: true)
        if box.h > 1 {
            session.put(box.x, box.y + 1, info, .muted, width: box.w)
        }
        if box.h > 2, !notice.isEmpty {
            session.put(
                box.x, box.y + 2, notice, noticeIsError ? .red : .green, width: box.w)
        }

        let footerY = box.bottom - 1
        let listTop = box.y + headerRows
        let avail = max(0, footerY - listTop)
        if avail > 0 {
            if items.isEmpty {
                session.put(
                    box.x, listTop, "尚無資料，按 r 重新整理", .muted, width: box.w)
                scrollOffset = 0
            } else {
                if selected < scrollOffset { scrollOffset = selected }
                if selected >= scrollOffset + avail {
                    scrollOffset = selected - avail + 1
                }
                scrollOffset = min(max(0, scrollOffset), max(0, items.count - avail))
                for row in 0..<avail {
                    let index = scrollOffset + row
                    guard items.indices.contains(index) else { break }
                    let item = items[index]
                    let isSelected = index == selected
                    let prefix = isSelected ? "▸ " : "  "
                    let text =
                        prefix
                        + pad(item.label, to: 18)
                        + "  "
                        + item.value
                    let ink: Ink =
                        isSelected
                        ? .accent
                        : (item.id == "start" ? .green : .normal)
                    session.put(
                        box.x, listTop + row, text, ink, width: box.w,
                        bold: isSelected, inverse: isSelected)
                }
            }
        }
        if box.h > headerRows {
            session.put(box.x, footerY, hints(), .muted, width: box.w)
        }
    }

    private func hints() -> String {
        if editingID != nil {
            return editingID == "fmBank"
                ? "輸入絕對路徑（可含空白）· Enter 套用 · Tab 套用 · Esc 取消 · Backspace 刪除"
                : "Enter 確認 · Esc 取消 · Backspace 刪除 · Tab 下一欄"
        }
        switch mode {
        case .skip:
            return "↑↓ 選擇 · ←→ 調整 · 數字輸入秒數 · Enter 套用 · Esc 返回"
        case .synth:
            let fluidHint = fluid.isEmpty ? "" : " · [p] ProFX · [u] GU對應"
            return (fm.isEmpty
                ? "0–5 直切 · ↑↓ 選擇 · Enter 使用 · r 重新整理 · Esc 關閉"
                : "0–5 直切 · ↑↓ 選擇 · Enter 套用 · m FM 模式 · b 音色庫 · x 重置 · r 更新 · Esc 關閉")
                + fluidHint
        case .soundstage:
            return "↑↓ 選擇 · ←→ 調整 · Enter 切換或增加 · r 重新整理 · Esc 關閉"
        case .export:
            return "↑↓ 選擇 · ←→ 切換 · Enter 編輯／開始 · Tab 下一欄 · c 取消所選工作 · r 重新整理 · Esc 關閉"
        }
    }

    // MARK: - Small helpers

    private func fmt(_ value: Double, _ places: Int) -> String {
        let value = value == 0 ? 0 : value
        return String(format: "%.\(places)f", value)
    }

    private func trimNumber(_ value: Double) -> String {
        if value == value.rounded(), abs(value) < 1e15 {
            return "\(Int(value))"
        }
        return "\(value)"
    }

    private func truncate(_ text: String, limit: Int) -> String {
        guard text.count > limit else { return text }
        return String(text.prefix(limit)) + "…"
    }

    /// Approximate display width: wide (CJK/fullwidth) scalars count 2,
    /// combining/control scalars count 0.
    private func displayWidth(_ text: String) -> Int {
        var width = 0
        for scalar in text.unicodeScalars {
            switch scalar.value {
            case 0..<0x20, 0x0300...0x036F, 0x200B...0x200F, 0xFE00...0xFE0F:
                break
            case 0x1100...0x115F, 0x2E80...0x9FFF, 0xA000...0xA4CF,
                0xAC00...0xD7A3, 0xF900...0xFAFF, 0xFE30...0xFE6F,
                0xFF00...0xFF60, 0xFFE0...0xFFE6, 0x1F300...0x1FAFF,
                0x20000...0x3FFFF:
                width += 2
            default:
                width += 1
            }
        }
        return width
    }

    private func pad(_ text: String, to width: Int) -> String {
        let missing = width - displayWidth(text)
        guard missing > 0 else { return text }
        return text + String(repeating: " ", count: missing)
    }

    private func jobStateLabel(_ state: String) -> String {
        switch state {
        case "queued": "排隊中"
        case "running": "執行中"
        case "completed": "已完成"
        case "failed": "失敗"
        case "cancelled": "已取消"
        default: state.isEmpty ? "—" : state
        }
    }
}
