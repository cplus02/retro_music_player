// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import MidiEngineKit
import SwiftUI

/// Floating instrument inspector (I01–I09): one reused non-modal panel replaces
/// the docked channel strip. Content reads only the existing telemetry
/// snapshot via the view model; fields the snapshot does not carry are
/// listed per-field as 未回報 with the reason, never guessed.

enum InspectorTab: String, CaseIterable {
    case overview, performance, effects, source

    var title: String {
        switch self {
        case .overview: L10n.tr("insp.tab.overview")
        case .performance: L10n.tr("insp.tab.performance")
        case .effects: L10n.tr("insp.tab.effects")
        case .source: L10n.tr("insp.tab.source")
        }
    }
}

enum InspectorStatus: Equatable {
    case requested, applied, approximate, unsupported, unreported, notApplicable

    var text: String {
        switch self {
        case .requested: L10n.tr("insp.status.requested")
        case .applied: L10n.tr("insp.status.applied")
        case .approximate: L10n.tr("insp.status.approximate")
        case .unsupported: L10n.tr("insp.status.unsupported")
        case .unreported: L10n.tr("insp.status.unreported")
        case .notApplicable: L10n.tr("insp.status.notApplicable")
        }
    }

    var color: Color {
        switch self {
        case .requested: .secondary
        case .applied: .green
        case .approximate: DesignTokens.accentAmber
        case .unsupported: .red
        case .unreported: .secondary
        case .notApplicable: .secondary.opacity(0.7)
        }
    }
}

struct InspectorRowData: Identifiable {
    let label: String
    let value: String
    let status: InspectorStatus?
    let note: String?
    var id: String { label }
    var height: CGFloat { note == nil ? 20 : 36 }
}

struct InspectorSectionData: Identifiable {
    let title: String?
    let rows: [InspectorRowData]
    let footnote: String?
    var id: String { title ?? "main" }
}

/// What the score view hands the panel: the selected row plus where it and
/// the last row sit on screen, so placement can avoid both.
struct InstrumentTarget {
    let row: ScoreLayoutModel.Row
    var nameFallback: String {
        row.part?.presetName ?? DesignTokens.Copy.unknownValue
    }
}

struct InspectorAnchor {
    var windowFrame: NSRect
    var visibleFrame: NSRect
    var rowRect: NSRect
    var lastRowRect: NSRect?
}

@MainActor @Observable final class InstrumentSession {
    var staffID: StaffID?
    var row: ScoreLayoutModel.Row?
    var key: DestinationKey?
    var nameFallback = ""
    var tab: InspectorTab = .overview
    var closeAction: (() -> Void)?
    var tabChangeAction: (() -> Void)?
}

private final class InspectorPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

@MainActor final class InstrumentPanelController {
    static let panelWidth: CGFloat = 340

    private let session = InstrumentSession()
    private var panel: InspectorPanel?
    private weak var vmRef: PlayerViewModel?

    /// Set by the score view: clears its selection, which dismisses us.
    var onCloseSelection: (() -> Void)?

    var isVisible: Bool { panel?.isVisible ?? false }
    var currentStaffID: StaffID? { session.staffID }

    func present(vm: PlayerViewModel, target: InstrumentTarget, anchor: InspectorAnchor) {
        vmRef = vm
        apply(target: target)
        if panel == nil { makePanel(vm: vm) }
        session.closeAction = { [weak self] in self?.onCloseSelection?() }
        guard let panel else { return }
        panel.title = target.row.id.label
        let size = NSSize(width: Self.panelWidth, height: idealHeight())
        let frame = Self.placement(
            panelSize: size, windowFrame: anchor.windowFrame,
            visibleFrame: anchor.visibleFrame, rowRect: anchor.rowRect,
            lastRowRect: anchor.lastRowRect)
        panel.setFrame(frame, display: true)
        panel.orderFront(nil)
    }

    /// Same selection, refreshed row (layout rebuild / backend switch):
    /// content follows, window and tab stay put.
    func retarget(_ target: InstrumentTarget) {
        apply(target: target)
        panel?.title = target.row.id.label
    }

    func dismiss() {
        panel?.orderOut(nil)
        session.tab = .overview
        session.staffID = nil
        session.row = nil
        session.key = nil
    }

    /// Recompute height for the current tab, keeping the top-left corner.
    func refit() {
        guard let panel, panel.isVisible else { return }
        let size = NSSize(width: panel.frame.width, height: idealHeight())
        let visible = panel.screen?.visibleFrame ?? NSScreen.main?.visibleFrame ?? panel.frame
        let h = min(size.height, max(160, visible.height - 16))
        var origin = panel.frame.origin
        origin.y = panel.frame.maxY - h
        origin.y = min(max(origin.y, visible.minY + 8), visible.maxY - h - 8)
        origin.x = min(max(origin.x, visible.minX + 8), visible.maxX - panel.frame.width - 8)
        panel.setFrame(
            NSRect(x: origin.x, y: origin.y, width: panel.frame.width, height: h),
            display: true)
    }

    private func apply(target: InstrumentTarget) {
        session.staffID = target.row.id
        session.row = target.row
        session.key = target.row.key
        session.nameFallback = target.nameFallback
    }

    private func idealHeight() -> CGFloat {
        guard let vmRef, session.staffID != nil else { return 300 }
        return InstrumentInspectorView.idealHeight(
            sections: InstrumentInspectorView.sections(tab: session.tab, vm: vmRef, session: session))
    }

