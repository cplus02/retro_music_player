// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import MidiEngineKit
import SwiftUI

enum InspectorStatus: Equatable {
    case requested, applied, approximate, unsupported

    var text: String {
        switch self {
        case .requested: L10n.tr("insp.status.requested")
        case .applied: L10n.tr("insp.status.applied")
        case .approximate: L10n.tr("insp.status.approximate")
        case .unsupported: L10n.tr("insp.status.unsupported")
        }
    }
}

struct InspectorRowData: Identifiable {
    let label: String
    let value: String
    let status: InspectorStatus?
    let note: String?
    var id: String { label }
}

struct InspectorSectionData: Identifiable {
    let title: String?
    let rows: [InspectorRowData]
    var expandable = false
    var id: String { title ?? "main" }
}

/// What the score view hands the panel: the selected row plus where it and
/// the last row sit on screen, so placement can avoid both.
struct InstrumentTarget {
    let row: ScoreLayoutModel.Row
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
    var closeAction: (() -> Void)?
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
    /// content follows, window stays put.
    func retarget(_ target: InstrumentTarget) {
        apply(target: target)
        panel?.title = target.row.id.label
    }

    func dismiss() {
        panel?.orderOut(nil)
        session.staffID = nil
        session.row = nil
        session.key = nil
    }

    private func apply(target: InstrumentTarget) {
        session.staffID = target.row.id
        session.row = target.row
        session.key = target.row.key
    }

    private func idealHeight() -> CGFloat {
        guard let vmRef, session.staffID != nil else { return 300 }
        return InstrumentInspectorView.idealHeight(
            sections: InstrumentInspectorView.sections(
                vm: vmRef, session: session))
    }

