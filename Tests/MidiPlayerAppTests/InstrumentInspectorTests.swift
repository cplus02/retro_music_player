// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import Foundation
import MidiEngineKit
import Testing

@testable import MidiPlayerAppKit

@Suite struct InstrumentInspectorTests {
    private func snapshot(
        backend: BackendID = .fluidsynth, port: UInt8 = 0, channel: UInt8 = 0,
        program: UInt8 = 0, bankMSB: UInt8 = 0, bankLSB: UInt8 = 0,
        isDrum: Bool = false, volume: UInt8 = 100, reverbSend: UInt8 = 40,
        chorusSend: UInt8 = 0, fallback: PresetFallbackInfo? = nil
    ) -> ChannelTelemetrySnapshot {
        ChannelTelemetrySnapshot(
            key: DestinationKey(backend: backend, destPort: port, destChannel: channel),
            program: program, bankMSB: bankMSB, bankLSB: bankLSB, isDrum: isDrum,
            activeMaskLo: 0, activeMaskHi: 0, volume: volume, pan: 64,
            reverbSend: reverbSend, chorusSend: chorusSend, pitchBend: 8192,
            lastFallback: fallback, peakL: 0, peakR: 0, presetName: "",
            sourceChannels: [])
    }

    // MARK: - Snapshot resolution (same-channel change, port isolation)

