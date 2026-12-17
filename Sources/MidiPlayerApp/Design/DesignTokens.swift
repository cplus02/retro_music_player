// SPDX-License-Identifier: GPL-3.0-or-later
// single source of truth for every UI constant (design package p.11,
// p.14). Views must resolve all numbers, colors, fonts, strings, and timings
// through here — no magic literals in Views/ or Components/.

import SwiftUI

/// All design tokens. Pure values + pure helpers (unit-testable; see
/// MidiPlayerAppTests). Visual behavior that depends on environment
/// (colorScheme / a11y) resolves in GlassStyles, fed by these tokens.
public enum DesignTokens {
    // MARK: - Locked colors (p.11; sRGB hex)

    public static let accentAmberHex = 0xB07D1E
    public static let lcdBgHex = 0x141A0E
    public static let lcdGreenHex = 0xC8E64A
    public static let lcdAmberHex = 0xF0B64A

    public static func color(hex: Int) -> Color {
        Color(
            .sRGB,
            red: Double((hex >> 16) & 0xFF) / 255,
            green: Double((hex >> 8) & 0xFF) / 255,
            blue: Double(hex & 0xFF) / 255
        )
    }

    public static var accentAmber: Color { color(hex: accentAmberHex) }
    public static var lcdBg: Color { color(hex: lcdBgHex) }
    public static var lcdGreen: Color { color(hex: lcdGreenHex) }
    public static var lcdAmber: Color { color(hex: lcdAmberHex) }

    /// LCD phosphor tint (green default; amber via Settings in export UI).
    public enum LCDTint: String, Sendable, Hashable, CaseIterable {
        case green
        case amber

        public var hex: Int {
            switch self {
            case .green: DesignTokens.lcdGreenHex
            case .amber: DesignTokens.lcdAmberHex
            }
        }

        public var color: Color { DesignTokens.color(hex: hex) }
    }

    // MARK: - Contrast (WCAG 2.x; proves the ≥ 4.5:1 a11y claim in tests)