    private func makePanel(vm: PlayerViewModel) {
        let panel = InspectorPanel(
            contentRect: NSRect(x: 0, y: 0, width: Self.panelWidth, height: 300),
            styleMask: [.titled, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = true
        panel.level = .floating
        panel.titleVisibility = .visible
        let hosting = NSHostingView(
            rootView: InstrumentInspectorView().environment(vm).environment(session))
        panel.contentView = hosting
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
        let sections = Self.sections(vm: vm, session: session)
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                if let row = session.row {
                    let live = Self.snapshot(
                        in: vm.staffChannels, staffID: row.id, preferredKey: session.key)
                    let name = Self.panelTitle(row: row, live: live, vm: vm)
                    if name != row.id.label && !name.isEmpty
                        && name != DesignTokens.Copy.unknownValue
                    {
                        Text(name)
                            .font(DesignTokens.bodyFont.bold())
                            .lineLimit(2)
                            .help(name)
                            .accessibilityAddTraits(.isHeader)
                    }
                }
                Spacer(minLength: 0)
                Text(Self.liveStateText(vm.transport.playbackState))
                    .foregroundStyle(.secondary)
                    .fixedSize()
                Button {
                    session.closeAction?()
                } label: {
                    Image(systemName: "xmark")
                        .frame(width: 20, height: 20)
                        .accessibilityLabel(L10n.tr("ui.8708454cb5"))
                }
                .buttonStyle(.plain)
                .help(L10n.tr("ui.8708454cb5"))
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(sections) { section in
                        if let title = section.title {
                            Divider()
                            if section.expandable {
                                DisclosureGroup(title) { rows(section) }
                            } else {
                                Text(title).bold().accessibilityAddTraits(.isHeader)
                                rows(section)
                            }
                        } else {
                            rows(section)
                        }
                    }
                }
                .padding(.horizontal, 14)
                .padding(.bottom, 12)
            }
            .id(session.staffID)
        }
        .font(DesignTokens.auxFont)
    }

    private func rows(_ section: InspectorSectionData) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(section.rows) { row in
                VStack(alignment: .leading, spacing: 2) {
                    HStack(alignment: .firstTextBaseline, spacing: 10) {
                        Text(row.label).foregroundStyle(.secondary)
                        Spacer(minLength: 0)
                        Text(row.value).monospacedDigit().multilineTextAlignment(.trailing)
                    }
                    if let note = row.note {
                        Text(note).foregroundStyle(.secondary)
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityElement(children: .combine)
                .accessibilityHint(row.status?.text ?? "")
                .help(row.status?.text ?? row.value)
            }
        }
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
    /// FluidSynth fallback mapping is approximate, unused ROMs are omitted.
    static func mtROMRow(_ report: MT32ROMActiveReport) -> InspectorRowData? {
        let label = L10n.tr("insp.row.mtROM")
        switch report {
        case .active(let set):
            let family: String
            switch set.family {
            case .cm32l: family = "CM-32L"
            case .mt32New: family = "MT-32 (new)"
            case .mt32Old: family = "MT-32 (old)"
            case .unknown:
                guard !set.machineID.isEmpty else { return nil }
                return InspectorRowData(
                    label: label, value: set.machineID, status: .applied, note: nil)
            }
            let value = set.machineID.isEmpty ? family : "\(family) · \(set.machineID)"
            return InspectorRowData(
                label: label, value: value, status: .applied, note: nil)
        case .fallbackMapping:
            return InspectorRowData(
                label: label, value: L10n.tr("insp.mt.fallbackMapping"),
                status: .approximate, note: nil)
        case .notInUse:
            return nil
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

    /// Size once on presentation. Live changes and disclosures scroll rather
    /// than moving the panel over the selected staff during playback.
    static func idealHeight(sections: [InspectorSectionData]) -> CGFloat {
        var height: CGFloat = 92
        for section in sections {
            if section.title != nil { height += 42 }
            if !section.expandable { height += CGFloat(section.rows.count) * 22 }
        }
        return min(480, max(160, height))
    }

    // MARK: - Field assembly

    @MainActor
    static func sections(
        vm: PlayerViewModel, session: InstrumentSession
    ) -> [InspectorSectionData] {
        guard let staffID = session.staffID else { return [] }
        let live = snapshot(in: vm.staffChannels, staffID: staffID, preferredKey: session.key)
        let backend = live?.key.backend ?? vm.activeBackendID
        let portInfo =
            backend == .fluidsynth
            ? vm.soundFontEditor.soundFontReport?.perPort.first {
                $0.destinationPort == staffID.port
            } : nil
        let fluidStandard = resolvedFluidStandard(
            backend: backend, effectiveStandard: portInfo?.effectiveStandard,
            standards: vm.songMetadata?.standards ?? [],
            sourcePorts: live?.sourceChannels.map(\.port) ?? [], destPort: staffID.port)
        func row(_ key: StaticString, _ value: String, _ status: InspectorStatus? = nil)
            -> InspectorRowData
        {
            InspectorRowData(label: L10n.tr(key), value: value, status: status, note: nil)
        }

        var sections: [InspectorSectionData] = []
        var summary: [InspectorRowData] = []
        if let custom = ChannelEffects.customPresetRow(live, vm: vm) {
            summary.append(custom)
        }
        if backend == .opna, staffID.channel < 6 {
            let kind = L10n.tr(staffID.channel < 3 ? "insp.opna.fm" : "insp.opna.ssg")
            summary.append(row("insp.row.opnaVoiceKind", "\(kind) \(staffID.channel % 3 + 1)"))
        }
        if let backend {
            summary.append(row("insp.row.backend", BackendDescriptor(backend).displayName))
        }
        if let standard = portInfo?.effectiveStandard {
            summary.append(row("insp.row.standard", displayName(for: standard), .applied))
        }
        if let live, backend != .opna {
            summary.append(row("insp.row.drum", drumText(live.isDrum), .applied))
            if let fb = live.lastFallback {
                summary.append(
                    row(
                        "insp.row.downgrade", fallbackKindText(fb.kind), fallbackKindStatus(fb.kind)
                    ))
            }
        }
        if !summary.isEmpty { sections.append(.init(title: nil, rows: summary)) }

        let effects = ChannelEffects.rows(live)
        if !effects.isEmpty {
            sections.append(.init(title: L10n.tr("insp.tab.effects"), rows: effects))
        }
        // OPNA's converted events carry generic MIDI defaults, not controls.
        if let live, backend != .opna {
            sections.append(
                .init(
                    title: L10n.tr("insp.tab.performance"),
                    rows: [
                        row("insp.row.volume", String(live.volume), .requested),
                        row("insp.row.pan", panText(live.pan), .requested),
                        row("insp.row.bend", String(Int(live.pitchBend) - 8192), .requested),
                    ]))
        }

        var title = "MIDI"
        var details: [InspectorRowData] = []
        if let live, let sources = routes(live.sourceChannels, to: staffID) {
            details.append(row("insp.row.sources", sources))
        }
        if let live, backend != .opna, backend != .mt32 {
            // Bank Select can be pending a Program Change. Only a resolver
            // trace proves the applied program; never infer a loaded library.
            let fb = live.lastFallback
            let msb = fb?.requestedCC0 ?? live.bankMSB
            let lsb = fb?.requestedCC32 ?? live.bankLSB
            let bank = msb == 0 && lsb == 0 && fb == nil ? "" : "Bank \(msb)/\(lsb) · "
            details.append(
                row(
                    "insp.row.requested",
                    "\(bank)Prog \(Int(fb?.requestedProgram ?? live.program) + 1)", .requested))
            if let fb {
                let appliedText =
                    (129...151).contains(fb.appliedBank)
                    ? L10n.tr("insp.applied.recipe")
                    : "Bank \(fb.appliedBank) · Prog \(Int(fb.appliedProgram) + 1)"
                details.append(row("insp.row.applied", appliedText, .applied))
            }
            if fluidStandard == .xg || backend == .mu2000 {
                title = L10n.tr(backend == .mu2000 ? "insp.section.mu2000" : "insp.section.xg")
                let kind = xgKind(requestedMSB: msb, requestedLSB: lsb, isDrum: live.isDrum)
                details.append(row("insp.row.xgKind", xgKindText(kind), .requested))
            }
        }
        switch backend?.descriptor.nameKey {
        case .mt32:
            title = L10n.tr("insp.section.mt32")
            if let rom = mtROMRow(vm.activeROMReport) { details.append(rom) }
            if let live {
                details.append(
                    row("insp.row.mtPatch", "Patch \(Int(live.program) + 1)", .requested))
            }
        case .pc98:
            title = L10n.tr("insp.section.opna")
            if let container = vm.songMetadata?.container, container.isOPNA {
                details.append(
                    row(
                        "insp.row.opnaFormat",
                        L10n.tr(container == .dk4 ? "insp.opna.dk4" : "insp.opna.play5")))
            }
        case .system:
            title = L10n.tr("insp.section.au")
            details.append(row("insp.row.auDevice", L10n.tr("insp.au.dlsDevice"), .applied))
            if case .fixed = vm.backendSelection {
                details.append(row("insp.row.auSetting", L10n.tr("insp.au.settingFixed")))
            } else {
                details.append(row("insp.row.auSetting", L10n.tr("insp.au.settingAuto")))
            }
        default: break
        }
        if !details.isEmpty {
            sections.append(.init(title: title, rows: details, expandable: true))
        }
        return sections
    }

    static func panelTitle(
        row: ScoreLayoutModel.Row, live: ChannelTelemetrySnapshot?, vm: PlayerViewModel
    ) -> String {
        // OPNA's converted events have no MIDI instrument name.
        if (live?.key.backend ?? vm.activeBackendID) == .opna { return row.id.label }
        return StaffState.displayName(row: row, live: live, playing: vm.transport.isPlaying)
    }
}