    @Test @MainActor func snapshotFollowsInstrumentChangeOnSameChannel() {
        let id = StaffID(port: 0, channel: 3)
        var channels = [
            DestinationKey(backend: .fluidsynth, destPort: 0, destChannel: 3):
                snapshot(channel: 3, program: 0)
        ]
        #expect(
            InstrumentInspectorView.snapshot(in: channels, staffID: id, preferredKey: nil)?
                .program == 0)
        // Program Change mid-song: same key, new snapshot.
        channels[
            DestinationKey(backend: .fluidsynth, destPort: 0, destChannel: 3)] = snapshot(
                channel: 3, program: 40, bankMSB: 8)
        let live = InstrumentInspectorView.snapshot(
            in: channels, staffID: id, preferredKey: nil)
        #expect(live?.program == 40)
        #expect(live?.bankMSB == 8)
    }

    @Test @MainActor func snapshotIsolatesPortsAndPrefersExactKey() {
        let id = StaffID(port: 1, channel: 3)
        let wanted = snapshot(port: 1, channel: 3, program: 7)
        let other = snapshot(port: 0, channel: 3, program: 9)
        let channels: [DestinationKey: ChannelTelemetrySnapshot] = [
            other.key: other, wanted.key: wanted,
        ]
        // Same channel on another port must never leak across.
        #expect(
            InstrumentInspectorView.snapshot(in: channels, staffID: id, preferredKey: nil)?
                .program == 7)
        #expect(
            InstrumentInspectorView.snapshot(
                in: channels, staffID: StaffID(port: 2, channel: 3), preferredKey: nil) == nil)
        // Exact destination key wins over the port/channel search.
        #expect(
            InstrumentInspectorView.snapshot(
                in: channels, staffID: id, preferredKey: other.key)?.program == 9)
    }

    // MARK: - Selection toggle (re-click same row closes)

    @Test @MainActor func navigationSelectTogglesSameRow() {
        let nav = ScoreNavigation()
        nav.select(StaffID(port: 0, channel: 0))
        #expect(nav.selection == StaffID(port: 0, channel: 0))
        nav.select(StaffID(port: 0, channel: 0))
        #expect(nav.selection == nil)
        nav.select(StaffID(port: 0, channel: 1))
        nav.select(StaffID(port: 0, channel: 2))
        #expect(nav.selection == StaffID(port: 0, channel: 2))
    }

    // MARK: - Live-state labeling (paused keeps last values, stopped not live)

    @Test @MainActor func liveStateTextPerTransportState() {
        #expect(InstrumentInspectorView.liveStateText(.playing) == L10n.tr("insp.state.live"))
        #expect(InstrumentInspectorView.liveStateText(.paused) == L10n.tr("insp.state.paused"))
        #expect(InstrumentInspectorView.liveStateText(.ready) == L10n.tr("insp.state.stopped"))
        #expect(InstrumentInspectorView.liveStateText(.ended) == L10n.tr("insp.state.stopped"))
        #expect(InstrumentInspectorView.liveStateText(.idle) == L10n.tr("insp.state.stopped"))
    }

    // MARK: - GS gating

    @Test @MainActor func gsFluidGate() {
        #expect(
            InstrumentInspectorView.isGSFluid(
                backend: .fluidsynth, effectiveStandard: .gs,
                standards: [.gm1], sourcePorts: [], destPort: 0))
        #expect(
            InstrumentInspectorView.isGSFluid(
                backend: .fluidsynth, effectiveStandard: nil,
                standards: [.gm1, .gs], sourcePorts: [1], destPort: 0))
        #expect(
            !InstrumentInspectorView.isGSFluid(
                backend: .fluidsynth, effectiveStandard: .gm1,
                standards: [.gm1], sourcePorts: [], destPort: 0))
        #expect(
            !InstrumentInspectorView.isGSFluid(
                backend: .mt32, effectiveStandard: .gs,
                standards: [.gs], sourcePorts: [], destPort: 0))
        #expect(
            !InstrumentInspectorView.isGSFluid(
                backend: nil, effectiveStandard: .gs,
                standards: [.gs], sourcePorts: [], destPort: 0))
    }

    // MARK: - Standard resolution (I02): destination port wins over the song

    @Test @MainActor func fluidStandardPrefersDestinationPort() {
        // Effective GM on the port must not read as GS because the song
        // carries GS standards (the I01 gate bug).
        #expect(
            InstrumentInspectorView.resolvedFluidStandard(
                backend: .fluidsynth, effectiveStandard: .gm1,
                standards: [.gs], sourcePorts: [0], destPort: 0) == .gm1)
        #expect(
            !InstrumentInspectorView.isGSFluid(
                backend: .fluidsynth, effectiveStandard: .gm1,
                standards: [.gs], sourcePorts: [0], destPort: 0))
        #expect(
            InstrumentInspectorView.isGMFluid(
                backend: .fluidsynth, effectiveStandard: .gm2,
                standards: [.gs], sourcePorts: [0], destPort: 0))
        #expect(
            InstrumentInspectorView.resolvedFluidStandard(
                backend: .fluidsynth, effectiveStandard: .gs,
                standards: [.gm1], sourcePorts: [], destPort: 0) == .gs)
        // No port report: fall back to song standards (GS on a feeding
        // port, else the destination port's own entry).
        #expect(
            InstrumentInspectorView.resolvedFluidStandard(
                backend: .fluidsynth, effectiveStandard: nil,
                standards: [.gm2], sourcePorts: [], destPort: 0) == .gm2)
        #expect(
            InstrumentInspectorView.resolvedFluidStandard(
                backend: .fluidsynth, effectiveStandard: nil,
                standards: [.gm1, .gs], sourcePorts: [1], destPort: 0) == .gs)
        #expect(
            InstrumentInspectorView.resolvedFluidStandard(
                backend: .fluidsynth, effectiveStandard: nil,
                standards: [], sourcePorts: [], destPort: 0) == nil)
        #expect(
            InstrumentInspectorView.resolvedFluidStandard(
                backend: .mt32, effectiveStandard: .gm1,
                standards: [.gm1], sourcePorts: [], destPort: 0) == nil)
        #expect(
            !InstrumentInspectorView.isGMFluid(
                backend: .fluidsynth, effectiveStandard: .gs,
                standards: [.gs], sourcePorts: [], destPort: 0))
    }

    // MARK: - Placement (outside first, avoid selected + last row, clamped)

    @Test @MainActor func placementPrefersOutsideRight() {
        let window = NSRect(x: 100, y: 100, width: 900, height: 700)
        let visible = NSRect(x: 0, y: 0, width: 1920, height: 1080)
        let row = NSRect(x: 100, y: 400, width: 900, height: 48)
        let rect = InstrumentPanelController.placement(
            panelSize: NSSize(width: 340, height: 300), windowFrame: window,
            visibleFrame: visible, rowRect: row, lastRowRect: row)
        #expect(rect.minX > window.maxX)
        #expect(rect.maxX <= visible.maxX)
        #expect(abs(rect.midY - row.midY) < 1)
    }

    @Test @MainActor func placementFallsBackInsideAboveLastRow() {
        // Window fills the screen: no outside room. Selected row is the
        // last row (typical bottom-most staff) — panel must sit above it
        // and cover neither it nor itself overlap the row.
        let window = NSRect(x: 0, y: 0, width: 1200, height: 900)
        let visible = window
        let last = NSRect(x: 0, y: 60, width: 1200, height: 48)
        let rect = InstrumentPanelController.placement(
            panelSize: NSSize(width: 340, height: 300), windowFrame: window,
            visibleFrame: visible, rowRect: last, lastRowRect: last)
        #expect(rect.maxX <= visible.maxX && rect.minX >= visible.minX)
        #expect(rect.minY >= last.maxY)
        #expect(rect.maxY <= visible.maxY)
    }

    @Test @MainActor func placementClampsToVisibleOnTinyScreen() {
        let window = NSRect(x: 0, y: 0, width: 500, height: 400)
        let visible = window
        let row = NSRect(x: 0, y: 180, width: 500, height: 36)
        let rect = InstrumentPanelController.placement(
            panelSize: NSSize(width: 340, height: 600), windowFrame: window,
            visibleFrame: visible, rowRect: row, lastRowRect: row)
        #expect(rect.minX >= visible.minX && rect.maxX <= visible.maxX)
        #expect(rect.minY >= visible.minY && rect.maxY <= visible.maxY)
        #expect(rect.height <= visible.height - 16)
    }

    @Test @MainActor func builderHidesMissingFieldsAndShowsOnlyRoutedEffects() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let suite = "midi-inspector-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = SettingsStore(defaults: defaults)
        let engine = MIDIPlayerEngine(
            soundFontProfile: settings.soundFontProfile(), startAudio: false)
        let vm = PlayerViewModel(
            engine: engine, settings: settings,
            playlistStore: PlaylistStore(baseDirectory: root.appendingPathComponent("lists")),
            romLibrary: MT32ROMLibrary(directory: root.appendingPathComponent("roms")))
        let session = InstrumentSession()
        session.staffID = StaffID(port: 0, channel: 0)
        session.row = ScoreLayoutModel.Row(
            id: StaffID(port: 0, channel: 0), key: nil, part: nil,
            family: .other, clef: .treble)

        func sections() -> [InspectorSectionData] {
            InstrumentInspectorView.sections(vm: vm, session: session)
        }
        let effects = L10n.tr("insp.tab.effects")
        let performance = L10n.tr("insp.tab.performance")
        #expect(sections().allSatisfy { $0.title != effects && $0.title != performance })
        #expect(sections().flatMap(\.rows).allSatisfy { $0.value != L10n.tr("insp.value.unknown") })
        #expect(InstrumentInspectorView.idealHeight(sections: sections()) >= 160)

        // A raw CC91 request and global mixer settings are not evidence of a channel effect.
        var live = snapshot(reverbSend: 40)
        #expect(ChannelEffects.customPresetRow(live, vm: vm) == nil)
        live.presetOrigin = .soundFont("Custom.sf2")
        vm.channels = [live.key: live]
        #expect(sections().flatMap(\.rows).contains { $0.value == "Custom.sf2" })
        #expect(ChannelEffects.customPresetRow(snapshot(channel: 1), vm: vm) == nil)
        live.presetOrigin = nil
        live.effects = .init(reverbType: .plate, chorusProgram: 5, reverbSend: 40,
                             chorusSend: 63, delaySend: 17, eqEnabled: true, insertionType: 0x0406)
        #expect(ChannelEffects.rows(live).map(\.value) == ["Rhodes Multi", "Plate · 40", "Flanger · 63", "17", "GS"])
        live.effects = .init()
        vm.channels = [live.key: live]
        vm.updateMixerSettings { $0.crossfeed = true }
        #expect(!sections().contains { $0.title == effects })
        live.effects = .init(reverbType: .hall, reverbSend: 40)
        vm.channels = [live.key: live]
        let active = sections()
        let fx = try #require(active.first { $0.title == effects })
        #expect(fx.rows.map(\.value) == ["Hall · 40"])
        #expect(fx.rows.map(\.value) == ChannelEffects.rows(live).map(\.value))
        #expect(Array(active.compactMap(\.title).prefix(2)) == [effects, performance])
        #expect(active.last?.expandable == true)
        #expect(active.allSatisfy { !$0.rows.isEmpty })
        live.effects = .init()
        vm.channels = [live.key: live]
        #expect(!sections().contains { $0.title == effects })
    }

    // MARK: - I02 GM/GM2: standard row, applied evidence, GS switch-off

    @Test @MainActor func builderGMStandardAndAppliedEvidence() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let suite = "midi-inspector-gm-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = SettingsStore(defaults: defaults)
        let engine = MIDIPlayerEngine(
            soundFontProfile: settings.soundFontProfile(), startAudio: false)
        let vm = PlayerViewModel(
            engine: engine, settings: settings,
            playlistStore: PlaylistStore(baseDirectory: root.appendingPathComponent("lists")),
            romLibrary: MT32ROMLibrary(directory: root.appendingPathComponent("roms")))
        let session = InstrumentSession()
        session.staffID = StaffID(port: 0, channel: 0)
        session.row = ScoreLayoutModel.Row(
            id: StaffID(port: 0, channel: 0), key: nil, part: nil,
            family: .other, clef: .treble)

        func row(_ label: String) -> InspectorRowData? {
            InstrumentInspectorView.sections(vm: vm, session: session)
                .flatMap(\.rows)
                .first { $0.label == label }
        }

        // Live snapshot, no fallback trace: the snapshot Bank/Program are
        // only the last requested state (Bank may be pending its Program
        // Change) — never presented as applied.
        let plain = snapshot(bankMSB: 8, bankLSB: 1, fallback: nil)
        vm.channels = [plain.key: plain]
        // Destination port reports GM2 sounding (song standards nil here):
        // standard row shows GM2 as applied, GS rows switch off.
        vm.soundFontEditor.soundFontReport = ActiveSoundFontReport(
            perPort: [
                PortSoundFontInfo(
                    destinationPort: 0, effectiveStandard: .gm2,
                    loadedPaths: ["/tmp/GeneralUser-GS.sf2"], missingPaths: [])
            ],
            embeddedDLSOnTop: false)
        #expect(row(L10n.tr("insp.row.standard"))?.value == "GM2")
        #expect(row(L10n.tr("insp.row.standard"))?.status == .applied)
        #expect(row(L10n.tr("insp.row.applied")) == nil)
        #expect(row(L10n.tr("insp.row.soundfont")) == nil)
        let custom = L10n.tr("ui.87eb3a54d8")
        #expect(row(custom) == nil)
        var selected = plain
        selected.presetOrigin = .soundFont(SettingsStore.bundledGUPath())
        vm.channels = [selected.key: selected]
        #expect(row(custom) == nil)
        selected.presetOrigin = .soundFont("/tmp/Orchestra.sf2")
        vm.channels = [selected.key: selected]
        #expect(row(custom)?.value == "Orchestra.sf2")
        var other = snapshot(channel: 1)
        other.presetOrigin = .soundFont("/tmp/Other.sf2")
        vm.channels = [plain.key: plain, other.key: other]
        #expect(row(custom) == nil)
        vm.channels = [plain.key: plain]
        #expect(row(L10n.tr("insp.row.requested"))?.value == "Bank 8/1 · Prog 1")
        #expect(row(L10n.tr("insp.row.downgrade")) == nil)
        #expect(row(L10n.tr("insp.row.gmReset")) == nil)
        #expect(row(L10n.tr("insp.row.modDepthRange")) == nil)
        #expect(row(L10n.tr("insp.row.cutoff")) == nil)
        #expect(row(L10n.tr("insp.row.expression")) == nil)
        #expect(row(L10n.tr("insp.row.sustain")) == nil)
        #expect(row(L10n.tr("insp.row.modulation")) == nil)
        #expect(row(L10n.tr("insp.row.bendRange")) == nil)
        #expect(row(L10n.tr("insp.row.tuning")) == nil)
        #expect(row(L10n.tr("insp.row.volume"))?.status == .requested)

        // A resolver fallback trace is applied evidence.
        let fb = PresetFallbackInfo(
            kind: .variationToCapital, requestedCC0: 8, requestedCC32: 1,
            requestedProgram: 10, appliedBank: 0, appliedProgram: 10)
        let traced = snapshot(bankMSB: 8, bankLSB: 1, fallback: fb)
        vm.channels = [traced.key: traced]
        #expect(row(L10n.tr("insp.row.applied"))?.status == .applied)
        #expect(
            row(L10n.tr("insp.row.applied"))?.value == "Bank 0 · Prog 11")
        #expect(row(L10n.tr("insp.row.downgrade"))?.status == .approximate)

        // Switching the port back to GS refreshes the effective standard.
        vm.soundFontEditor.soundFontReport = ActiveSoundFontReport(
            perPort: [
                PortSoundFontInfo(
                    destinationPort: 0, effectiveStandard: .gs,
                    loadedPaths: ["/tmp/GeneralUser-GS.sf2"], missingPaths: [])
            ],
            embeddedDLSOnTop: false)
        #expect(row(L10n.tr("insp.row.standard"))?.value == "GS")
        // GM section omitted once the port is GS again.
        #expect(row(L10n.tr("insp.row.gmReset")) == nil)
        #expect(row(L10n.tr("insp.row.modDepthRange")) == nil)
        #expect(row(L10n.tr("insp.row.cutoff")) == nil)
    }

    @Test @MainActor func appliedRowHidesInternalRecipeBanks() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let suite = "midi-inspector-recipe-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = SettingsStore(defaults: defaults)
        let engine = MIDIPlayerEngine(
            soundFontProfile: settings.soundFontProfile(), startAudio: false)
        let vm = PlayerViewModel(
            engine: engine, settings: settings,
            playlistStore: PlaylistStore(baseDirectory: root.appendingPathComponent("lists")),
            romLibrary: MT32ROMLibrary(directory: root.appendingPathComponent("roms")))
        let session = InstrumentSession()
        session.staffID = StaffID(port: 0, channel: 0)
        session.row = ScoreLayoutModel.Row(
            id: StaffID(port: 0, channel: 0), key: nil, part: nil,
            family: .other, clef: .treble)

        func appliedValue() -> String? {
            InstrumentInspectorView.sections(vm: vm, session: session)
                .flatMap(\.rows)
                .first { $0.label == L10n.tr("insp.row.applied") }?.value
        }

        for bank: UInt8 in [129, 130, 151] {
            let fb = PresetFallbackInfo(
                kind: .staticTableRemap, requestedCC0: 0, requestedCC32: 0,
                requestedProgram: 0, appliedBank: bank, appliedProgram: 0)
            let traced = snapshot(fallback: fb)
            vm.channels = [traced.key: traced]
            let value = try #require(appliedValue())
            #expect(value == L10n.tr("insp.applied.recipe"))
            #expect(!value.contains("Bank \(bank)"))
        }

        let normalFB = PresetFallbackInfo(
            kind: .variationToCapital, requestedCC0: 8, requestedCC32: 1,
            requestedProgram: 10, appliedBank: 0, appliedProgram: 10)
        let normal = snapshot(bankMSB: 8, bankLSB: 1, fallback: normalFB)
        vm.channels = [normal.key: normal]
        #expect(appliedValue() == "Bank 0 · Prog 11")
    }

    // MARK: - I03 XG: voice-kind classification from requested bank bytes

    @Test @MainActor func xgKindClassification() {
        typealias V = InstrumentInspectorView
        #expect(V.xgKind(requestedMSB: 0, requestedLSB: 0, isDrum: false) == .melodic)
        #expect(
            V.xgKind(requestedMSB: 0, requestedLSB: 8, isDrum: false)
                == .melodicVariation)
        #expect(V.xgKind(requestedMSB: 64, requestedLSB: 0, isDrum: false) == .sfxVoice)
        #expect(V.xgKind(requestedMSB: 126, requestedLSB: 0, isDrum: true) == .sfxKit)
        #expect(V.xgKind(requestedMSB: 126, requestedLSB: 0, isDrum: false) == .sfxKit)
        #expect(V.xgKind(requestedMSB: 127, requestedLSB: 0, isDrum: false) == .drumKit)
        #expect(V.xgKind(requestedMSB: 0, requestedLSB: 0, isDrum: true) == .drumKit)
    }

    @Test @MainActor func builderXGKindsAndHiddenVariation() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let suite = "midi-inspector-xg-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = SettingsStore(defaults: defaults)
        let engine = MIDIPlayerEngine(
            soundFontProfile: settings.soundFontProfile(), startAudio: false)
        let vm = PlayerViewModel(
            engine: engine, settings: settings,
            playlistStore: PlaylistStore(baseDirectory: root.appendingPathComponent("lists")),
            romLibrary: MT32ROMLibrary(directory: root.appendingPathComponent("roms")))
        let session = InstrumentSession()
        session.staffID = StaffID(port: 0, channel: 0)
        session.row = ScoreLayoutModel.Row(
            id: StaffID(port: 0, channel: 0), key: nil, part: nil,
            family: .other, clef: .treble)

        func row(_ label: String) -> InspectorRowData? {
            InstrumentInspectorView.sections(vm: vm, session: session)
                .flatMap(\.rows)
                .first { $0.label == label }
        }
        func xgRow(_ label: String) -> InspectorRowData? {
            InstrumentInspectorView.sections(vm: vm, session: session)
                .first { $0.title == L10n.tr("insp.section.xg") }?
                .rows.first { $0.label == label }
        }
        func report(_ standard: MIDIStandard) {
            vm.soundFontEditor.soundFontReport = ActiveSoundFontReport(
                perPort: [
                    PortSoundFontInfo(
                        destinationPort: 0, effectiveStandard: standard,
                        loadedPaths: ["/tmp/xg.sf2"], missingPaths: [])
                ],
                embeddedDLSOnTop: false)
        }

        report(.xg)
        let sfxKit = snapshot(bankMSB: 126, isDrum: true, fallback: nil)
        vm.channels = [sfxKit.key: sfxKit]
        #expect(row(L10n.tr("insp.row.standard"))?.value == "XG")
        #expect(row(L10n.tr("insp.row.standard"))?.status == .applied)
        #expect(
            xgRow(L10n.tr("insp.row.xgKind"))?.value == L10n.tr("insp.xg.sfxKit"))
        #expect(xgRow(L10n.tr("insp.row.xgKind"))?.status == .requested)
        #expect(xgRow(L10n.tr("insp.row.xgVariationType")) == nil)
        #expect(xgRow(L10n.tr("insp.row.xgVarConnection")) == nil)
        #expect(xgRow(L10n.tr("insp.row.xgVarSend")) == nil)
        #expect(xgRow(L10n.tr("insp.row.cutoff")) == nil)
        #expect(xgRow(L10n.tr("insp.row.perDrum")) == nil)
        // XG playback: the GM section is omitted entirely.
        #expect(row(L10n.tr("insp.row.gmReset")) == nil)

        let sfxVoice = snapshot(bankMSB: 64, isDrum: false, fallback: nil)
        vm.channels = [sfxVoice.key: sfxVoice]
        #expect(
            xgRow(L10n.tr("insp.row.xgKind"))?.value == L10n.tr("insp.xg.sfxVoice"))

        let variation = snapshot(bankMSB: 0, bankLSB: 8, isDrum: false, fallback: nil)
        vm.channels = [variation.key: variation]
        #expect(
            xgRow(L10n.tr("insp.row.xgKind"))?.value
                == L10n.tr("insp.xg.melodicVariation"))

        // Switching the port to GM: the XG section disappears entirely.
        report(.gm1)
        #expect(xgRow(L10n.tr("insp.row.xgKind")) == nil)
        #expect(xgRow(L10n.tr("insp.row.xgVariationType")) == nil)
        #expect(xgRow(L10n.tr("insp.row.cutoff")) == nil)
        #expect(row(L10n.tr("insp.row.gmReset")) == nil)
    }

    // MARK: - I04 S-MU2000: chip section, requested vs chip readback

    @Test @MainActor func builderMU2000ChipSection() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let suite = "midi-inspector-mu-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = SettingsStore(defaults: defaults)
        let engine = MIDIPlayerEngine(
            soundFontProfile: settings.soundFontProfile(), startAudio: false)
        let vm = PlayerViewModel(
            engine: engine, settings: settings,
            playlistStore: PlaylistStore(baseDirectory: root.appendingPathComponent("lists")),
            romLibrary: MT32ROMLibrary(directory: root.appendingPathComponent("roms")))
        let session = InstrumentSession()
        session.staffID = StaffID(port: 0, channel: 0)
        session.row = ScoreLayoutModel.Row(
            id: StaffID(port: 0, channel: 0), key: nil, part: nil,
            family: .other, clef: .treble)

        func row(_ label: String) -> InspectorRowData? {
            InstrumentInspectorView.sections(vm: vm, session: session)
                .flatMap(\.rows)
                .first { $0.label == label }
        }
        func section(_ title: String) -> InspectorSectionData? {
            InstrumentInspectorView.sections(vm: vm, session: session)
                .first { $0.title == title }
        }

        let sfxKit = snapshot(
            backend: .mu2000, bankMSB: 126, isDrum: true, fallback: nil)
        vm.channels = [sfxKit.key: sfxKit]
        // Actual backend comes from the snapshot key, never FluidSynth state.
        #expect(
            row(L10n.tr("insp.row.backend"))?.value
                == BackendDescriptor(.mu2000).displayName)
        // Native chip path records no fallback: applied stays unknown.
        #expect(row(L10n.tr("insp.row.applied")) == nil)
        #expect(
            row(L10n.tr("insp.row.requested"))?.value
                == "Bank 126/0 · Prog 1")
        #expect(section(L10n.tr("insp.tab.effects")) == nil)

        let mu = section(L10n.tr("insp.section.mu2000"))
        #expect(mu != nil)
        func muRow(_ label: String) -> InspectorRowData? {
            mu?.rows.first { $0.label == label }
        }
        #expect(muRow(L10n.tr("insp.row.xgKind"))?.value == L10n.tr("insp.xg.sfxKit"))
        #expect(muRow(L10n.tr("insp.row.xgKind"))?.status == .requested)
        #expect(muRow(L10n.tr("insp.row.reverbType")) == nil)
        #expect(muRow(L10n.tr("insp.row.muChorusType")) == nil)
        #expect(muRow(L10n.tr("insp.row.xgVariationType")) == nil)
        #expect(muRow(L10n.tr("insp.row.xgVarConnection")) == nil)
        #expect(muRow(L10n.tr("insp.row.muInsertion")) == nil)
        #expect(muRow(L10n.tr("insp.row.muEQ")) == nil)
        // No FluidSynth dedicated section leaks into MU2000 playback.
        #expect(section(L10n.tr("insp.section.gs")) == nil)
        #expect(section(L10n.tr("insp.section.gm")) == nil)
        #expect(section(L10n.tr("insp.section.xg")) == nil)

        // Seek / new selection on the same key: requested follows at once,
        // ports stay isolated (same channel on port 1 never leaks in).
        let moved = snapshot(
            backend: .mu2000, port: 0, channel: 0, program: 40, fallback: nil)
        let otherPort = snapshot(
            backend: .mu2000, port: 1, channel: 0, program: 99, fallback: nil)
        vm.channels = [moved.key: moved, otherPort.key: otherPort]
        #expect(
            row(L10n.tr("insp.row.requested"))?.value
                == "Prog 41")
    }

    // MARK: - I05 MT-32: ROM report row, patch/timbre, effects exclusion

    @Test @MainActor func mtROMRowPerReport() {
        let active = InstrumentInspectorView.mtROMRow(
            .active(
                MT32ROMSetInfo(
                    machineID: "MT32_NEW_V2", family: .mt32New,
                    controlDescription: "", pcmDescription: "",
                    controlSHA1: "", pcmSHA1: "")))
        #expect(active?.value == "MT-32 (new) · MT32_NEW_V2")
        #expect(active?.status == .applied)
        let fallback = InstrumentInspectorView.mtROMRow(
            .fallbackMapping(requestedMachineID: "MT32_OLD"))
        #expect(fallback?.value == L10n.tr("insp.mt.fallbackMapping"))
        #expect(fallback?.status == .approximate)
        let idle = InstrumentInspectorView.mtROMRow(.notInUse)
        #expect(idle == nil)
    }

    @Test @MainActor func builderMT32SectionAndEffectsExclusion() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let suite = "midi-inspector-mt32-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = SettingsStore(defaults: defaults)
        let engine = MIDIPlayerEngine(
            soundFontProfile: settings.soundFontProfile(), startAudio: false)
        let vm = PlayerViewModel(
            engine: engine, settings: settings,
            playlistStore: PlaylistStore(baseDirectory: root.appendingPathComponent("lists")),
            romLibrary: MT32ROMLibrary(directory: root.appendingPathComponent("roms")))
        let session = InstrumentSession()
        session.staffID = StaffID(port: 0, channel: 0)
        session.row = ScoreLayoutModel.Row(
            id: StaffID(port: 0, channel: 0), key: nil, part: nil,
            family: .other, clef: .treble)

        func row(_ label: String) -> InspectorRowData? {
            InstrumentInspectorView.sections(vm: vm, session: session)
                .flatMap(\.rows)
                .first { $0.label == label }
        }
        func section(_ title: String) -> InspectorSectionData? {
            InstrumentInspectorView.sections(vm: vm, session: session)
                .first { $0.title == title }
        }
        func metadata(custom: Bool, syx: String?) -> SongMetadata {
            SongMetadata(
                title: "t", formatDescription: "SMF Type 1", container: .smf,
                durationSeconds: 60, segmentCount: 1, trackCount: 1,
                standards: [.mt32], allSegmentsMT32: true,
                mt32CustomTimbres: custom, mt32SyxBankName: syx)
        }

        var snap = snapshot(backend: .mt32, program: 12, fallback: nil)
        snap.presetName = "Custom Piano"
        vm.channels = [snap.key: snap]
        vm.songMetadata = metadata(custom: true, syx: "GAME.SYX")

        #expect(section(L10n.tr("insp.section.mt32")) != nil)
        func mtRow(_ label: String) -> InspectorRowData? {
            section(L10n.tr("insp.section.mt32"))?.rows.first { $0.label == label }
        }
        let custom = L10n.tr("ui.87eb3a54d8")
        #expect(row(custom) == nil)
        snap.presetOrigin = .customTimbre
        vm.channels = [snap.key: snap]
        #expect(row(custom)?.value == "GAME.SYX")
        snap.presetOrigin = nil
        vm.channels = [snap.key: snap]
        #expect(row(custom) == nil)
        #expect(mtRow(L10n.tr("insp.row.mtROM")) == nil)
        #expect(mtRow(L10n.tr("insp.row.mtPart")) == nil)
        #expect(mtRow(L10n.tr("insp.row.mtSongBank")) == nil)
        #expect(mtRow(L10n.tr("insp.row.mtPatch"))?.value == "Patch 13")
        #expect(mtRow(L10n.tr("insp.row.mtPatch"))?.status == .requested)
        #expect(mtRow(L10n.tr("insp.row.mtPartial")) == nil)
        // No FluidSynth/MU2000 section leaks into MT-32 playback.
        #expect(section(L10n.tr("insp.section.gs")) == nil)
        #expect(section(L10n.tr("insp.section.gm")) == nil)
        #expect(section(L10n.tr("insp.section.xg")) == nil)
        #expect(section(L10n.tr("insp.section.mu2000")) == nil)

        func name() throws -> String {
            let selected = try #require(session.row)
            return InstrumentInspectorView.panelTitle(row: selected, live: snap, vm: vm)
        }
        #expect(try name() == "Custom Piano")
        snap.presetName = "Renamed Timbre"
        vm.channels = [snap.key: snap]
        #expect(try name() == "Renamed Timbre")
        // A song-specific rename takes precedence, without repeating the heading.
        func installNames(_ names: [UInt8: String]) {
            let part = ScorePart(
                backend: 0, destPort: 0, destChannel: 0, isDrum: false,
                program: 12, bankMSB: nil, bankLSB: nil, presetName: "Custom Piano",
                family: .other, clef: .treble,
                lowPitch: 60, highPitch: 72, noteCount: 1,
                programNames: names)
            session.row = ScoreLayoutModel.Row(
                id: StaffID(port: 0, channel: 0), key: nil, part: part,
                family: .other, clef: .treble)
        }
        installNames([12: "Custom Piano"])
        #expect(try name() == "Custom Piano")
        installNames([12: "Renamed Timbre"])
        #expect(try name() == "Renamed Timbre")
        #expect(mtRow(L10n.tr("insp.row.mtTimbre")) == nil)
        #expect(row(L10n.tr("insp.row.name")) == nil)
        #expect(row(L10n.tr("insp.row.chorusSend")) == nil)
        #expect(row(L10n.tr("insp.row.delaySend")) == nil)
        #expect(row(L10n.tr("insp.row.reverbType")) == nil)
        #expect(row(L10n.tr("insp.row.mtReverbMode")) == nil)
        #expect(row(L10n.tr("insp.row.mtReverbTime")) == nil)
        #expect(row(L10n.tr("insp.row.mtReverbLevel")) == nil)
        let globalField = L10n.tr("insp.row.globalField")
        vm.updateMixerSettings { $0.crossfeed = true }
        #expect(row(globalField) == nil)
        #expect(section(L10n.tr("insp.tab.effects")) == nil)
        vm.songMetadata = metadata(custom: false, syx: nil)
        #expect(mtRow(L10n.tr("insp.row.mtSongBank")) == nil)
        vm.songMetadata = metadata(custom: true, syx: nil)
        #expect(mtRow(L10n.tr("insp.row.mtSongBank")) == nil)
        vm.songMetadata = nil
        #expect(mtRow(L10n.tr("insp.row.mtSongBank")) == nil)
        let moved = snapshot(backend: .mt32, program: 40, fallback: nil)
        vm.channels = [moved.key: moved]
        #expect(
            mtRow(L10n.tr("insp.row.mtPatch"))?.value == "Patch 41")
        #expect(mtRow(L10n.tr("insp.row.mtPart")) == nil)
        #expect(mtRow(L10n.tr("insp.row.mtTimbre")) == nil)
    }

    // MARK: - I06 YMF262 FM: omit global banks and isolate backends

    @Test @MainActor func builderFMSectionMelodicPercussionAndIsolation() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let suite = "midi-inspector-fm-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = SettingsStore(defaults: defaults)
        let engine = MIDIPlayerEngine(
            soundFontProfile: settings.soundFontProfile(), startAudio: false)
        let vm = PlayerViewModel(
            engine: engine, settings: settings,
            playlistStore: PlaylistStore(baseDirectory: root.appendingPathComponent("lists")),
            romLibrary: MT32ROMLibrary(directory: root.appendingPathComponent("roms")))
        let session = InstrumentSession()
        session.staffID = StaffID(port: 0, channel: 0)
        session.row = ScoreLayoutModel.Row(
            id: StaffID(port: 0, channel: 0), key: nil, part: nil,
            family: .other, clef: .treble)

        func row(_ label: String) -> InspectorRowData? {
            InstrumentInspectorView.sections(vm: vm, session: session)
                .flatMap(\.rows)
                .first { $0.label == label }
        }
        func section(_ title: String) -> InspectorSectionData? {
            InstrumentInspectorView.sections(vm: vm, session: session)
                .first { $0.title == title }
        }
        settings.oplBankPath = "/tmp/custom.wopl"
        var snap = snapshot(backend: .ymf262, program: 12, isDrum: false, volume: 90)
        snap.presetName = "Program 13"
        snap.peakL = 0.99
        snap.peakR = 0.98
        vm.channels = [snap.key: snap]

        #expect(section(L10n.tr("insp.section.fm")) == nil)
        #expect(row(L10n.tr("insp.row.drum"))?.value == L10n.tr("insp.value.melodic"))
        #expect(row(L10n.tr("insp.row.fmVoice")) == nil)
        #expect(row(L10n.tr("insp.row.fmOperators")) == nil)
        #expect(section(L10n.tr("insp.section.gs")) == nil)
        #expect(section(L10n.tr("insp.section.gm")) == nil)
        #expect(section(L10n.tr("insp.section.xg")) == nil)
        #expect(section(L10n.tr("insp.section.mu2000")) == nil)
        #expect(section(L10n.tr("insp.section.mt32")) == nil)
        #expect(row(L10n.tr("insp.row.volume"))?.value == "90")
        #expect(row(L10n.tr("insp.row.reverbSend")) == nil)
        #expect(row(L10n.tr("insp.row.chorusSend")) == nil)
        #expect(row(L10n.tr("insp.row.delaySend")) == nil)
        #expect(row(L10n.tr("insp.row.reverbType")) == nil)
        let globalField = L10n.tr("insp.row.globalField")
        vm.updateMixerSettings { $0.crossfeed = true }
        #expect(row(globalField) == nil)
        #expect(section(L10n.tr("insp.tab.effects")) == nil)
        snap.isDrum = true
        vm.channels = [snap.key: snap]
        #expect(row(L10n.tr("insp.row.drum"))?.value == L10n.tr("insp.value.drumKit"))
        #expect(row(L10n.tr("insp.row.fmVoice")) == nil)
        let mt = snapshot(backend: .mt32, program: 12)
        vm.channels = [mt.key: mt]
        #expect(section(L10n.tr("insp.section.fm")) == nil)
        #expect(section(L10n.tr("insp.section.mt32")) != nil)
    }

    @Test @MainActor func builderYmf262BundledCustomAndSwitch() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let suite = "midi-inspector-ymf262-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = SettingsStore(defaults: defaults)
        let engine = MIDIPlayerEngine(
            soundFontProfile: settings.soundFontProfile(), startAudio: false)
        let vm = PlayerViewModel(
            engine: engine, settings: settings,
            playlistStore: PlaylistStore(baseDirectory: root.appendingPathComponent("lists")),
            romLibrary: MT32ROMLibrary(directory: root.appendingPathComponent("roms")))
        let session = InstrumentSession()
        session.staffID = StaffID(port: 0, channel: 0)
        session.row = ScoreLayoutModel.Row(
            id: StaffID(port: 0, channel: 0), key: nil, part: nil,
            family: .other, clef: .treble)

        func row(_ label: String) -> InspectorRowData? {
            InstrumentInspectorView.sections(vm: vm, session: session)
                .flatMap(\.rows)
                .first { $0.label == label }
        }
        // A global WOPL selection is not a confirmed custom preset for this channel.
        let fm = snapshot(backend: .ymf262, program: 12)
        vm.channels = [fm.key: fm]
        #expect(row(L10n.tr("insp.row.fmBank")) == nil)
        settings.oplBankPath = "/tmp/custom.wopl"
        #expect(row(L10n.tr("insp.row.fmBank")) == nil)
        settings.oplBankPath = nil
        #expect(row(L10n.tr("insp.row.fmBank")) == nil)
        let mt = snapshot(backend: .mt32, program: 12)
        vm.channels = [mt.key: mt]
        #expect(row(L10n.tr("insp.row.fmBank")) == nil)
    }

    // MARK: - I08 OPNA/PC-98: PLAY5/DK4 voices, placeholder exclusion

    @Test @MainActor func builderOPNAFormatsVoicesAndHiddenPlaceholders() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let suite = "midi-inspector-opna-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = SettingsStore(defaults: defaults)
        let engine = MIDIPlayerEngine(
            soundFontProfile: settings.soundFontProfile(), startAudio: false)
        let vm = PlayerViewModel(
            engine: engine, settings: settings,
            playlistStore: PlaylistStore(baseDirectory: root.appendingPathComponent("lists")),
            romLibrary: MT32ROMLibrary(directory: root.appendingPathComponent("roms")))
        let session = InstrumentSession()

        func row(_ label: String) -> InspectorRowData? {
            InstrumentInspectorView.sections(vm: vm, session: session)
                .flatMap(\.rows)
                .first { $0.label == label }
        }
        func section(_ title: String) -> InspectorSectionData? {
            InstrumentInspectorView.sections(vm: vm, session: session)
                .first { $0.title == title }
        }
        func opnaRow(_ label: String) -> InspectorRowData? {
            row(label)
        }
        func metadata(container: SongContainer) -> SongMetadata {
            SongMetadata(
                title: "t", formatDescription: "X", container: container,
                durationSeconds: 60, segmentCount: 1, trackCount: 6,
                standards: [.gm1], allSegmentsMT32: false)
        }
        // Both converters map six channels onto the YM2203 backend:
        // 0-2 FM, 3-5 SSG. Snapshot controls stay at generic defaults
        // (volume 100 / pan 64 / bend center) over those events.
        func show(channel: UInt8, container: SongContainer) {
            session.staffID = StaffID(port: 0, channel: channel)
            session.row = ScoreLayoutModel.Row(
                id: StaffID(port: 0, channel: channel), key: nil, part: nil,
                family: .other, clef: .treble)
            var snap = snapshot(
                backend: .opna, channel: channel, program: 5, volume: 100,
                reverbSend: 40)
            snap.presetName = "Program 6"
            vm.channels = [snap.key: snap]
            vm.songMetadata = metadata(container: container)
        }

        // PLAY5 FM voice 1: format/kind wired, definition hidden,
        // and no synthesized MIDI placeholder shown as a real value.
        show(channel: 0, container: .play5)
        #expect(section(L10n.tr("insp.section.opna")) != nil)
        #expect(
            opnaRow(L10n.tr("insp.row.opnaFormat"))?.value
                == L10n.tr("insp.opna.play5"))
        #expect(
            opnaRow(L10n.tr("insp.row.opnaVoiceKind"))?.value
                == "\(L10n.tr("insp.opna.fm")) 1")
        #expect(opnaRow(L10n.tr("insp.row.opnaVoice")) == nil)
        #expect(opnaRow(L10n.tr("insp.row.fmAlgorithm")) == nil)
        #expect(opnaRow(L10n.tr("insp.row.fmFeedback")) == nil)
        #expect(opnaRow(L10n.tr("insp.row.opnaEnvelope")) == nil)
        #expect(opnaRow(L10n.tr("insp.row.opnaLFO")) == nil)
        #expect(row(L10n.tr("insp.row.requested")) == nil)
        #expect(row(L10n.tr("insp.row.name")) == nil)
        #expect(row(L10n.tr("insp.row.volume")) == nil)
        #expect(row(L10n.tr("insp.row.pan")) == nil)
        #expect(row(L10n.tr("insp.row.bend")) == nil)
        #expect(row(L10n.tr("insp.row.reverbSend")) == nil)
        #expect(row(L10n.tr("insp.row.chorusSend")) == nil)
        #expect(row(L10n.tr("insp.row.delaySend")) == nil)
        let globalField = L10n.tr("insp.row.globalField")
        vm.updateMixerSettings { $0.crossfeed = true }
        #expect(row(globalField) == nil)
        #expect(section(L10n.tr("insp.tab.effects")) == nil)
        #expect(section(L10n.tr("insp.section.fm")) == nil)
        #expect(section(L10n.tr("insp.section.mt32")) == nil)

        // DK4 SSG voice 3 (the last row): section opens from the last
        // staff row, FM-only definition rows are excluded for SSG.
        show(channel: 5, container: .dk4)
        #expect(section(L10n.tr("insp.section.opna")) != nil)
        #expect(
            opnaRow(L10n.tr("insp.row.opnaFormat"))?.value
                == L10n.tr("insp.opna.dk4"))
        #expect(
            opnaRow(L10n.tr("insp.row.opnaVoiceKind"))?.value
                == "\(L10n.tr("insp.opna.ssg")) 3")
        #expect(opnaRow(L10n.tr("insp.row.opnaEnvelope")) == nil)
        #expect(opnaRow(L10n.tr("insp.row.fmAlgorithm")) == nil)
        #expect(opnaRow(L10n.tr("insp.row.fmFeedback")) == nil)
        #expect(opnaRow(L10n.tr("insp.row.opnaLFO")) == nil)

        // Switch back within PLAY5 to SSG voice 1.
        show(channel: 3, container: .play5)
        #expect(
            opnaRow(L10n.tr("insp.row.opnaVoiceKind"))?.value
                == "\(L10n.tr("insp.opna.ssg")) 1")
        #expect(
            opnaRow(L10n.tr("insp.row.opnaFormat"))?.value
                == L10n.tr("insp.opna.play5"))

        // Forced OPNA backend on a non-OPNA container: format row is
        // omitted, as it is when song metadata is missing.
        show(channel: 0, container: .smf)
        #expect(opnaRow(L10n.tr("insp.row.opnaFormat")) == nil)
        vm.songMetadata = nil
        #expect(opnaRow(L10n.tr("insp.row.opnaFormat")) == nil)
        // Backend isolation: switching away removes the OPNA section.
        let fluid = snapshot(backend: .fluidsynth, channel: 0, program: 0)
        vm.channels = [fluid.key: fluid]
        #expect(section(L10n.tr("insp.section.opna")) == nil)
    }

    // MARK: - I09 system source: device proof, zero vs unknown, fallback/switch

    @Test @MainActor func builderAUSectionZeroFallbackAndSwitch() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let suite = "midi-inspector-au-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = SettingsStore(defaults: defaults)
        let engine = MIDIPlayerEngine(
            soundFontProfile: settings.soundFontProfile(), startAudio: false)
        let vm = PlayerViewModel(
            engine: engine, settings: settings,
            playlistStore: PlaylistStore(baseDirectory: root.appendingPathComponent("lists")),
            romLibrary: MT32ROMLibrary(directory: root.appendingPathComponent("roms")))
        let session = InstrumentSession()
        session.staffID = StaffID(port: 0, channel: 0)
        session.row = ScoreLayoutModel.Row(
            id: StaffID(port: 0, channel: 0), key: nil, part: nil,
            family: .other, clef: .treble)

        func row(_ label: String) -> InspectorRowData? {
            InstrumentInspectorView.sections(vm: vm, session: session)
                .flatMap(\.rows)
                .first { $0.label == label }
        }
        func section(_ title: String) -> InspectorSectionData? {
            InstrumentInspectorView.sections(vm: vm, session: session)
                .first { $0.title == title }
        }

        var snap = snapshot(
            backend: .audiounit, channel: 0, program: 0, volume: 0,
            reverbSend: 0, chorusSend: 0)
        snap.pan = 0
        snap.presetName = "Program 1"
        vm.channels = [snap.key: snap]
        vm.backendSelection = .fixed(.audiounit)

        #expect(section(L10n.tr("insp.section.au")) != nil)
        #expect(
            row(L10n.tr("insp.row.auDevice"))?.value
                == L10n.tr("insp.au.dlsDevice"))
        #expect(row(L10n.tr("insp.row.auDevice"))?.status == .applied)
        #expect(
            row(L10n.tr("insp.row.auSetting"))?.value
                == L10n.tr("insp.au.settingFixed"))
        #expect(row(L10n.tr("insp.row.auSetting"))?.status != .applied)
        #expect(row(L10n.tr("insp.row.auBank")) == nil)
        #expect(row(L10n.tr("insp.row.auVoice")) == nil)
        #expect(row(L10n.tr("insp.row.auReadback")) == nil)
        #expect(row(L10n.tr("insp.row.volume"))?.value == "0")
        #expect(row(L10n.tr("insp.row.volume"))?.status == .requested)
        #expect(row(L10n.tr("insp.row.pan"))?.status == .requested)
        #expect(
            row(L10n.tr("insp.row.pan"))?.value
                != L10n.tr("insp.value.unknown"))
        #expect(row(L10n.tr("insp.row.bend"))?.value == "0")
        #expect(section(L10n.tr("insp.tab.effects")) == nil)
        #expect(
            row(L10n.tr("insp.row.drum"))?.value
                == L10n.tr("insp.value.melodic"))
        #expect(section(L10n.tr("insp.section.opna")) == nil)
        vm.channels = [:]
        #expect(row(L10n.tr("insp.row.volume")) == nil)
        #expect(section(L10n.tr("insp.section.au")) == nil)
        vm.channels = [snap.key: snap]

        // Setting/actual mismatch: automatic selection + actual AU
        // snapshot still shows the section (actual wins); the setting
        // row follows the selection only.
        vm.backendSelection = .automatic
        #expect(section(L10n.tr("insp.section.au")) != nil)
        #expect(row(L10n.tr("insp.row.auDevice"))?.status == .applied)
        #expect(
            row(L10n.tr("insp.row.auSetting"))?.value
                == L10n.tr("insp.au.settingAuto"))

        // Fixed AU selection + actual FluidSynth snapshot: no AU
        // section (a failed AU build never reaches a snapshot; the
        // section follows the actual backend only).
        vm.backendSelection = .fixed(.audiounit)
        let fluid = snapshot(backend: .fluidsynth, channel: 0, program: 0)
        vm.channels = [fluid.key: fluid]
        #expect(section(L10n.tr("insp.section.au")) == nil)

        // No format metadata: show the OPNA voice in the summary, not an empty disclosure.
        let opna = snapshot(backend: .opna, channel: 0, program: 5, isDrum: true)
        vm.channels = [opna.key: opna]
        #expect(section(L10n.tr("insp.section.au")) == nil)
        #expect(section(L10n.tr("insp.section.opna")) == nil)
        #expect(row(L10n.tr("insp.row.opnaVoiceKind"))?.value == "\(L10n.tr("insp.opna.fm")) 1")
    }

    @Test @MainActor func builderOPNAHidesSharedDrumRowsAndTitle() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let suite = "midi-inspector-opna-title-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = SettingsStore(defaults: defaults)
        let engine = MIDIPlayerEngine(
            soundFontProfile: settings.soundFontProfile(), startAudio: false)
        let vm = PlayerViewModel(
            engine: engine, settings: settings,
            playlistStore: PlaylistStore(baseDirectory: root.appendingPathComponent("lists")),
            romLibrary: MT32ROMLibrary(directory: root.appendingPathComponent("roms")))
        let session = InstrumentSession()
        session.staffID = StaffID(port: 0, channel: 0)
        let part = ScorePart(
            backend: 0, destPort: 0, destChannel: 0, isDrum: false,
            program: 5, bankMSB: nil, bankLSB: nil,
            presetName: "Acoustic Grand Piano",
            family: .other, clef: .treble,
            lowPitch: 60, highPitch: 72, noteCount: 1)
        let rowVal = ScoreLayoutModel.Row(
            id: StaffID(port: 0, channel: 0), key: nil, part: part,
            family: .other, clef: .treble)
        session.row = rowVal
        vm.songMetadata = SongMetadata(
            title: "t", formatDescription: "X", container: .play5,
            durationSeconds: 60, segmentCount: 1, trackCount: 6,
            standards: [.gm1], allSegmentsMT32: false)

        func row(_ label: String) -> InspectorRowData? {
            InstrumentInspectorView.sections(vm: vm, session: session)
                .flatMap(\.rows)
                .first { $0.label == label }
        }

        // Even with isDrum=true in the double, OPNA hides both shared
        // drum rows and the title never shows a MIDI placeholder name.
        var snap = snapshot(backend: .opna, channel: 0, program: 5, isDrum: true)
        snap.presetName = "Program 6"
        vm.channels = [snap.key: snap]
        #expect(row(L10n.tr("insp.row.drum")) == nil)
        #expect(row(L10n.tr("insp.row.rhythmPart")) == nil)
        let opnaTitle = InstrumentInspectorView.panelTitle(
            row: rowVal, live: snap, vm: vm)
        #expect(opnaTitle == StaffID(port: 0, channel: 0).label)
        #expect(opnaTitle != "Acoustic Grand Piano")
        #expect(opnaTitle != "Program 6")

        // Shared-row switch back to a MIDI backend: rows and the
        // instrument-name title return.
        var fluid = snapshot(
            backend: .fluidsynth, channel: 0, program: 5, isDrum: true)
        fluid.presetName = "Custom Piano"
        vm.channels = [fluid.key: fluid]
        #expect(
            row(L10n.tr("insp.row.drum"))?.value
                == L10n.tr("insp.value.drumKit"))
        #expect(row(L10n.tr("insp.row.rhythmPart")) == nil)
        #expect(
            InstrumentInspectorView.panelTitle(row: rowVal, live: fluid, vm: vm)
                == "Custom Piano")
    }
}
