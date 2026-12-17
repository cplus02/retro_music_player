// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import Foundation
import MidiEngineKit
@testable import MidiPlayerAppKit
import Testing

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

    // MARK: - Builder statuses without live telemetry

    @Test @MainActor func builderMarksUnreportedWithoutLiveSnapshot() throws {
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

        func row(_ tab: InspectorTab, _ label: String) -> InspectorRowData? {
            InstrumentInspectorView.sections(tab: tab, vm: vm, session: session)
                .flatMap(\.rows)
                .first { $0.label == label }
        }

        // Effects: CC91/93 need live values; CC94 and every per-port
        // parameter are unreported with reasons, never invented.
        #expect(row(.effects, L10n.tr("insp.row.delaySend"))?.status == .unreported)
        #expect(row(.effects, L10n.tr("insp.row.delaySend"))?.note != nil)
        #expect(row(.effects, L10n.tr("insp.row.reverbType"))?.status == .unreported)
        #expect(row(.effects, L10n.tr("insp.row.delayFeedback"))?.status == .unreported)
        #expect(row(.overview, L10n.tr("insp.row.downgrade"))?.status == .unreported)
        // No backend: no dedicated section is shown at all (I04 rule —
        // only the relevant section appears, never a block of the
        // inapplicable rows of every other source).
        #expect(row(.source, L10n.tr("insp.row.cutoff")) == nil)
        #expect(row(.source, L10n.tr("insp.row.perDrum")) == nil)
        // Heights are computable for every tab.
        for tab in InspectorTab.allCases {
            let sections = InstrumentInspectorView.sections(tab: tab, vm: vm, session: session)
            #expect(InstrumentInspectorView.idealHeight(sections: sections) > 200)
        }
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

        func row(_ tab: InspectorTab, _ label: String) -> InspectorRowData? {
            InstrumentInspectorView.sections(tab: tab, vm: vm, session: session)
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
        #expect(row(.overview, L10n.tr("insp.row.standard"))?.value == "GM2")
        #expect(row(.overview, L10n.tr("insp.row.standard"))?.status == .applied)
        #expect(row(.overview, L10n.tr("insp.row.applied"))?.status == .unreported)
        #expect(row(.overview, L10n.tr("insp.row.applied"))?.note != nil)
        // Requested numbers must not leak into the applied row.
        #expect(
            row(.overview, L10n.tr("insp.row.applied"))?.value
                == L10n.tr("insp.value.unknown"))
        #expect(row(.overview, L10n.tr("insp.row.downgrade"))?.status == .unreported)
        #expect(row(.source, L10n.tr("insp.row.standard"))?.value == "GM2")
        #expect(row(.source, L10n.tr("insp.row.gmReset"))?.status == .unreported)
        #expect(row(.source, L10n.tr("insp.row.gmReset"))?.note != nil)
        // RPN 0,5 depth range is listed independently of CC1 modulation.
        #expect(row(.source, L10n.tr("insp.row.modDepthRange"))?.status == .unreported)
        #expect(row(.source, L10n.tr("insp.row.modDepthRange"))?.note != nil)
        // GM playback: the GS section is omitted entirely.
        #expect(row(.source, L10n.tr("insp.row.cutoff")) == nil)
        // Performance fields the snapshot does not carry stay unreported.
        #expect(row(.performance, L10n.tr("insp.row.expression"))?.status == .unreported)
        #expect(row(.performance, L10n.tr("insp.row.sustain"))?.status == .unreported)
        #expect(row(.performance, L10n.tr("insp.row.modulation"))?.status == .unreported)
        #expect(row(.performance, L10n.tr("insp.row.bendRange"))?.status == .unreported)
        #expect(row(.performance, L10n.tr("insp.row.tuning"))?.status == .unreported)
        #expect(row(.performance, L10n.tr("insp.row.volume"))?.status == .requested)

        // A resolver fallback trace is applied evidence.
        let fb = PresetFallbackInfo(
            kind: .variationToCapital, requestedCC0: 8, requestedCC32: 1,
            requestedProgram: 10, appliedBank: 0, appliedProgram: 10)
        let traced = snapshot(bankMSB: 8, bankLSB: 1, fallback: fb)
        vm.channels = [traced.key: traced]
        #expect(row(.overview, L10n.tr("insp.row.applied"))?.status == .applied)
        #expect(
            row(.overview, L10n.tr("insp.row.applied"))?.value == "Bank 0 · Prog 11")
        #expect(row(.overview, L10n.tr("insp.row.downgrade"))?.status == .approximate)

        // Switching the port back to GS: GM rows switch off, GS rows read.
        vm.soundFontEditor.soundFontReport = ActiveSoundFontReport(
            perPort: [
                PortSoundFontInfo(
                    destinationPort: 0, effectiveStandard: .gs,
                    loadedPaths: ["/tmp/GeneralUser-GS.sf2"], missingPaths: [])
            ],
            embeddedDLSOnTop: false)
        #expect(row(.overview, L10n.tr("insp.row.standard"))?.value == "GS")
        // GM section omitted once the port is GS again.
        #expect(row(.source, L10n.tr("insp.row.gmReset")) == nil)
        #expect(row(.source, L10n.tr("insp.row.modDepthRange")) == nil)
        #expect(row(.source, L10n.tr("insp.row.cutoff"))?.status == .unreported)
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

    @Test @MainActor func builderXGKindsAndVariationUnreported() throws {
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

        func row(_ tab: InspectorTab, _ label: String) -> InspectorRowData? {
            InstrumentInspectorView.sections(tab: tab, vm: vm, session: session)
                .flatMap(\.rows)
                .first { $0.label == label }
        }
        func xgRow(_ label: String) -> InspectorRowData? {
            InstrumentInspectorView.sections(tab: .source, vm: vm, session: session)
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
        #expect(row(.overview, L10n.tr("insp.row.standard"))?.value == "XG")
        #expect(row(.overview, L10n.tr("insp.row.standard"))?.status == .applied)
        #expect(
            xgRow(L10n.tr("insp.row.xgKind"))?.value == L10n.tr("insp.xg.sfxKit"))
        #expect(xgRow(L10n.tr("insp.row.xgKind"))?.status == .requested)
        // Variation type/connection/send and filter/envelope are not in
        // the snapshot: unreported, never labelled as Delay.
        #expect(xgRow(L10n.tr("insp.row.xgVariationType"))?.status == .unreported)
        #expect(xgRow(L10n.tr("insp.row.xgVarConnection"))?.status == .unreported)
        #expect(xgRow(L10n.tr("insp.row.xgVarSend"))?.status == .unreported)
        #expect(xgRow(L10n.tr("insp.row.cutoff"))?.status == .unreported)
        #expect(xgRow(L10n.tr("insp.row.perDrum"))?.status == .unreported)
        // XG playback: the GM section is omitted entirely.
        #expect(row(.source, L10n.tr("insp.row.gmReset")) == nil)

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
        #expect(row(.source, L10n.tr("insp.row.gmReset"))?.status == .unreported)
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

        func row(_ tab: InspectorTab, _ label: String) -> InspectorRowData? {
            InstrumentInspectorView.sections(tab: tab, vm: vm, session: session)
                .flatMap(\.rows)
                .first { $0.label == label }
        }
        func section(_ title: String) -> InspectorSectionData? {
            InstrumentInspectorView.sections(tab: .source, vm: vm, session: session)
                .first { $0.title == title }
        }

        let sfxKit = snapshot(
            backend: .mu2000, bankMSB: 126, isDrum: true, fallback: nil)
        vm.channels = [sfxKit.key: sfxKit]
        // Actual backend comes from the snapshot key, never FluidSynth state.
        #expect(
            row(.overview, L10n.tr("insp.row.backend"))?.value
                == BackendDescriptor(.mu2000).displayName)
        // Native chip path records no fallback: applied stays unknown.
        #expect(row(.overview, L10n.tr("insp.row.applied"))?.status == .unreported)
        #expect(
            row(.overview, L10n.tr("insp.row.applied"))?.value
                == L10n.tr("insp.value.unknown"))
        #expect(
            row(.overview, L10n.tr("insp.row.requested"))?.value
                == "Bank 126/0 · Prog 1")
        // MIDI-requested sends are wired; chip-internal state is not.
        #expect(row(.effects, L10n.tr("insp.row.reverbSend"))?.status == .requested)

        let mu = section(L10n.tr("insp.section.mu2000"))
        #expect(mu != nil)
        func muRow(_ label: String) -> InspectorRowData? {
            mu?.rows.first { $0.label == label }
        }
        #expect(muRow(L10n.tr("insp.row.xgKind"))?.value == L10n.tr("insp.xg.sfxKit"))
        #expect(muRow(L10n.tr("insp.row.xgKind"))?.status == .requested)
        #expect(muRow(L10n.tr("insp.row.reverbType"))?.status == .unreported)
        #expect(muRow(L10n.tr("insp.row.reverbType"))?.note != nil)
        #expect(muRow(L10n.tr("insp.row.muChorusType"))?.status == .unreported)
        #expect(muRow(L10n.tr("insp.row.xgVariationType"))?.status == .unreported)
        #expect(muRow(L10n.tr("insp.row.xgVarConnection"))?.status == .unreported)
        #expect(muRow(L10n.tr("insp.row.muInsertion"))?.status == .unreported)
        #expect(muRow(L10n.tr("insp.row.muEQ"))?.status == .unreported)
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
            row(.overview, L10n.tr("insp.row.requested"))?.value
                == "Bank 0/0 · Prog 41")
    }

    // MARK: - I05 MT-32: ROM report row, patch/timbre, effects exclusion

    @Test @MainActor func mtROMRowPerReport() {
        let active = InstrumentInspectorView.mtROMRow(
            .active(
                MT32ROMSetInfo(
                    machineID: "MT32_NEW_V2", family: .mt32New,
                    controlDescription: "", pcmDescription: "",
                    controlSHA1: "", pcmSHA1: "")))
        #expect(active.value == "MT-32 (new) · MT32_NEW_V2")
        #expect(active.status == .applied)
        let fallback = InstrumentInspectorView.mtROMRow(
            .fallbackMapping(requestedMachineID: "MT32_OLD"))
        #expect(fallback.value == L10n.tr("insp.mt.fallbackMapping"))
        #expect(fallback.status == .approximate)
        let idle = InstrumentInspectorView.mtROMRow(.notInUse)
        #expect(idle.value == L10n.tr("insp.value.unknown"))
        #expect(idle.status == .unreported)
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

        func row(_ tab: InspectorTab, _ label: String) -> InspectorRowData? {
            InstrumentInspectorView.sections(tab: tab, vm: vm, session: session)
                .flatMap(\.rows)
                .first { $0.label == label }
        }
        func section(_ title: String) -> InspectorSectionData? {
            InstrumentInspectorView.sections(tab: .source, vm: vm, session: session)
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
        // No ROM in the test double: report notInUse reads as unknown.
        #expect(
            mtRow(L10n.tr("insp.row.mtROM"))?.value == L10n.tr("insp.value.unknown"))
        // Part: destination port/channel is not the MT-32 Part (shadow
        // assignment can be reassigned by SysEx; no safe readback).
        #expect(mtRow(L10n.tr("insp.row.mtPart"))?.status == .unreported)
        #expect(
            mtRow(L10n.tr("insp.row.mtPart"))?.value == L10n.tr("insp.value.unknown"))
        #expect(
            mtRow(L10n.tr("insp.row.mtPart"))?.note
                == L10n.tr("insp.reason.noPartReadback"))
        #expect(mtRow(L10n.tr("insp.row.mtPatch"))?.value == "Patch 13")
        #expect(mtRow(L10n.tr("insp.row.mtPatch"))?.status == .requested)
        // Song-level bank: the .syx filename is a whole-song fact, not
        // this voice's applied timbre.
        #expect(mtRow(L10n.tr("insp.row.mtSongBank"))?.value == "GAME.SYX")
        #expect(mtRow(L10n.tr("insp.row.mtSongBank"))?.status != .applied)
        // Voice timbre: no song naming data installed for this row yet,
        // and the snapshot presetName alone (catalog lookup by requested
        // Bank/Program, blind to same-Program DT1 renames) is not used.
        #expect(mtRow(L10n.tr("insp.row.mtTimbre"))?.status == .unreported)
        #expect(
            mtRow(L10n.tr("insp.row.mtTimbre"))?.value == L10n.tr("insp.value.unknown"))
        #expect(
            mtRow(L10n.tr("insp.row.mtTimbre"))?.note
                == L10n.tr("insp.reason.noVoiceTimbre"))
        #expect(mtRow(L10n.tr("insp.row.mtPartial"))?.status == .unreported)
        // No FluidSynth/MU2000 section leaks into MT-32 playback.
        #expect(section(L10n.tr("insp.section.gs")) == nil)
        #expect(section(L10n.tr("insp.section.gm")) == nil)
        #expect(section(L10n.tr("insp.section.xg")) == nil)
        #expect(section(L10n.tr("insp.section.mu2000")) == nil)

        // Same-program rename via presetName only: the overview name
        // row (score-label path, part is nil here) follows it, but the
        // MT-32 voice-timbre row stays unreported without naming data.
        #expect(row(.overview, L10n.tr("insp.row.name"))?.value == "Custom Piano")
        snap.presetName = "Renamed Timbre"
        vm.channels = [snap.key: snap]
        #expect(row(.overview, L10n.tr("insp.row.name"))?.value == "Renamed Timbre")
        #expect(mtRow(L10n.tr("insp.row.mtTimbre"))?.status == .unreported)

        // Reliable voice name: song-aware per-program naming data
        // (DT1 replay). Installing it fills the voice row as requested;
        // a same-Program rename in that data is followed even while
        // the snapshot presetName stays stale at the old name.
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
        #expect(mtRow(L10n.tr("insp.row.mtTimbre"))?.value == "Custom Piano")
        #expect(mtRow(L10n.tr("insp.row.mtTimbre"))?.status == .requested)
        installNames([12: "Renamed Timbre"])
        #expect(mtRow(L10n.tr("insp.row.mtTimbre"))?.value == "Renamed Timbre")
        #expect(row(.overview, L10n.tr("insp.row.name"))?.value == "Renamed Timbre")

        // Effects tab: no GS chorus/delay sends, no per-port effect unit;
        // native reverb rows unreported, global field kept separate.
        #expect(row(.effects, L10n.tr("insp.row.chorusSend")) == nil)
        #expect(row(.effects, L10n.tr("insp.row.delaySend")) == nil)
        #expect(row(.effects, L10n.tr("insp.row.reverbType")) == nil)
        #expect(row(.effects, L10n.tr("insp.row.mtReverbMode"))?.status == .unreported)
        #expect(row(.effects, L10n.tr("insp.row.mtReverbTime"))?.status == .unreported)
        #expect(row(.effects, L10n.tr("insp.row.mtReverbLevel"))?.status == .unreported)
        let expectedGlobal: String
        if vm.soundStage.enabled {
            expectedGlobal = L10n.tr("insp.value.globalOn")
        } else {
            expectedGlobal = L10n.tr("insp.value.globalOff")
        }
        #expect(row(.effects, L10n.tr("insp.row.globalField"))?.value == expectedGlobal)

        // Song-level cases stay separate from the voice row: no custom
        // timbres reads 無 at song level (never "applied" for the voice),
        // embedded DT1 has no .syx name, and missing metadata is
        // unreported. The voice name from naming data is unaffected.
        vm.songMetadata = metadata(custom: false, syx: nil)
        #expect(
            mtRow(L10n.tr("insp.row.mtSongBank"))?.value == L10n.tr("insp.value.none"))
        #expect(mtRow(L10n.tr("insp.row.mtSongBank"))?.status != .applied)
        #expect(mtRow(L10n.tr("insp.row.mtTimbre"))?.value == "Renamed Timbre")

        vm.songMetadata = metadata(custom: true, syx: nil)
        #expect(
            mtRow(L10n.tr("insp.row.mtSongBank"))?.value
                == L10n.tr("insp.mt.embeddedDT1"))

        vm.songMetadata = nil
        #expect(mtRow(L10n.tr("insp.row.mtSongBank"))?.status == .unreported)
        #expect(
            mtRow(L10n.tr("insp.row.mtSongBank"))?.note
                == L10n.tr("insp.reason.noSongInfo"))
        vm.songMetadata = metadata(custom: true, syx: "GAME.SYX")

        // Program change only: Patch follows the new Program, Part
        // stays unreported (this does not simulate a shadow-memory
        // Part reassignment, and MT-32 reset is likewise unverified —
        // neither has a safe readback in the snapshot).
        let moved = snapshot(backend: .mt32, program: 40, fallback: nil)
        vm.channels = [moved.key: moved]
        #expect(
            mtRow(L10n.tr("insp.row.mtPatch"))?.value == "Patch 41")
        #expect(mtRow(L10n.tr("insp.row.mtPart"))?.status == .unreported)
        #expect(mtRow(L10n.tr("insp.row.mtTimbre"))?.status == .unreported)
    }

    // MARK: - I06 ADLMIDI/OPL3 FM: unreported bank/voice, setting row, isolation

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

        func row(_ tab: InspectorTab, _ label: String) -> InspectorRowData? {
            InstrumentInspectorView.sections(tab: tab, vm: vm, session: session)
                .flatMap(\.rows)
                .first { $0.label == label }
        }
        func section(_ title: String) -> InspectorSectionData? {
            InstrumentInspectorView.sections(tab: .source, vm: vm, session: session)
                .first { $0.title == title }
        }
        func fmRow(_ label: String) -> InspectorRowData? {
            section(L10n.tr("insp.section.fm"))?.rows.first { $0.label == label }
        }

        var snap = snapshot(backend: .adlmidi, program: 12, isDrum: false, volume: 90)
        // The factory builds FM backends with an empty preset catalog,
        // so the snapshot name is only the Program placeholder. Peaks
        // are the gated mix peak and must never surface as voice data.
        snap.presetName = "Program 13"
        snap.peakL = 0.99
        snap.peakR = 0.98
        vm.channels = [snap.key: snap]

        #expect(section(L10n.tr("insp.section.fm")) != nil)
        let fmReason = L10n.tr("insp.reason.noFMReadback")
        #expect(fmRow(L10n.tr("insp.row.fmBank"))?.status == .unreported)
        #expect(fmRow(L10n.tr("insp.row.fmBank"))?.note == fmReason)
        #expect(fmRow(L10n.tr("insp.row.fmVoice"))?.status == .unreported)
        #expect(fmRow(L10n.tr("insp.row.fmVoice"))?.note == fmReason)
        #expect(fmRow(L10n.tr("insp.row.fmAlgorithm"))?.status == .unreported)
        #expect(fmRow(L10n.tr("insp.row.fmOperators"))?.status == .unreported)
        #expect(fmRow(L10n.tr("insp.row.fmFeedback"))?.status == .unreported)
        #expect(fmRow(L10n.tr("insp.row.fmVibrato"))?.status == .unreported)
        #expect(fmRow(L10n.tr("insp.row.fmTremolo"))?.status == .unreported)
        #expect(fmRow(L10n.tr("insp.row.fmTremolo"))?.note == fmReason)
        // Engine row is the user setting, never applied evidence; the
        // resolved backend stays on the base backend row.
        let expectedEngine: String
        if vm.settings.fmEngine == .opl3 {
            expectedEngine = L10n.tr("insp.fm.engineBuiltIn")
        } else {
            expectedEngine = L10n.tr("insp.fm.engineLib")
        }
        #expect(fmRow(L10n.tr("insp.row.fmEngine"))?.value == expectedEngine)
        #expect(fmRow(L10n.tr("insp.row.fmEngine"))?.status != .applied)
        // No other backend's section leaks into FM playback.
        #expect(section(L10n.tr("insp.section.gs")) == nil)
        #expect(section(L10n.tr("insp.section.gm")) == nil)
        #expect(section(L10n.tr("insp.section.xg")) == nil)
        #expect(section(L10n.tr("insp.section.mu2000")) == nil)
        #expect(section(L10n.tr("insp.section.mt32")) == nil)
        // Melodic now; mix peaks do not replace the voice volume.
        #expect(
            row(.source, L10n.tr("insp.row.rhythmPart"))?.value
                == L10n.tr("insp.value.no"))
        #expect(row(.performance, L10n.tr("insp.row.volume"))?.value == "90")
        // Effects tab: FM engines have no reverb/chorus/delay units.
        #expect(row(.effects, L10n.tr("insp.row.reverbSend")) == nil)
        #expect(row(.effects, L10n.tr("insp.row.chorusSend")) == nil)
        #expect(row(.effects, L10n.tr("insp.row.delaySend")) == nil)
        #expect(row(.effects, L10n.tr("insp.row.reverbType")) == nil)
        let expectedGlobal: String
        if vm.soundStage.enabled {
            expectedGlobal = L10n.tr("insp.value.globalOn")
        } else {
            expectedGlobal = L10n.tr("insp.value.globalOff")
        }
        #expect(row(.effects, L10n.tr("insp.row.globalField"))?.value == expectedGlobal)

        // Percussion switch: the base rhythm-part row flips, the FM
        // section stays, and the voice name remains honestly unreported.
        snap.isDrum = true
        vm.channels = [snap.key: snap]
        #expect(
            row(.source, L10n.tr("insp.row.rhythmPart"))?.value
                == L10n.tr("insp.value.yes"))
        #expect(section(L10n.tr("insp.section.fm")) != nil)
        #expect(fmRow(L10n.tr("insp.row.fmVoice"))?.status == .unreported)

        // The resolved in-house OPL3 backend shares the FM section
        // (two-engine switch cleanliness is I07, not verified here).
        let opl = snapshot(backend: .opl3, program: 12, isDrum: true)
        vm.channels = [opl.key: opl]
        #expect(section(L10n.tr("insp.section.fm")) != nil)

        // Backend isolation: switching away removes the FM section.
        let mt = snapshot(backend: .mt32, program: 12)
        vm.channels = [mt.key: mt]
        #expect(section(L10n.tr("insp.section.fm")) == nil)
        #expect(section(L10n.tr("insp.section.mt32")) != nil)
    }

    // MARK: - I07 built-in OPL3: snapshot-key proof, fallback, bidirectional switch

    @Test @MainActor func builderBuiltInOPL3FallbackAndSwitch() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let suite = "midi-inspector-opl3-\(UUID().uuidString)"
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

        func row(_ tab: InspectorTab, _ label: String) -> InspectorRowData? {
            InstrumentInspectorView.sections(tab: tab, vm: vm, session: session)
                .flatMap(\.rows)
                .first { $0.label == label }
        }
        func fmRow(_ label: String) -> InspectorRowData? {
            row(.source, label)
        }
        func assertTrimsAbsent() {
            #expect(fmRow(L10n.tr("insp.row.oplSmart")) == nil)
            #expect(fmRow(L10n.tr("insp.row.oplHonky")) == nil)
            #expect(fmRow(L10n.tr("insp.row.oplModTrem")) == nil)
        }

        settings.fmEngine = .opl3
        settings.oplSmartClarity = 0.5
        settings.oplHonkyTrim = true
        settings.oplModTremoloTrim = false

        // Fallback mismatch: the setting asks for the built-in engine
        // but the snapshot key is .adlmidi (OPL3Backend.make fell back
        // to libADLMIDI), so no Fat Man bank and no built-in-only
        // rows may appear; the engine row stays a setting display.
        let adl = snapshot(backend: .adlmidi, program: 12)
        vm.channels = [adl.key: adl]
        #expect(fmRow(L10n.tr("insp.row.fmBank"))?.status == .unreported)
        #expect(
            fmRow(L10n.tr("insp.row.fmBank"))?.value == L10n.tr("insp.value.unknown"))
        #expect(
            fmRow(L10n.tr("insp.row.fmEngine"))?.value
                == L10n.tr("insp.fm.engineBuiltIn"))
        #expect(fmRow(L10n.tr("insp.row.fmEngine"))?.status != .applied)
        assertTrimsAbsent()

        // Actual built-in engine (snapshot key .opl3 proves the
        // bundled fatman.wopl loaded): bank applied, trim settings
        // shown as settings, voice definition still unreported.
        let opl = snapshot(backend: .opl3, program: 12)
        vm.channels = [opl.key: opl]
        #expect(
            fmRow(L10n.tr("insp.row.fmBank"))?.value == L10n.tr("insp.fm.bankFatMan"))
        #expect(fmRow(L10n.tr("insp.row.fmBank"))?.status == .applied)
        #expect(fmRow(L10n.tr("insp.row.oplSmart"))?.value == "0.50")
        #expect(fmRow(L10n.tr("insp.row.oplSmart"))?.status != .applied)
        #expect(
            fmRow(L10n.tr("insp.row.oplHonky"))?.value == L10n.tr("insp.value.yes"))
        #expect(
            fmRow(L10n.tr("insp.row.oplModTrem"))?.value == L10n.tr("insp.value.no"))
        #expect(fmRow(L10n.tr("insp.row.fmVoice"))?.status == .unreported)
        #expect(fmRow(L10n.tr("insp.row.fmOperators"))?.status == .unreported)
        #expect(row(.effects, L10n.tr("insp.row.chorusSend")) == nil)

        // Reverse mismatch: setting back to libADLMIDI while the
        // actual backend is still built-in — the applied bank follows
        // the snapshot key, not the setting.
        settings.fmEngine = .adlmidi
        #expect(fmRow(L10n.tr("insp.row.fmBank"))?.status == .applied)
        #expect(
            fmRow(L10n.tr("insp.row.fmEngine"))?.value
                == L10n.tr("insp.fm.engineLib"))

        // Switch back to libADLMIDI: every built-in-only row is gone.
        vm.channels = [adl.key: adl]
        #expect(fmRow(L10n.tr("insp.row.fmBank"))?.status == .unreported)
        assertTrimsAbsent()
    }

    // MARK: - I08 OPNA/PC-98: PLAY5/DK4 voices, placeholder exclusion

    @Test @MainActor func builderOPNAFormatsVoicesAndPlaceholders() throws {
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

        func row(_ tab: InspectorTab, _ label: String) -> InspectorRowData? {
            InstrumentInspectorView.sections(tab: tab, vm: vm, session: session)
                .flatMap(\.rows)
                .first { $0.label == label }
        }
        func section(_ title: String) -> InspectorSectionData? {
            InstrumentInspectorView.sections(tab: .source, vm: vm, session: session)
                .first { $0.title == title }
        }
        func opnaRow(_ label: String) -> InspectorRowData? {
            row(.source, label)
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

        // PLAY5 FM voice 1: format/kind wired, definition unreported,
        // and no synthesized MIDI placeholder shown as a real value.
        show(channel: 0, container: .play5)
        #expect(section(L10n.tr("insp.section.opna")) != nil)
        #expect(
            opnaRow(L10n.tr("insp.row.opnaFormat"))?.value
                == L10n.tr("insp.opna.play5"))
        #expect(
            opnaRow(L10n.tr("insp.row.opnaVoiceKind"))?.value
                == "\(L10n.tr("insp.opna.fm")) 1")
        let opnaReason = L10n.tr("insp.reason.noOPNAReadback")
        #expect(opnaRow(L10n.tr("insp.row.opnaVoice"))?.status == .unreported)
        #expect(opnaRow(L10n.tr("insp.row.opnaVoice"))?.note == opnaReason)
        #expect(opnaRow(L10n.tr("insp.row.fmAlgorithm"))?.status == .unreported)
        #expect(opnaRow(L10n.tr("insp.row.fmFeedback"))?.status == .unreported)
        #expect(opnaRow(L10n.tr("insp.row.opnaEnvelope"))?.status == .unreported)
        #expect(opnaRow(L10n.tr("insp.row.opnaLFO"))?.status == .unreported)
        let midiReason = L10n.tr("insp.reason.noOPNAMidi")
        #expect(row(.overview, L10n.tr("insp.row.requested"))?.status == .unreported)
        #expect(row(.overview, L10n.tr("insp.row.requested"))?.note == midiReason)
        #expect(row(.overview, L10n.tr("insp.row.name"))?.status == .unreported)
        #expect(row(.performance, L10n.tr("insp.row.volume"))?.status == .unreported)
        #expect(row(.performance, L10n.tr("insp.row.pan"))?.status == .unreported)
        #expect(row(.performance, L10n.tr("insp.row.bend"))?.status == .unreported)
        #expect(row(.effects, L10n.tr("insp.row.reverbSend")) == nil)
        #expect(row(.effects, L10n.tr("insp.row.chorusSend")) == nil)
        #expect(row(.effects, L10n.tr("insp.row.delaySend")) == nil)
        let expectedGlobal: String
        if vm.soundStage.enabled {
            expectedGlobal = L10n.tr("insp.value.globalOn")
        } else {
            expectedGlobal = L10n.tr("insp.value.globalOff")
        }
        #expect(row(.effects, L10n.tr("insp.row.globalField"))?.value == expectedGlobal)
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
        #expect(opnaRow(L10n.tr("insp.row.opnaEnvelope"))?.status == .unreported)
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
        // unreported, and missing metadata reads as no song info.
        show(channel: 0, container: .smf)
        #expect(opnaRow(L10n.tr("insp.row.opnaFormat"))?.status == .unreported)
        #expect(
            opnaRow(L10n.tr("insp.row.opnaFormat"))?.note
                == L10n.tr("insp.reason.noOPNAFormat"))
        vm.songMetadata = nil
        #expect(
            opnaRow(L10n.tr("insp.row.opnaFormat"))?.note
                == L10n.tr("insp.reason.noSongInfo"))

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

        func row(_ tab: InspectorTab, _ label: String) -> InspectorRowData? {
            InstrumentInspectorView.sections(tab: tab, vm: vm, session: session)
                .flatMap(\.rows)
                .first { $0.label == label }
        }
        func section(_ title: String) -> InspectorSectionData? {
            InstrumentInspectorView.sections(tab: .source, vm: vm, session: session)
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
            row(.source, L10n.tr("insp.row.auDevice"))?.value
                == L10n.tr("insp.au.dlsDevice"))
        #expect(row(.source, L10n.tr("insp.row.auDevice"))?.status == .applied)
        #expect(
            row(.source, L10n.tr("insp.row.auSetting"))?.value
                == L10n.tr("insp.au.settingFixed"))
        #expect(row(.source, L10n.tr("insp.row.auSetting"))?.status != .applied)
        let auReason = L10n.tr("insp.reason.noAUReport")
        #expect(row(.source, L10n.tr("insp.row.auBank"))?.status == .unreported)
        #expect(row(.source, L10n.tr("insp.row.auBank"))?.note == auReason)
        #expect(row(.source, L10n.tr("insp.row.auVoice"))?.status == .unreported)
        #expect(
            row(.source, L10n.tr("insp.row.auReadback"))?.value
                == L10n.tr("insp.au.readbackNote"))
        // Control value 0 is a real requested value, not unknown.
        #expect(row(.performance, L10n.tr("insp.row.volume"))?.value == "0")
        #expect(row(.performance, L10n.tr("insp.row.volume"))?.status == .requested)
        #expect(row(.performance, L10n.tr("insp.row.pan"))?.status == .requested)
        #expect(
            row(.performance, L10n.tr("insp.row.pan"))?.value
                != L10n.tr("insp.value.unknown"))
        #expect(row(.performance, L10n.tr("insp.row.bend"))?.value == "0")
        #expect(row(.effects, L10n.tr("insp.row.reverbSend"))?.value == "0")
        #expect(
            row(.overview, L10n.tr("insp.row.drum"))?.value
                == L10n.tr("insp.value.melodic"))
        #expect(section(L10n.tr("insp.section.opna")) == nil)

        // No live snapshot: unknown, and the AU section goes with the
        // actual backend (no snapshot key proves nothing).
        vm.channels = [:]
        #expect(row(.performance, L10n.tr("insp.row.volume"))?.value == L10n.tr("insp.value.unknown"))
        #expect(row(.performance, L10n.tr("insp.row.volume"))?.status == .unreported)
        #expect(section(L10n.tr("insp.section.au")) == nil)
        vm.channels = [snap.key: snap]

        // Setting/actual mismatch: automatic selection + actual AU
        // snapshot still shows the section (actual wins); the setting
        // row follows the selection only.
        vm.backendSelection = .automatic
        #expect(section(L10n.tr("insp.section.au")) != nil)
        #expect(row(.source, L10n.tr("insp.row.auDevice"))?.status == .applied)
        #expect(
            row(.source, L10n.tr("insp.row.auSetting"))?.value
                == L10n.tr("insp.au.settingAuto"))

        // Fixed AU selection + actual FluidSynth snapshot: no AU
        // section (a failed AU build never reaches a snapshot; the
        // section follows the actual backend only).
        vm.backendSelection = .fixed(.audiounit)
        let fluid = snapshot(backend: .fluidsynth, channel: 0, program: 0)
        vm.channels = [fluid.key: fluid]
        #expect(section(L10n.tr("insp.section.au")) == nil)

        // System source -> OPNA switch: AU section out, OPNA in.
        let opna = snapshot(backend: .opna, channel: 0, program: 5, isDrum: true)
        vm.channels = [opna.key: opna]
        #expect(section(L10n.tr("insp.section.au")) == nil)
        #expect(section(L10n.tr("insp.section.opna")) != nil)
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

        func row(_ tab: InspectorTab, _ label: String) -> InspectorRowData? {
            InstrumentInspectorView.sections(tab: tab, vm: vm, session: session)
                .flatMap(\.rows)
                .first { $0.label == label }
        }

        // Even with isDrum=true in the double, OPNA hides both shared
        // drum rows and the title never shows a MIDI placeholder name.
        var snap = snapshot(backend: .opna, channel: 0, program: 5, isDrum: true)
        snap.presetName = "Program 6"
        vm.channels = [snap.key: snap]
        #expect(row(.overview, L10n.tr("insp.row.drum")) == nil)
        #expect(row(.source, L10n.tr("insp.row.rhythmPart")) == nil)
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
            row(.overview, L10n.tr("insp.row.drum"))?.value
                == L10n.tr("insp.value.drumKit"))
        #expect(
            row(.source, L10n.tr("insp.row.rhythmPart"))?.value
                == L10n.tr("insp.value.yes"))
        #expect(
            InstrumentInspectorView.panelTitle(row: rowVal, live: fluid, vm: vm)
                == "Custom Piano")
    }
}