    private func makePanel(vm: PlayerViewModel) {
        let panel = InspectorPanel(
            contentRect: NSRect(x: 0, y: 0, width: Self.panelWidth, height: 300),
            styleMask: [.titled, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        panel.level = .floating
        panel.titleVisibility = .visible
        let hosting = NSHostingView(
            rootView: InstrumentInspectorView().environment(vm).environment(session))
        panel.contentView = hosting
        session.tabChangeAction = { [weak self] in self?.refit() }
        self.panel = panel
    }

    /// Pure placement (AppKit coordinates, origin bottom-left): prefer
    /// outside the window on the visible screen, then inside above/below
    /// the selected row, never covering the selected or last row when a
    /// candidate avoids both, always clamped to the visible frame.
    static func placement(
        panelSize: CGSize, windowFrame: NSRect, visibleFrame: NSRect,
        rowRect: NSRect, lastRowRect: NSRect?
    ) -> NSRect {
        let w = min(panelSize.width, max(120, visibleFrame.width - 16))
        let h = min(panelSize.height, max(160, visibleFrame.height - 16))
        func clamped(_ x: CGFloat, _ y: CGFloat) -> NSRect {
            let cx = min(max(x, visibleFrame.minX + 8), visibleFrame.maxX - w - 8)
            let cy = min(max(y, visibleFrame.minY + 8), visibleFrame.maxY - h - 8)
            return NSRect(x: cx, y: cy, width: w, height: h)
        }
        let midY = rowRect.midY - h / 2
        let rightX = windowFrame.maxX + 8
        if rightX + w <= visibleFrame.maxX { return clamped(rightX, midY) }
        let leftX = windowFrame.minX - w - 8
        if leftX >= visibleFrame.minX { return clamped(leftX, midY) }
        let insideX = windowFrame.maxX - w - 8
        for y in [rowRect.maxY + 8, rowRect.minY - h - 8, midY] {
            let rect = clamped(insideX, y)
            if rect.intersects(rowRect) { continue }
            if let lastRowRect, rect.intersects(lastRowRect) { continue }
            return rect
        }
        return clamped(insideX, visibleFrame.maxY - h - 8)
    }
}

struct InstrumentInspectorView: View {
    @Environment(PlayerViewModel.self) private var vm
    @Environment(InstrumentSession.self) private var session

    var body: some View {
        let sections = Self.sections(tab: session.tab, vm: vm, session: session)
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text(session.staffID?.label ?? "")
                    .font(DesignTokens.auxFont.bold())
                Text(titleText)
                    .font(DesignTokens.bodyFont)
                    .lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 0)
                Text(Self.liveStateText(vm.transport.playbackState))
                    .font(DesignTokens.auxFont)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Button {
                    session.closeAction?()
                } label: {
                    Image(systemName: "xmark").accessibilityLabel(
                        L10n.tr("ui.8708454cb5"))
                }
                .buttonStyle(.plain)
                .help(L10n.tr("ui.8708454cb5"))
            }
            .frame(height: 22)
            Picker(
                "",
                selection: Binding(
                    get: { session.tab }, set: { session.tab = $0 })) {
                ForEach(InspectorTab.allCases, id: \.self) { tab in
                    Text(tab.title).tag(tab)
                }
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            .frame(height: 26)
            ScrollView(.vertical, showsIndicators: false) {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(sections) { section in
                        if let title = section.title {
                            Text(title)
                                .font(DesignTokens.auxFont.bold())
                                .foregroundStyle(.secondary)
                                .frame(height: 18, alignment: .leading)
                                .padding(.top, 6)
                        }
                        ForEach(section.rows) { row in
                            rowView(row)
                        }
                        if let footnote = section.footnote {
                            Text(footnote)
                                .font(DesignTokens.auxFont)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                                .padding(.top, 4)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(12)
        .frame(width: InstrumentPanelController.panelWidth, alignment: .topLeading)
        .onChange(of: session.tab) { _, _ in session.tabChangeAction?() }
    }

    private var titleText: String {
        guard let row = session.row else { return session.nameFallback }
        let live = Self.snapshot(
            in: vm.staffChannels, staffID: row.id, preferredKey: session.key)
        return Self.panelTitle(row: row, live: live, vm: vm)
    }

    private func rowView(_ row: InspectorRowData) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            HStack(spacing: 6) {
                Text(row.label)
                    .font(DesignTokens.auxFont)
                    .frame(width: 132, alignment: .leading)
                    .lineLimit(1).truncationMode(.tail)
                Text(row.value)
                    .font(DesignTokens.auxFont)
                    .monospacedDigit()
                    .lineLimit(1).truncationMode(.middle)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if let status = row.status {
                    Text(status.text)
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(status.color)
                        .lineLimit(1)
                }
            }
            if let note = row.note {
                Text(note)
                    .font(.system(size: 9.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
        }
        .frame(height: row.height, alignment: .topLeading)
    }

    // MARK: - Pure helpers (unit-tested)

    /// Resolve the live snapshot for a staff row: preferred destination key
    /// first, otherwise the (single-backend) entry for that port/channel.
    static func snapshot(
        in channels: [DestinationKey: ChannelTelemetrySnapshot],
        staffID: StaffID, preferredKey: DestinationKey?
    ) -> ChannelTelemetrySnapshot? {
        if let preferredKey, let hit = channels[preferredKey] { return hit }
        return channels.values
            .filter { $0.key.destPort == staffID.port && $0.key.destChannel == staffID.channel }
            .sorted { String(describing: $0.key.backend) < String(describing: $1.key.backend) }
            .first
    }

    static func liveStateText(_ state: MIDIPlayerState) -> String {
        switch state {
        case .playing: L10n.tr("insp.state.live")
        case .paused: L10n.tr("insp.state.paused")
        default: L10n.tr("insp.state.stopped")
        }
    }

    /// The standard the destination port actually sounds with. The port's
    /// effective standard (engine per-port report) always wins — a GM port
    /// must not read as GS just because the song carries GS elsewhere.
    /// Only with no port report do we fall back to the song standards:
    /// GS on any feeding port, else the destination port's own entry.
    static func resolvedFluidStandard(
        backend: BackendID?, effectiveStandard: MIDIStandard?,
        standards: [MIDIStandard], sourcePorts: [UInt8], destPort: UInt8
    ) -> MIDIStandard? {
        guard backend == .fluidsynth else { return nil }
        if let effectiveStandard { return effectiveStandard }
        let ports = sourcePorts.isEmpty ? [destPort] : sourcePorts
        if ports.contains(where: {
            standards.indices.contains(Int($0)) && standards[Int($0)] == .gs
        }) {
            return .gs
        }
        if standards.indices.contains(Int(destPort)) { return standards[Int(destPort)] }
        return ports.lazy
            .compactMap { standards.indices.contains(Int($0)) ? standards[Int($0)] : nil }
            .first
    }

    static func isGSFluid(
        backend: BackendID?, effectiveStandard: MIDIStandard?,
        standards: [MIDIStandard], sourcePorts: [UInt8], destPort: UInt8
    ) -> Bool {
        resolvedFluidStandard(
            backend: backend, effectiveStandard: effectiveStandard,
            standards: standards, sourcePorts: sourcePorts, destPort: destPort) == .gs
    }

    static func isGMFluid(
        backend: BackendID?, effectiveStandard: MIDIStandard?,
        standards: [MIDIStandard], sourcePorts: [UInt8], destPort: UInt8
    ) -> Bool {
        let resolved = resolvedFluidStandard(
            backend: backend, effectiveStandard: effectiveStandard,
            standards: standards, sourcePorts: sourcePorts, destPort: destPort)
        return resolved == .gm1 || resolved == .gm2
    }

    static func fallback(_ info: PresetFallbackInfo?) -> String? {
        guard let info,
            info.requestedCC0 ?? 0 != info.appliedBank || info.requestedCC32 ?? 0 != 0
                || info.requestedProgram != info.appliedProgram
        else { return nil }
        let msb = info.requestedCC0.map(String.init) ?? "–"
        let lsb = info.requestedCC32.map(String.init) ?? "–"
        return L10n.tr("ui.b1070f3c8f", "\(msb)", "\(lsb)", "\(info.appliedBank)")
    }

    static func routes(_ sources: [(port: UInt8, channel: UInt8)], to id: StaffID) -> String? {
        guard
            sources.count > 1
                || sources.contains(where: { $0.port != id.port || $0.channel != id.channel })
        else { return nil }
        return L10n.tr("ui.20430de88e")
            + sources.map { "P\(Int($0.port)+1) Ch \(Int($0.channel)+1)" }.joined(
                separator: L10n.tr("format.separator"))
    }

    static func fallbackKindText(_ kind: PresetFallbackInfo.Kind) -> String {
        switch kind {
        case .variationToCapital: L10n.tr("insp.fb.variationToCapital")
        case .staticTableRemap: L10n.tr("insp.fb.staticTableRemap")
        case .approxMapping: L10n.tr("insp.fb.approxMapping")
        case .kitToStandard: L10n.tr("insp.fb.kitToStandard")
        case .bankIgnored: L10n.tr("insp.fb.bankIgnored")
        }
    }

    static func fallbackKindStatus(_ kind: PresetFallbackInfo.Kind) -> InspectorStatus {
        kind == .bankIgnored ? .unsupported : .approximate
    }

    static func drumText(_ isDrum: Bool) -> String {
        isDrum ? L10n.tr("insp.value.drumKit") : L10n.tr("insp.value.melodic")
    }

    static func panText(_ v: UInt8) -> String {
        if v == 64 { return "C" }
        return v < 64 ? "L\(Int(64 - v))" : "R\(Int(v - 64))"
    }

    /// XG voice category from the requested bank bytes (mirrors the
    /// PresetResolver routing: CC0 126/127 are drum queries, CC0 64 on a
    /// melodic part is an SFX voice, melodic variation is CC32 != 0).
    enum XGKind: Equatable {
        case melodic, melodicVariation, sfxVoice, sfxKit, drumKit
    }

    static func xgKind(requestedMSB: UInt8, requestedLSB: UInt8, isDrum: Bool) -> XGKind {
        if requestedMSB == 126 { return .sfxKit }
        if requestedMSB == 127 { return .drumKit }
        if isDrum { return .drumKit }
        if requestedMSB == 64 { return .sfxVoice }
        if requestedLSB != 0 { return .melodicVariation }
        return .melodic
    }

    /// ROM-set row from the live backend's own report (ViewModel value,
    /// never the render path): the loaded set is applied evidence, the
    /// FluidSynth fallback mapping is approximate, not-in-use is unknown.
    static func mtROMRow(_ report: MT32ROMActiveReport) -> InspectorRowData {
        let label = L10n.tr("insp.row.mtROM")
        let unknown = L10n.tr("insp.value.unknown")
        switch report {
        case .active(let set):
            let family: String
            switch set.family {
            case .cm32l: family = "CM-32L"
            case .mt32New: family = "MT-32 (new)"
            case .mt32Old: family = "MT-32 (old)"
            case .unknown: family = unknown
            }
            let value = set.machineID.isEmpty ? family : "\(family) · \(set.machineID)"
            return InspectorRowData(
                label: label, value: value, status: .applied, note: nil)
        case .fallbackMapping:
            return InspectorRowData(
                label: label, value: L10n.tr("insp.mt.fallbackMapping"),
                status: .approximate, note: nil)
        case .notInUse:
            return InspectorRowData(
                label: label, value: unknown, status: .unreported,
                note: L10n.tr("insp.reason.noSnapshot"))
        }
    }

    static func xgKindText(_ kind: XGKind) -> String {
        switch kind {
        case .melodic: L10n.tr("insp.xg.melodic")
        case .melodicVariation: L10n.tr("insp.xg.melodicVariation")
        case .sfxVoice: L10n.tr("insp.xg.sfxVoice")
        case .sfxKit: L10n.tr("insp.xg.sfxKit")
        case .drumKit: L10n.tr("insp.xg.drumKit")
        }
    }

    /// Height the panel content wants for these sections; mirrors the
    /// fixed row/section heights used by the body above.
    static func idealHeight(sections: [InspectorSectionData]) -> CGFloat {
        var h: CGFloat = 12 + 22 + 8 + 26 + 8
        for section in sections where !section.rows.isEmpty || section.footnote != nil {
            if section.title != nil { h += 6 + 18 }
            h += section.rows.map(\.height).reduce(0, +)
            h += CGFloat(max(0, section.rows.count - 1)) * 2
            if section.footnote != nil { h += 4 + 30 }
            h += 4
        }
        return h + 12
    }

    // MARK: - Field assembly

    @MainActor
    static func sections(
        tab: InspectorTab, vm: PlayerViewModel, session: InstrumentSession
    ) -> [InspectorSectionData] {
        guard let staffID = session.staffID else { return [] }
        let live = snapshot(in: vm.staffChannels, staffID: staffID, preferredKey: session.key)
        let backend = live?.key.backend ?? vm.activeBackendID
        let portInfo = backend == .fluidsynth
            ? vm.soundFontEditor.soundFontReport?.perPort.first {
                $0.destinationPort == staffID.port
            } : nil
        let fluidStandard = resolvedFluidStandard(
            backend: backend, effectiveStandard: portInfo?.effectiveStandard,
            standards: vm.songMetadata?.standards ?? [],
            sourcePorts: live?.sourceChannels.map(\.port) ?? [], destPort: staffID.port)
        let isGS = fluidStandard == .gs
        let isGM = fluidStandard == .gm1 || fluidStandard == .gm2
        let isXG = fluidStandard == .xg
        // Both resolved FM engine IDs share the FM section (I06); the
        // two-engine switch verification belongs to I07.
        let isFM = backend == .adlmidi || backend == .opl3
        let isOPNA = backend == .opna
        let unknown = L10n.tr("insp.value.unknown")
        let noLive = L10n.tr("insp.reason.noSnapshot")
        let missField = L10n.tr("insp.reason.snapshotField")
        // Without a resolver fallback trace the snapshot carries only the
        // last requested Bank/Program; the Bank may still be pending its
        // Program Change, so nothing here proves what was applied.
        let noAppliedEvidence = L10n.tr("insp.reason.noAppliedEvidence")
        // OPNA voices have no MIDI Bank/Program/control semantics: the
        // snapshot values are generic ChannelState defaults over the
        // converted events, so they are never shown as OPNA controls.
        let noOPNAMidi = L10n.tr("insp.reason.noOPNAMidi")
        let yesText = L10n.tr("insp.value.yes")
        let noText = L10n.tr("insp.value.no")

        func req(_ label: String, _ value: String?) -> InspectorRowData {
            live != nil
                ? InspectorRowData(
                    label: label, value: value ?? unknown, status: .requested, note: nil)
                : InspectorRowData(
                    label: label, value: unknown, status: .unreported, note: noLive)
        }
        func unreported(_ label: String, _ reason: String) -> InspectorRowData {
            InspectorRowData(
                label: label, value: unknown, status: .unreported, note: reason)
        }
        func bankText(_ msb: UInt8?, _ lsb: UInt8?, _ prog: UInt8?) -> String {
            let m = msb.map(String.init) ?? "–"
            let l = lsb.map(String.init) ?? "–"
            let p = prog.map { "Prog \($0 + 1)" } ?? "Prog –"
            return "Bank \(m)/\(l) · \(p)"
        }

        switch tab {
        case .overview:
            let fb = live?.lastFallback
            let requested = bankText(
                fb?.requestedCC0 ?? live?.bankMSB, fb?.requestedCC32 ?? live?.bankLSB,
                fb?.requestedProgram ?? live?.program)
            let appliedText: String
            if let fb {
                appliedText = "Bank \(fb.appliedBank) · Prog \(fb.appliedProgram + 1)"
            } else {
                // No resolver trace: the snapshot Bank/Program are the
                // requested values and the Bank may still be pending its
                // Program Change. Show 未知 here; the requested numbers
                // stay only on the requested row above.
                appliedText = unknown
            }
            let downgrade: InspectorRowData
            if let fb {
                downgrade = InspectorRowData(
                    label: L10n.tr("insp.row.downgrade"),
                    value: fallbackKindText(fb.kind),
                    status: fallbackKindStatus(fb.kind),
                    note: fallback(fb))
            } else if live != nil {
                // No fallback trace: exact match and unresolved both clear
                // it, and the snapshot cannot tell them apart.
                downgrade = InspectorRowData(
                    label: L10n.tr("insp.row.downgrade"),
                    value: L10n.tr("insp.value.none"), status: .unreported,
                    note: noAppliedEvidence)
            } else {
                downgrade = unreported(L10n.tr("insp.row.downgrade"), noLive)
            }
            let soundfont: InspectorRowData
            if backend == .fluidsynth {
                if let portInfo, !portInfo.loadedPaths.isEmpty {
                    let names = portInfo.loadedPaths
                        .map { ($0 as NSString).lastPathComponent }
                        .joined(separator: ", ")
                    soundfont = InspectorRowData(
                        label: L10n.tr("insp.row.soundfont"), value: names,
                        status: .applied, note: nil)
                } else {
                    soundfont = unreported(
                        L10n.tr("insp.row.soundfont"), L10n.tr("insp.reason.noSoundfont"))
                }
            } else {
                soundfont = InspectorRowData(
                    label: L10n.tr("insp.row.soundfont"), value: unknown,
                    status: .notApplicable, note: L10n.tr("insp.otherSourceNote"))
            }
            let standardRow: InspectorRowData
            if backend == .fluidsynth {
                if let fluidStandard {
                    standardRow = InspectorRowData(
                        label: L10n.tr("insp.row.standard"),
                        value: displayName(for: fluidStandard),
                        // The per-port engine report proves the sounding
                        // standard; the song-metadata fallback only states
                        // what the song was detected as.
                        status: portInfo?.effectiveStandard != nil ? .applied : .requested,
                        note: nil)
                } else {
                    standardRow = unreported(
                        L10n.tr("insp.row.standard"),
                        L10n.tr("insp.reason.noStandardReport"))
                }
            } else {
                standardRow = InspectorRowData(
                    label: L10n.tr("insp.row.standard"), value: unknown,
                    status: .notApplicable, note: L10n.tr("insp.otherSourceNote"))
            }
            let requestedRow: InspectorRowData = isOPNA
                ? unreported(L10n.tr("insp.row.requested"), noOPNAMidi)
                : req(L10n.tr("insp.row.requested"), requested)
            let nameRow: InspectorRowData = isOPNA
                ? unreported(L10n.tr("insp.row.name"), noOPNAMidi)
                : InspectorRowData(
                    label: L10n.tr("insp.row.name"),
                    value: titleName(row: session.row, live: live, vm: vm),
                    status: .requested, note: nil)
            let sourcesRow = InspectorRowData(
                label: L10n.tr("insp.row.sources"),
                value: live.flatMap { routes($0.sourceChannels, to: staffID) }
                    ?? live?.sourceChannels.first.map {
                        "P\(Int($0.port)+1) Ch \(Int($0.channel)+1)"
                    } ?? staffID.label,
                status: nil, note: nil)
            let backendRow = InspectorRowData(
                label: L10n.tr("insp.row.backend"),
                value: backend.map { BackendDescriptor($0).displayName } ?? unknown,
                status: backend == nil ? .unreported : nil, note: nil)
            let appliedRow: InspectorRowData = live != nil
                ? InspectorRowData(
                    label: L10n.tr("insp.row.applied"), value: appliedText,
                    // Only a resolver fallback trace proves the applied
                    // Bank/Program; a pending Bank Select must not be
                    // presented as already sounding.
                    status: fb != nil ? .applied : .unreported,
                    note: fb != nil ? nil : noAppliedEvidence)
                : unreported(L10n.tr("insp.row.applied"), noLive)
            // OPNA has no drum channel: snapshot isDrum there is a
            // synthesized placeholder, so the drum row is hidden
            // entirely for OPNA rather than marked applied (I09).
            let drumRow: InspectorRowData = live != nil
                ? InspectorRowData(
                    label: L10n.tr("insp.row.drum"),
                    value: live.map { drumText($0.isDrum) } ?? unknown,
                    status: .applied, note: nil)
                : unreported(L10n.tr("insp.row.drum"), noLive)
            var overviewRows: [InspectorRowData] = [
                sourcesRow, backendRow, soundfont, standardRow,
                requestedRow, appliedRow, nameRow,
            ]
            if !isOPNA { overviewRows.append(drumRow) }
            overviewRows.append(downgrade)
            return [InspectorSectionData(
                title: nil, rows: overviewRows, footnote: nil)]

        case .performance:
            return [InspectorSectionData(title: nil, rows: [
                isOPNA
                    ? unreported(L10n.tr("insp.row.volume"), noOPNAMidi)
                    : req(L10n.tr("insp.row.volume"), live.map { "\($0.volume)" }),
                isOPNA
                    ? unreported(L10n.tr("insp.row.pan"), noOPNAMidi)
                    : req(L10n.tr("insp.row.pan"), live.map { panText($0.pan) }),
                unreported(L10n.tr("insp.row.expression"), missField),
                unreported(L10n.tr("insp.row.modulation"), missField),
                unreported(L10n.tr("insp.row.sustain"), missField),
                isOPNA
                    ? unreported(L10n.tr("insp.row.bend"), noOPNAMidi)
                    : req(
                        L10n.tr("insp.row.bend"),
                        live.map { "\(Int($0.pitchBend) - 8192)" }),
                unreported(L10n.tr("insp.row.bendRange"), missField),
                unreported(L10n.tr("insp.row.tuning"), missField),
            ], footnote: nil)]

        case .effects:
            let globalSection = InspectorSectionData(title: nil, rows: [
                InspectorRowData(
                    label: L10n.tr("insp.row.globalField"),
                    value: vm.soundStage.enabled
                        ? L10n.tr("insp.value.globalOn")
                        : L10n.tr("insp.value.globalOff"),
                    status: nil, note: nil),
            ], footnote: nil)
            if backend == .mt32 {
                // MT-32 has no GS chorus, no CC94 delay send and no
                // per-port effect unit: only its native system reverb
                // (Mode/Time/Level, unreported — no chip readback in the
                // snapshot) plus the separate global sound field.
                let chipReason = L10n.tr("insp.reason.noChipReadback")
                return [
                    InspectorSectionData(title: nil, rows: [
                        unreported(L10n.tr("insp.row.mtReverbMode"), chipReason),
                        unreported(L10n.tr("insp.row.mtReverbTime"), chipReason),
                        unreported(L10n.tr("insp.row.mtReverbLevel"), chipReason),
                    ], footnote: nil),
                    globalSection,
                ]
            }
            if isFM {
                // Neither FM backend advertises reverb/chorus/variation
                // capabilities, so song CC91/CC93/CC94 sends drive no
                // effect unit here and the per-port effect parameters
                // do not exist. Only the separate global field remains.
                return [globalSection]
            }
            if isOPNA {
                // The OPNA backend advertises only master volume and
                // the converted events carry no CC91/CC93/CC94 sends,
                // so no effect unit rows exist here either.
                return [globalSection]
            }
            let portFx = L10n.tr("insp.reason.portFx")
            return [
                InspectorSectionData(title: nil, rows: [
                    req(
                        L10n.tr("insp.row.reverbSend"),
                        live.map { "\($0.reverbSend)" }),
                    req(
                        L10n.tr("insp.row.chorusSend"),
                        live.map { "\($0.chorusSend)" }),
                    unreported(L10n.tr("insp.row.delaySend"), missField),
                ], footnote: nil),
                InspectorSectionData(title: L10n.tr("insp.section.portEffects"), rows: [
                    unreported(L10n.tr("insp.row.reverbType"), portFx),
                    unreported(L10n.tr("insp.row.reverbLevel"), portFx),
                    unreported(L10n.tr("insp.row.reverbTime"), portFx),
                    unreported(L10n.tr("insp.row.reverbEcho"), portFx),
                    unreported(L10n.tr("insp.row.chorusLevel"), portFx),
                    unreported(L10n.tr("insp.row.chorusRate"), portFx),
                    unreported(L10n.tr("insp.row.chorusDepth"), portFx),
                    unreported(L10n.tr("insp.row.delayLevel"), portFx),
                    unreported(L10n.tr("insp.row.delayTime"), portFx),
                    unreported(L10n.tr("insp.row.delayFeedback"), portFx),
                ], footnote: nil),
                globalSection,
            ]

        case .source:
            let drumRow = live != nil
                ? InspectorRowData(
                    label: L10n.tr("insp.row.rhythmPart"),
                    value: live.map { $0.isDrum ? yesText : noText } ?? unknown,
                    status: .applied, note: nil)
                : unreported(L10n.tr("insp.row.rhythmPart"), noLive)
            // OPNA has no rhythm part: its isDrum is a synthesized
            // placeholder, so the rhythm row is hidden there too (I09).
            var baseRows: [InspectorRowData] = [
                InspectorRowData(
                    label: L10n.tr("insp.row.dest"), value: staffID.label,
                    status: nil, note: nil),
                InspectorRowData(
                    label: L10n.tr("insp.row.backend"),
                    value: backend.map { BackendDescriptor($0).displayName } ?? unknown,
                    status: backend == nil ? .unreported : nil, note: nil),
            ]
            if !isOPNA { baseRows.append(drumRow) }
            let base = InspectorSectionData(
                title: nil, rows: baseRows,
                footnote: isGS || isGM || isXG || backend == .mu2000 || backend == .mt32
                    || isFM || isOPNA || backend == .audiounit
                    ? nil : L10n.tr("insp.otherSourceNote"))
            // Only the section matching the actual backend/standard is
            // shown (I04): no GS/GM/XG/MU2000 block ever carries another
            // source's leftovers, and inapplicable blocks are omitted
            // rather than listed as rows of 不適用.
            func gsRow(_ label: String, _ reason: String) -> InspectorRowData {
                unreported(label, reason)
            }
            let variation: InspectorRowData
            if let fb = live?.lastFallback {
                variation = InspectorRowData(
                    label: L10n.tr("insp.row.variation"),
                    value: fallbackKindText(fb.kind),
                    status: fallbackKindStatus(fb.kind), note: fallback(fb))
            } else if live != nil {
                variation = InspectorRowData(
                    label: L10n.tr("insp.row.variation"),
                    value: L10n.tr("insp.value.none"), status: .unreported,
                    note: noAppliedEvidence)
            } else {
                variation = unreported(L10n.tr("insp.row.variation"), noLive)
            }
            let gmStandardRow: InspectorRowData
            if let fluidStandard {
                gmStandardRow = InspectorRowData(
                    label: L10n.tr("insp.row.standard"),
                    value: displayName(for: fluidStandard),
                    status: portInfo?.effectiveStandard != nil ? .applied : .requested,
                    note: nil)
            } else {
                gmStandardRow = unreported(
                    L10n.tr("insp.row.standard"),
                    L10n.tr("insp.reason.noStandardReport"))
            }
            let gmResetRow: InspectorRowData =
                unreported(L10n.tr("insp.row.gmReset"), missField)
            // RPN 0,5 modulation depth range (semitones/cents in
            // CompatEngine ChannelState) is distinct from the CC1
            // modulation amount and is not carried by the snapshot.
            let modDepthRow: InspectorRowData =
                unreported(L10n.tr("insp.row.modDepthRange"), missField)
            let gmSection = InspectorSectionData(
                title: L10n.tr("insp.section.gm"),
                rows: [gmStandardRow, gmResetRow, modDepthRow], footnote: nil)
            func xgRow(_ label: String, _ reason: String) -> InspectorRowData {
                unreported(label, reason)
            }
            // XG voice category from the requested bank bytes, shared by
            // the FluidSynth XG and S-MU2000 sections. What actually
            // sounded is proven only by a fallback trace (overview).
            let voiceKindRow: InspectorRowData
            if let live {
                let kind = xgKind(
                    requestedMSB: live.lastFallback?.requestedCC0 ?? live.bankMSB,
                    requestedLSB: live.lastFallback?.requestedCC32 ?? live.bankLSB,
                    isDrum: live.isDrum)
                voiceKindRow = InspectorRowData(
                    label: L10n.tr("insp.row.xgKind"), value: xgKindText(kind),
                    status: .requested, note: nil)
            } else {
                voiceKindRow = unreported(L10n.tr("insp.row.xgKind"), noLive)
            }
            // Variation effect type/connection live in the per-port effect
            // parameters, which the snapshot does not carry. The engine
            // approximates variation with its delay unit, but the type is
            // not reported as Delay here — it stays unreported.
            let portFxReason = L10n.tr("insp.reason.portFx")
            let xgSection = InspectorSectionData(
                title: L10n.tr("insp.section.xg"),
                rows: [
                    voiceKindRow,
                    xgRow(L10n.tr("insp.row.xgVariationType"), portFxReason),
                    xgRow(L10n.tr("insp.row.xgVarConnection"), portFxReason),
                    xgRow(L10n.tr("insp.row.xgVarSend"), missField),
                    xgRow(L10n.tr("insp.row.cutoff"), missField),
                    xgRow(L10n.tr("insp.row.resonance"), missField),
                    xgRow(L10n.tr("insp.row.envAttack"), missField),
                    xgRow(L10n.tr("insp.row.envDecay"), missField),
                    xgRow(L10n.tr("insp.row.envRelease"), missField),
                    xgRow(L10n.tr("insp.row.perDrum"), L10n.tr("insp.reason.perDrum")),
                ], footnote: nil)
            let perDrumReason = L10n.tr("insp.reason.perDrum")
            let gsSection = InspectorSectionData(
                title: L10n.tr("insp.section.gs"), rows: [
                    variation,
                    gsRow(L10n.tr("insp.row.drumMap"), missField),
                    gsRow(L10n.tr("insp.row.cutoff"), missField),
                    gsRow(L10n.tr("insp.row.resonance"), missField),
                    gsRow(L10n.tr("insp.row.envAttack"), missField),
                    gsRow(L10n.tr("insp.row.envDecay"), missField),
                    gsRow(L10n.tr("insp.row.envRelease"), missField),
                    gsRow(L10n.tr("insp.row.vibrato"), missField),
                    gsRow(L10n.tr("insp.row.perDrum"), perDrumReason),
                ], footnote: nil)
            // S-MU2000: the chip's own effect state (reverb/chorus type,
            // variation, insertion, EQ) has no readback in the snapshot;
            // only the MIDI-requested sends and voice kind are wired.
            let chipReason = L10n.tr("insp.reason.noChipReadback")
            let muSection = InspectorSectionData(
                title: L10n.tr("insp.section.mu2000"),
                rows: [
                    voiceKindRow,
                    unreported(L10n.tr("insp.row.reverbType"), chipReason),
                    unreported(L10n.tr("insp.row.muChorusType"), chipReason),
                    unreported(L10n.tr("insp.row.xgVariationType"), chipReason),
                    unreported(L10n.tr("insp.row.xgVarConnection"), chipReason),
                    unreported(L10n.tr("insp.row.muInsertion"), chipReason),
                    unreported(L10n.tr("insp.row.muEQ"), chipReason),
                ], footnote: nil)
            // MT-32: ROM set from the live backend report, Patch from
            // the snapshot. The destination port/channel is NOT the
            // MT-32 Part: assignment lives in the chip's shadow memory
            // (MT32ShadowMemory.assignedChannel, private) and SysEx can
            // reassign it, so Part stays unreported. The song-level
            // timbre bank (loose .syx name / embedded DT1) is a
            // load-time whole-song fact and must not be presented as
            // this voice's applied timbre. The voice row only uses the
            // song-aware per-program naming data (the DT1 replay the
            // score label prefers); the snapshot presetName is a
            // catalog lookup keyed by requested Bank/Program and does
            // not see same-Program DT1 renames, so it is not voice
            // evidence here. Partial structure and the native reverb
            // Mode/Time/Level have no snapshot readback.
            let songBankRow: InspectorRowData
            if let meta = vm.songMetadata {
                let songValue: String
                if meta.mt32CustomTimbres, let syxName = meta.mt32SyxBankName {
                    songValue = syxName
                } else if meta.mt32CustomTimbres {
                    // SongPreparer sets the flag for an applied loose
                    // .syx OR embedded DT1; no .syx name means the
                    // custom data came from the file itself.
                    songValue = L10n.tr("insp.mt.embeddedDT1")
                } else {
                    songValue = L10n.tr("insp.value.none")
                }
                songBankRow = InspectorRowData(
                    label: L10n.tr("insp.row.mtSongBank"), value: songValue,
                    status: nil, note: nil)
            } else {
                songBankRow = unreported(
                    L10n.tr("insp.row.mtSongBank"), L10n.tr("insp.reason.noSongInfo"))
            }
            let timbreRow: InspectorRowData
            if let live,
                let voiceName = session.row?.part?.programNames[live.program],
                !voiceName.isEmpty
            {
                timbreRow = InspectorRowData(
                    label: L10n.tr("insp.row.mtTimbre"), value: voiceName,
                    status: .requested, note: nil)
            } else if live == nil {
                timbreRow = unreported(L10n.tr("insp.row.mtTimbre"), noLive)
            } else {
                timbreRow = unreported(
                    L10n.tr("insp.row.mtTimbre"), L10n.tr("insp.reason.noVoiceTimbre"))
            }
            let patchRow: InspectorRowData
            if let live {
                patchRow = InspectorRowData(
                    label: L10n.tr("insp.row.mtPatch"),
                    value: "Patch \(Int(live.program) + 1)",
                    status: .requested, note: nil)
            } else {
                patchRow = unreported(L10n.tr("insp.row.mtPatch"), noLive)
            }
            let mtSection = InspectorSectionData(
                title: L10n.tr("insp.section.mt32"),
                rows: [
                    Self.mtROMRow(vm.activeROMReport),
                    unreported(
                        L10n.tr("insp.row.mtPart"), L10n.tr("insp.reason.noPartReadback")),
                    patchRow,
                    songBankRow,
                    timbreRow,
                    unreported(L10n.tr("insp.row.mtPartial"), chipReason),
                ], footnote: nil)
            // FM (ADLMIDI / in-house OPL3): the factory builds both
            // backends with an empty preset catalog and the loaded bank
            // stays inside the backend, so neither the bank name nor a
            // per-voice instrument name (the snapshot presetName is
            // only the "Program N" placeholder) nor the instrument
            // definition (algorithm, operators, feedback, vibrato,
            // tremolo) is reported. The engine row shows the user
            // setting only; the resolved backend is the backend row
            // above. Melodic/percussion comes from the base rhythm-part
            // row (live.isDrum). Mix peaks are never a voice value here.
            //
            // I07 built-in OPL3: a snapshot key of .opl3 proves the
            // in-house engine is sounding — OPL3Backend.make loads the
            // bundled fatman.wopl and only resolves .opl3 after
            // opl_load_wopl + bank-0 selection succeed; any failure
            // falls back to a configured libADLMIDI resolved as
            // .adlmidi. So the Fat Man bank row is applied evidence
            // gated on the actual backend, never on the fmEngine
            // setting, and the built-in-only trim settings appear
            // only while .opl3 is the actual backend (a fallback or
            // switch back to .adlmidi leaves no exclusive rows). The
            // per-voice static definition (operators/algorithm/
            // feedback/modulation) is exposed neither engine-side to
            // the VM nor in the snapshot, so it stays unreported.
            let fmReason = L10n.tr("insp.reason.noFMReadback")
            let fmBankRow: InspectorRowData
            if backend == .opl3 {
                fmBankRow = InspectorRowData(
                    label: L10n.tr("insp.row.fmBank"),
                    value: L10n.tr("insp.fm.bankFatMan"),
                    status: .applied, note: nil)
            } else {
                fmBankRow = unreported(L10n.tr("insp.row.fmBank"), fmReason)
            }
            var fmRows: [InspectorRowData] = [
                fmBankRow,
                InspectorRowData(
                    label: L10n.tr("insp.row.fmEngine"),
                    value: vm.settings.fmEngine == .opl3
                        ? L10n.tr("insp.fm.engineBuiltIn")
                        : L10n.tr("insp.fm.engineLib"),
                    status: nil, note: nil),
            ]
            if backend == .opl3 {
                let smart = vm.settings.oplSmartClarity
                fmRows.append(contentsOf: [
                    InspectorRowData(
                        label: L10n.tr("insp.row.oplSmart"),
                        value: smart == 0
                            ? "0" : String(format: "%.2f", smart),
                        status: nil, note: nil),
                    InspectorRowData(
                        label: L10n.tr("insp.row.oplHonky"),
                        value: vm.settings.oplHonkyTrim ? yesText : noText,
                        status: nil, note: nil),
                    InspectorRowData(
                        label: L10n.tr("insp.row.oplModTrem"),
                        value: vm.settings.oplModTremoloTrim ? yesText : noText,
                        status: nil, note: nil),
                ])
            }
            fmRows.append(contentsOf: [
                unreported(L10n.tr("insp.row.fmVoice"), fmReason),
                unreported(L10n.tr("insp.row.fmAlgorithm"), fmReason),
                unreported(L10n.tr("insp.row.fmOperators"), fmReason),
                unreported(L10n.tr("insp.row.fmFeedback"), fmReason),
                unreported(L10n.tr("insp.row.fmVibrato"), fmReason),
                unreported(L10n.tr("insp.row.fmTremolo"), fmReason),
            ])
            let fmSection = InspectorSectionData(
                title: L10n.tr("insp.section.fm"),
                rows: fmRows, footnote: nil)
            // OPNA / PC-98 (PLAY5 .M and DK4): both converters emit six
            // MIDI-shaped channels onto the shared YM2203 backend —
            // 0-2 FM voices, 3-5 SSG voices, and neither format has a
            // rhythm voice. The song container is the static format
            // evidence; the staff channel decides FM vs SSG. Voice
            // definitions live as register dumps in the song arena and
            // reach neither the VM nor the snapshot (presetName is a
            // placeholder / GM-table name), so name and definition
            // rows stay unreported — algorithm/feedback/LFO exist only
            // on FM voices and are omitted for SSG, not listed as
            // inapplicable.
            let opnaReason = L10n.tr("insp.reason.noOPNAReadback")
            let formatRow: InspectorRowData
            if let container = vm.songMetadata?.container, container.isOPNA {
                formatRow = InspectorRowData(
                    label: L10n.tr("insp.row.opnaFormat"),
                    value: container == .dk4
                        ? L10n.tr("insp.opna.dk4") : L10n.tr("insp.opna.play5"),
                    status: nil, note: nil)
            } else if vm.songMetadata == nil {
                formatRow = unreported(
                    L10n.tr("insp.row.opnaFormat"),
                    L10n.tr("insp.reason.noSongInfo"))
            } else {
                formatRow = unreported(
                    L10n.tr("insp.row.opnaFormat"),
                    L10n.tr("insp.reason.noOPNAFormat"))
            }
            var opnaRows: [InspectorRowData] = [formatRow]
            if staffID.channel <= 2 {
                opnaRows.append(contentsOf: [
                    InspectorRowData(
                        label: L10n.tr("insp.row.opnaVoiceKind"),
                        value: "\(L10n.tr("insp.opna.fm")) \(Int(staffID.channel) + 1)",
                        status: nil, note: nil),
                    unreported(L10n.tr("insp.row.opnaVoice"), opnaReason),
                    unreported(L10n.tr("insp.row.fmAlgorithm"), opnaReason),
                    unreported(L10n.tr("insp.row.fmFeedback"), opnaReason),
                    unreported(L10n.tr("insp.row.opnaEnvelope"), opnaReason),
                    unreported(L10n.tr("insp.row.opnaLFO"), opnaReason),
                ])
            } else if staffID.channel <= 5 {
                opnaRows.append(contentsOf: [
                    InspectorRowData(
                        label: L10n.tr("insp.row.opnaVoiceKind"),
                        value:
                            "\(L10n.tr("insp.opna.ssg")) \(Int(staffID.channel) - 2)",
                        status: nil, note: nil),
                    unreported(L10n.tr("insp.row.opnaVoice"), opnaReason),
                    unreported(L10n.tr("insp.row.opnaEnvelope"), opnaReason),
                ])
            } else {
                opnaRows.append(contentsOf: [
                    unreported(
                        L10n.tr("insp.row.opnaVoiceKind"),
                        L10n.tr("insp.reason.noOPNAVoice")),
                    unreported(L10n.tr("insp.row.opnaVoice"), opnaReason),
                ])
            }
            let opnaSection = InspectorSectionData(
                title: L10n.tr("insp.section.opna"),
                rows: opnaRows, footnote: nil)
            // macOS system sound source (I09): a snapshot key of
            // .audiounit proves the AU backend built for this load —
            // configure() resolves the selection (the app always
            // passes the default DLSMusicDevice; only the CLI can
            // override auUnit) and instantiates the unit, or the load
            // fails. There is no automatic fallback to another
            // backend, so the section follows the actual backend,
            // never the backendSelection setting, which is shown
            // separately as a setting. The engine reports no loaded
            // bank or preset readback (factory catalogs are empty),
            // so bank/voice stay unreported; the other tabs' values
            // are the raw forwarded song CCs (requested).
            let auReason = L10n.tr("insp.reason.noAUReport")
            let auSettingValue: String
            if case .fixed = vm.backendSelection {
                auSettingValue = L10n.tr("insp.au.settingFixed")
            } else {
                auSettingValue = L10n.tr("insp.au.settingAuto")
            }
            let auSection = InspectorSectionData(
                title: L10n.tr("insp.section.au"),
                rows: [
                    InspectorRowData(
                        label: L10n.tr("insp.row.auDevice"),
                        value: L10n.tr("insp.au.dlsDevice"),
                        status: .applied, note: nil),
                    InspectorRowData(
                        label: L10n.tr("insp.row.auSetting"),
                        value: auSettingValue, status: nil, note: nil),
                    unreported(L10n.tr("insp.row.auBank"), auReason),
                    unreported(L10n.tr("insp.row.auVoice"), auReason),
                    InspectorRowData(
                        label: L10n.tr("insp.row.auReadback"),
                        value: L10n.tr("insp.au.readbackNote"),
                        status: nil, note: nil),
                ], footnote: nil)
            // Only the relevant section(s) are shown; other backends keep
            // the base rows plus the later-ticket footnote.
            var sections: [InspectorSectionData] = [base]
            if isGS { sections.append(gsSection) }
            if isGM { sections.append(gmSection) }
            if isXG { sections.append(xgSection) }
            if backend == .mu2000 { sections.append(muSection) }
            if backend == .mt32 { sections.append(mtSection) }
            if isFM { sections.append(fmSection) }
            if isOPNA { sections.append(opnaSection) }
            if backend == .audiounit { sections.append(auSection) }
            return sections
        }
    }

    @MainActor
    static func panelTitle(
        row: ScoreLayoutModel.Row, live: ChannelTelemetrySnapshot?, vm: PlayerViewModel
    ) -> String {
        // OPNA rows have no MIDI instrument name: the GM-table name
        // StaffState would show is a synthesized placeholder, so the
        // panel title falls back to the destination label instead.
        if live?.key.backend == .opna { return row.id.label }
        return StaffState.displayName(
            row: row, live: live, playing: vm.transport.isPlaying)
    }

    @MainActor
    private static func titleName(
        row: ScoreLayoutModel.Row?, live: ChannelTelemetrySnapshot?, vm: PlayerViewModel
    ) -> String {
        guard let row else { return live?.presetName ?? DesignTokens.Copy.unknownValue }
        return StaffState.displayName(row: row, live: live, playing: vm.transport.isPlaying)
    }
}