    private static func luminance(hex: Int) -> Double {
        func channel(_ v: Int) -> Double {
            let s = Double(v) / 255
            return s <= 0.03928 ? s / 12.92 : pow((s + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * channel((hex >> 16) & 0xFF)
            + 0.7152 * channel((hex >> 8) & 0xFF)
            + 0.0722 * channel(hex & 0xFF)
    }

    /// WCAG contrast ratio of two sRGB hex colors (1...21).
    public static func contrastRatio(_ fgHex: Int, _ bgHex: Int) -> Double {
        let l1 = luminance(hex: fgHex)
        let l2 = luminance(hex: bgHex)
        let (hi, lo) = l1 >= l2 ? (l1, l2) : (l2, l1)
        return (hi + 0.05) / (lo + 0.05)
    }

    // MARK: - Radius (p.11)

    /// Window content corner radius.
    public static let radiusWindow: CGFloat = 20
    /// Panel corner radius.
    public static let radiusPanel: CGFloat = 16
    /// Small widget corner radius.
    public static let radiusWidget: CGFloat = 10

    /// Concentric nested radius (outer corner minus inset; never negative).
    public static func concentricRadius(outer: CGFloat, inset: CGFloat) -> CGFloat {
        max(0, outer - inset)
    }

    // MARK: - Spacing (p.11; 4pt base)

    public static let space4: CGFloat = 4
    public static let space8: CGFloat = 8
    public static let space12: CGFloat = 12
    public static let space16: CGFloat = 16
    public static let space24: CGFloat = 24
    public static let space32: CGFloat = 32
    /// Panel inner padding.
    public static let panelInset: CGFloat = 16
    /// Block-to-block gap.
    public static let blockGap: CGFloat = 12
    /// Bottom clearance ScoreView reserves for the floating transport
    /// capsule (capsule height 54 + bottom margin 13 + air). The scroll
    /// content, the empty hint, and the docked channel strip all stay
    /// above the capsule instead of sliding under it.
    public static let transportCapsuleClearance: CGFloat = 76

    // MARK: - Type (p.11; SF system)

    public static let songTitleSize: CGFloat = 17
    public static let bodySize: CGFloat = 13
    public static let auxSize: CGFloat = 11
    public static let timeSize: CGFloat = 21
    public static let lcdSize: CGFloat = 34
    public static let lcdStatusSize: CGFloat = 11
    /// LCD letter tracking (loose, per p.7).
    public static let lcdTracking: CGFloat = 4

    public static var songTitleFont: Font { .system(size: songTitleSize, weight: .semibold) }
    public static var bodyFont: Font { .system(size: bodySize) }
    public static var auxFont: Font { .system(size: auxSize) }
    public static var timeFont: Font { .system(size: timeSize).monospacedDigit() }
    public static var lcdFont: Font {
        .system(size: lcdSize, weight: .medium, design: .monospaced)
    }
    public static var lcdStatusFont: Font {
        .system(size: lcdStatusSize, design: .monospaced)
    }

    // MARK: - Motion (p.11)

    /// Mode switch + float bar spring.
    public static let modeSwitchDuration = 0.25
    /// Playlist drawer spring.
    public static let drawerDuration = 0.28
    /// Reduced-motion crossfade.
    public static let reducedFadeDuration = 0.12
    /// Shared spring damping (tokenized so motion stays uniform).
    public static let springDamping: CGFloat = 0.86

    public static var modeSwitchAnimation: Animation {
        .spring(response: modeSwitchDuration, dampingFraction: springDamping)
    }

    public static var drawerAnimation: Animation {
        .spring(response: drawerDuration, dampingFraction: springDamping)
    }

    public static var reducedFadeAnimation: Animation {
        .easeInOut(duration: reducedFadeDuration)
    }

    /// Picks drawer motion for the current a11y context.
    public static func drawerAnimation(reduceMotion: Bool) -> Animation {
        reduceMotion ? reducedFadeAnimation : drawerAnimation
    }

    // MARK: - Layout breakpoints (p.3/p.4/p.9)

    /// Narrow/wide breakpoint.
    public static let wideThreshold: CGFloat = 1024
    /// Player column fixed width (never grows).
    public static let playerColumnWidth: CGFloat = 408
    /// Full drawer width (wide windows).
    public static let drawerFullWidth: CGFloat = 300
    /// LCD 16x16 dot-matrix reserve minimum height.
    public static let lcdDotMinHeight: CGFloat = 64
    /// LCD 16x16 dot-matrix reserve rendered height.
    public static let lcdDotHeight: CGFloat = 72
    /// LCD main text fits this many glyphs without truncation.
    public static let lcdMaxChars = 32
    /// Floor when shrinking long LCD lines (still "~34pt" honest).
    public static let lcdMinScaleSize: CGFloat = 30
    /// LCD status microline tint opacity.
    public static let lcdStatusOpacity = 0.75
    /// Marquee traverse + end-hold seconds (overflowing LCD lines only).
    public static let marqueeTraverseSeconds = 12.0
    public static let marqueeHoldSeconds = 2.0

    public static let windowDefaultWidth: CGFloat = 1180
    public static let windowDefaultHeight: CGFloat = 760
    public static let windowMinWidth: CGFloat = 960
    public static let windowMinHeight: CGFloat = 620

    public static let fileSheetWidth: CGFloat = 640
    public static let fileSheetHeight: CGFloat = 560
    public static let inspectorWidth: CGFloat = 340

    public static let playButtonSize: CGFloat = 48
    public static let secondaryButtonSize: CGFloat = 38
    /// Minimum tappable/heat zone (p.14 a11y).
    public static let minHeatSize: CGFloat = 28
    /// main window simple-mode placeholder glyph (file sheet replaces with vinyl).
    public static let placeholderGlyphSize: CGFloat = 96

    /// Dot-matrix cell inset ratio (square cells with breathing room).
    public static let dotInsetRatio: CGFloat = 0.3
    /// Peak-hold dot opacity (dimmer than the bar).
    public static let dotPeakOpacity = 0.5
    /// Baseline bottom-cell glow (always on).
    public static let dotBaselineOpacity = 0.15
    /// Icon glyph sizes paired with the button sizes above (+ ⓘ).
    public static let playGlyphSize: CGFloat = 22
    public static let secondaryGlyphSize: CGFloat = 16
    public static let toolbarGlyphSize: CGFloat = 15
    public static let infoGlyphSize: CGFloat = 13

    /// Derived opacities (kept here so Views stay literal-free).
    public static let l0WashOpacity = 0.08
    public static let selectedPillOpacity = 0.22
    public static let disabledGlyphOpacity = 0.4
    public static let lcdInsetShadeOpacity = 0.45

    public static func isNarrow(windowWidth: CGFloat) -> Bool {
        windowWidth < wideThreshold
    }

    /// Drawer width: 300pt, or min(300, width * 0.85) on narrow windows.
    public static func drawerWidth(windowWidth: CGFloat) -> CGFloat {
        isNarrow(windowWidth: windowWidth)
            ? min(drawerFullWidth, windowWidth * 0.85) : drawerFullWidth
    }

    // MARK: - Behavior constants (p.9/p.12)

    /// Drawer dismiss drag distance (leftward points).
    public static let drawerDragThreshold: CGFloat = 80
    /// Main-panel dim under the drawer.
    public static let drawerDimOpacity = 0.18
    /// Toast auto-dismiss.
    public static let toastLifetime = 2.5
    /// Max stacked toasts (oldest drops).
    public static let toastMaxCount = 2
    /// Toasts with an action (復原) stay longer so the action is reachable.
    public static let toastActionLifetime = 6.0
    /// Tracks previewed inside an expanded saved list.
    public static let libraryPreviewCount = 6
    /// LCD slot strip (drawer head): readout digits size.
    public static let lcdSlotSize: CGFloat = 22
    /// Current-row marker bar width in the queue.
    public static let currentBarWidth: CGFloat = 3
    /// File sheet drop zone height + dash.
    public static let dropZoneHeight: CGFloat = 150
    public static let dropZoneDash: CGFloat = 6
    /// Settings group block fill (adapts via .primary in both schemes).
    public static let settingsGroupFillOpacity = 0.05
    /// Tip hover delay.
    public static let tipDelay = 0.6

    // MARK: - Control ranges (p.4/p.12)

    public static let tempoMin = 0.25
    public static let tempoMax = 4.0
    public static let transposeMin = -12
    public static let transposeMax = 12
    public static let tempoStep = 0.05
    /// 速度快速選單：0.5× 起每 0.25× 到 2×。
    public static let tempoPresets: [Double] = [0.5, 0.75, 1.0, 1.25, 1.5, 1.75, 2.0]
    public static let seekStepShort = 5.0
    public static let seekStepLong = 30.0
    /// Master-volume range and keyboard step (⌘↑ / ⌘↓).
    public static let volumeMinDB = -60.0
    public static let volumeMaxDB = 6.0
    public static let volumeStepDB = 3.0
    /// Gain sent to the engine while muted (settings value untouched).
    public static let muteGainDB = -120.0
    /// 16x16 hardware dot grid (D12 fixed spec).
    public static let dotCellsPerSide = 16

    // MARK: - Glass visuals (fed into GlassStyles resolution)

    /// L1 mirror highlight: 1px top edge.
    public static let glassHighlightHeight: CGFloat = 1
    public static let glassHighlightLightOpacity = 0.5
    public static let glassHighlightDarkOpacity = 0.25
    /// L1 soft shadow (kept in solid fallback too).
    public static let l1ShadowRadius: CGFloat = 8
    public static let l1ShadowYOffset: CGFloat = 2
    public static let l1ShadowOpacity = 0.12
    /// L2 deep shadow.
    public static let l2ShadowRadius: CGFloat = 24
    public static let l2ShadowYOffset: CGFloat = 10
    public static let l2ShadowOpacity = 0.32
    /// Drawer rightward shadow.
    public static let drawerShadowRadius: CGFloat = 24
    public static let drawerShadowXOffset: CGFloat = 12
    public static let drawerShadowOpacity = 0.3
    /// LCD scanlines: spacing + faint opacity.
    public static let scanlineSpacing: CGFloat = 3
    public static let scanlineOpacity = 0.14
    /// LCD inset border.
    public static let lcdBorderOpacity = 0.35

    // MARK: - Copy (p.14 verbatim; terms stay English: Tempo, Loop, Bank,
    // Program, SoundFont, ROM, LCD — never translated or re-coined)

    public enum Copy {
        public static var playlist: String { L10n.tr("copy.playlist") }
        public static var file: String { L10n.tr("copy.file") }
        public static var settings: String { L10n.tr("copy.settings") }
        public static var transposeTip: String { L10n.tr("copy.transposeTip") }
        public static var tempoTip: String { L10n.tr("copy.tempoTip") }
        public static var degradedMode: String { L10n.tr("copy.degradedMode") }
        public static var emptyScore: String { L10n.tr("copy.emptyScore") }
        public static var emptyQueue: String { L10n.tr("copy.emptyQueue") }
        /// File sheet dismiss (p.6 完成鈕).
        public static var done: String { L10n.tr("copy.done") }
        public static var closeDrawer: String { L10n.tr("copy.closeDrawer") }
        public static var closeSettings: String { L10n.tr("copy.closeSettings") }
        public static let midiBadge = "MIDI"
        public static var midiTip: String { L10n.tr("copy.midiTip") }
        public static var librarySection: String { L10n.tr("copy.librarySection") }
        public static var queueSection: String { L10n.tr("copy.queueSection") }
        public static var queueTip: String { L10n.tr("copy.queueTip") }
        public static var saveList: String { L10n.tr("copy.saveList") }
        public static var saveListAs: String { L10n.tr("copy.saveListAs") }
        public static var addToQueue: String { L10n.tr("copy.addToQueue") }
        public static var exportM3U: String { L10n.tr("copy.exportM3U") }
        public static var importList: String { L10n.tr("copy.importList") }
        public static var missingFile: String { L10n.tr("copy.missingFile") }
        public static func missingFileTip(path: String) -> String {
            L10n.tr("ui.7ee12af8aa", "\(path)")
        }

        public static let lcdReady = "READY"

        // Playlist drawer / library / file sheet (redesign).
        public static var queueTab: String { L10n.tr("copy.queueTab") }
        public static var libraryTab: String { L10n.tr("copy.libraryTab") }
        public static var searchQueue: String { L10n.tr("copy.searchQueue") }
        public static var searchLibrary: String { L10n.tr("copy.searchLibrary") }
        public static let nextUp = "NEXT"
        public static var unsavedQueue: String { L10n.tr("copy.unsavedQueue") }
        public static var newList: String { L10n.tr("copy.newList") }
        public static var untitledList: String { L10n.tr("copy.untitledList") }
        public static var loadIntoQueue: String { L10n.tr("copy.loadIntoQueue") }
        public static var appendToQueueEnd: String { L10n.tr("copy.appendToQueueEnd") }
        public static var playNext: String { L10n.tr("copy.playNext") }
        public static var remove: String { L10n.tr("copy.remove") }
        public static var rename: String { L10n.tr("copy.rename") }
        public static var duplicate: String { L10n.tr("copy.duplicate") }
        public static var delete: String { L10n.tr("copy.delete") }
        public static var revealInFinder: String { L10n.tr("copy.revealInFinder") }
        public static var relink: String { L10n.tr("copy.relink") }
        public static var removeMissing: String { L10n.tr("copy.removeMissing") }
        public static var undo: String { L10n.tr("copy.undo") }
        public static var undoRemove: String { L10n.tr("copy.undoRemove") }
        public static var relinked: String { L10n.tr("copy.relinked") }
        public static var listUnreadable: String { L10n.tr("copy.listUnreadable") }
        public static var noMIDIFound: String { L10n.tr("copy.noMIDIFound") }
        public static var emptyLibrary: String { L10n.tr("copy.emptyLibrary") }
        public static var noSearchResult: String { L10n.tr("copy.noSearchResult") }
        public static var openTab: String { L10n.tr("copy.openTab") }
        public static var currentFileTab: String { L10n.tr("copy.currentFileTab") }
        public static var dropHint: String { L10n.tr("copy.dropHint") }
        public static var dropRule: String { L10n.tr("copy.dropRule") }
        public static var openFileOrFolder: String { L10n.tr("copy.openFileOrFolder") }
        public static var recentFiles: String { L10n.tr("copy.recentFiles") }
        public static var demoSong: String { L10n.tr("copy.demoSong") }
        public static var noSongLoaded: String { L10n.tr("copy.noSongLoaded") }

        public static func trackCount(_ n: Int) -> String { L10n.tr("ui.08cad27423", Int64(n)) }
        public static func addedToQueue(_ n: Int) -> String { L10n.tr("ui.966b780927", Int64(n)) }
        public static func importedList(_ n: Int, missing: Int) -> String {
            missing > 0 ? L10n.tr("ui.b9e95d499d", "\(n)", "\(missing)") : L10n.tr("ui.5fe60d081e", Int64(n))
        }
        public static func deletedList(_ name: String) -> String { L10n.tr("ui.89c5bdb5d3", "\(name)") }
        public static func restoredList(_ name: String) -> String { L10n.tr("ui.c46147be42", "\(name)") }
        /// LCD slot readout "03/15" (1-based, zero-padded to the count width).
        public static func slotReadout(_ index: Int?, _ count: Int) -> String {
            let width = max(2, String(count).count)
            let pad = { (n: Int) in
                String(repeating: "0", count: max(0, width - String(n).count)) + String(n)
            }
            return "\(index.map(pad) ?? String(repeating: "-", count: width))/\(pad(count))"
        }

        // Control labels (transport bar transport/cluster; single words + tips).
        public static var play: String { L10n.tr("copy.play") }
        public static var pause: String { L10n.tr("copy.pause") }
        public static var previous: String { L10n.tr("copy.previous") }
        public static var next: String { L10n.tr("copy.next") }
        public static var stop: String { L10n.tr("copy.stop") }
        public static var progressLabel: String { L10n.tr("copy.progressLabel") }
        public static let loopLabel = "Loop"
        public static let tempoLabel = "Tempo"
        public static var transposeLabel: String { L10n.tr("copy.transposeLabel") }
        public static var measurePrefix: String { L10n.tr("copy.measurePrefix") }
        public static let unknownValue = "–"

        // Menus (main window; shortcuts bound in AppCommands).
        public static var menuFile: String { L10n.tr("copy.file") }
        public static var menuPlayback: String { L10n.tr("copy.play") }
        public static var menuView: String { L10n.tr("copy.menuView") }
        public static var openFile: String { L10n.tr("copy.openFile") }
        public static var seekBack5: String { L10n.tr("copy.seekBack5") }
        public static var seekForward5: String { L10n.tr("copy.seekForward5") }
        public static var seekBack30: String { L10n.tr("copy.seekBack30") }
        public static var seekForward30: String { L10n.tr("copy.seekForward30") }
        public static var volumeUp: String { L10n.tr("copy.volumeUp") }
        public static var volumeDown: String { L10n.tr("copy.volumeDown") }
        public static var mute: String { L10n.tr("copy.mute") }
        public static var unmute: String { L10n.tr("copy.unmute") }
        public static var shuffle: String { L10n.tr("copy.shuffle") }
        public static var repeatMode: String { L10n.tr("copy.repeatMode") }
        public static var loopSection: String { L10n.tr("copy.loopSection") }
        public static var repeatOff: String { L10n.tr("copy.repeatOff") }
        public static var repeatAll: String { L10n.tr("copy.repeatAll") }
        public static var repeatOne: String { L10n.tr("copy.repeatOne") }
        public static var stepDown: String { L10n.tr("copy.stepDown") }
        public static var stepUp: String { L10n.tr("copy.stepUp") }

        /// List joiner ("自動 · GS · GM/GS 音源", subtitle parts).
        public static let listSeparator = " · "
        /// main window simple-mode placeholder glyph (file sheet replaces with vinyl).
        public static let placeholderGlyph = "♪"

        /// "00:00 / 01:23" (position / duration; duration nil shows --:--).
        public static func timeLine(position: Double, duration: Double?) -> String {
            "\(formatClock(position)) / \(duration.map(formatClock) ?? "--:--")"
        }

        public static func formatClock(_ seconds: Double) -> String {
            clockText(seconds, hours: false)
        }

        /// Zero-padded clock ("01:23", or "1:01:23" with hours).
        /// Truncates toward zero (never rounds): a position display must
        /// not claim the next second early. Shared with the video
        /// renderer's burned-in timecode so UI and export agree.
        public static func clockText(_ seconds: Double, hours: Bool) -> String {
            let total = max(0, Int(seconds.isFinite ? seconds : 0))
            if hours {
                return String(format: "%d:%02d:%02d", total / 3600, (total / 60) % 60, total % 60)
            }
            return String(format: "%02d:%02d", total / 60, total % 60)
        }

        /// "小節 12 · 4/4" (nil parts show –).
        public static func measureLine(bar: Int?, meter: String?) -> String {
            let barText = bar.map(String.init) ?? unknownValue
            return "\(measurePrefix) \(barText) · \(meter ?? unknownValue)"
        }

        /// "1.00×" tempo readout (parses back via tempoValue).
        public static func tempoText(_ value: Double) -> String {
            String(format: "%.2f×", value)
        }

        /// Quick-menu label: "0.5×", "0.75×", "1×" (no trailing zeros).
        public static func tempoPresetText(_ value: Double) -> String {
            var text = String(format: "%.2f", value)
            while text.hasSuffix("0") { text.removeLast() }
            if text.hasSuffix(".") { text.removeLast() }
            return text + "×"
        }

        /// Reset item of the speed menu (clears the song's remembered speed).
        public static var tempoResetItem: String { L10n.tr("copy.tempoResetItem") }
        public static var tempoRememberedTip: String { L10n.tr("copy.tempoRememberedTip") }

        public static func tempoValue(_ text: String) -> Double? {
            Double(text.replacingOccurrences(of: "×", with: ""))
        }

        /// "3 / 12" queue position.
        public static func queuePosition(_ index: Int, _ count: Int) -> String {
            "\(index) / \(count)"
        }
    }
}
