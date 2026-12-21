// SPDX-License-Identifier: GPL-3.0-or-later
// App-menu installer for the bundled `rmp` CLI symlink and agent Skill.
// The heavy lifting lives in the bundled `RMPInstaller/install.sh`
// (Contents/Resources/RMPInstaller/install.sh in the shipped .app), which
// only writes that symlink and the Skill directory — it never copies or
// launches the app. This panel never resolves anything from the source
// tree: `Bundle.main` is the only script source, so a dev run without a
// bundle shows an actionable failure instead of silently using a checkout.

import AppKit
import Foundation
import MidiPlayerAppKit

@MainActor
enum ControlInstaller {
    /// Skill parents probed (in this order) for an existing AI-tool skills
    /// directory to suggest. Only directories that already exist are
    /// offered; the field stays editable for any other location.
    private static let skillSuggestionPaths: [String] = [
        ".omp/agent/skills",
        ".claude/skills",
        ".agents/skills",
        ".codex/skills",
    ]

    private static var isRunning = false

    /// Bundled installer script inside the running .app.
    /// `RMPInstaller/install.sh` under Contents/Resources.
    static var scriptURL: URL? {
        let bundle = Bundle.main
        if let url = bundle.url(
            forResource: "install", withExtension: "sh", subdirectory: "RMPInstaller")
        {
            return url
        }
        let direct = bundle.bundleURL
            .appendingPathComponent("Contents/Resources/RMPInstaller/install.sh")
        return FileManager.default.fileExists(atPath: direct.path) ? direct : nil
    }

    static var appURL: URL { Bundle.main.bundleURL }

    static var defaultBinDir: String {
        (NSHomeDirectory() as NSString).appendingPathComponent(".local/bin")
    }

    static func existingSkillParents() -> [String] {
        let home = NSHomeDirectory()
        return
            skillSuggestionPaths
            .map { (home as NSString).appendingPathComponent($0) }
            .filter { path in
                var isDirectory: ObjCBool = false
                return FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory)
                    && isDirectory.boolValue
            }
    }

    static func defaultSkillParent(existing: [String]) -> String {
        let agents = (NSHomeDirectory() as NSString).appendingPathComponent(".agents/skills")
        // Match the script's own default when present; otherwise offer the
        // first detected skills directory, else the script default.
        return existing.contains(agents) ? agents : (existing.first ?? agents)
    }

    /// Present the confirmation dialog and, on confirm, run the bundled
    /// script off the main actor. No `--force` unless the user explicitly
    /// ticks the overwrite box.
    static func presentInstaller() async {
        guard !isRunning else { return }
        isRunning = true
        defer { isRunning = false }
        guard let scriptURL else {
            showAlert(
                style: .critical,
                message: L10n.tr("control.install.missingScriptTitle"),
                informative: L10n.tr("control.install.missingScriptMessage"))
            return
        }

        let existing = existingSkillParents()
        let controller = ControlInstallPanelController(
            binDir: defaultBinDir,
            skillParent: defaultSkillParent(existing: existing),
            skillSuggestions: existing)
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = L10n.tr("control.install.title")
        alert.informativeText = L10n.tr("control.install.message")
        alert.accessoryView = controller.rootView
        alert.addButton(withTitle: L10n.tr("control.install.install"))
        alert.addButton(withTitle: L10n.tr("ui.4d0b4688c7"))  // Cancel
        controller.installButton = alert.buttons.first
        controller.refreshDestinations()
        controller.validateInstallButton()
        controller.rootView.setFrameSize(controller.rootView.fittingSize)

        let response: NSApplication.ModalResponse
        if let window = NSApp.keyWindow ?? NSApp.mainWindow {
            response = await alert.beginSheetModal(for: window)
        } else {
            response = alert.runModal()
        }
        guard response == .alertFirstButtonReturn else { return }
        let binDir = controller.expandedBinDir
        let skillParent = controller.expandedSkillParent
        guard controller.pathsAreValid else {
            showAlert(
                style: .warning,
                message: L10n.tr("control.install.invalidPathsTitle"),
                informative: L10n.tr("control.install.invalidPathsMessage"))
            return
        }

        let outcome = await run(
            scriptURL: scriptURL, binDir: binDir, skillParent: skillParent,
            force: controller.forceOverwrite)
        if outcome.succeeded {
            showSuccess(outcome: outcome, binDir: binDir)
        } else {
            showFailure(outcome: outcome)
        }
    }

    // MARK: - Script execution (off-main)

    private struct InstallOutcome {
        var succeeded: Bool
        var stdout: String
        var stderr: String
        var exitCode: Int32
    }

    private static func run(
        scriptURL: URL, binDir: String, skillParent: String, force: Bool
    ) async -> InstallOutcome {
        let scriptPath = scriptURL.path
        let appPath = appURL.path
        // Keep the file operations and process wait off the UI thread.
        return await Task.detached(priority: .userInitiated) {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/sh")
            var arguments = [
                scriptPath,
                "--app", appPath,
                "--bin-dir", binDir,
                "--skill-dir", skillParent,
            ]
            if force { arguments.append("--force") }
            process.arguments = arguments
            let stdoutPipe = Pipe()
            let stderrPipe = Pipe()
            process.standardOutput = stdoutPipe
            process.standardError = stderrPipe
            do {
                try process.run()
            } catch {
                return InstallOutcome(
                    succeeded: false, stdout: "", stderr: error.localizedDescription, exitCode: -1)
            }
            // Installer output is a few short path lines / one short error
            // line, far below pipe capacity, so sequential reads are safe.
            let stdoutData = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
            let stderrData = stderrPipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            let stdout = String(data: stdoutData, encoding: .utf8) ?? ""
            let stderr = String(data: stderrData, encoding: .utf8) ?? ""
            return InstallOutcome(
                succeeded: process.terminationStatus == 0,
                stdout: stdout,
                stderr: stderr,
                exitCode: process.terminationStatus)
        }.value
    }

    // MARK: - Result alerts

    @MainActor
    private static func showSuccess(outcome: InstallOutcome, binDir: String) {
        let cliPath = (binDir as NSString).appendingPathComponent("rmp")
        var lines: [String] = []
        let stdout = outcome.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        if !stdout.isEmpty { lines.append(stdout) }
        let quoted = "'" + cliPath.replacingOccurrences(of: "'", with: "'\\''") + "'"
        lines.append(L10n.tr("control.install.verify", "\(quoted) --help"))
        if !isInPath(binDir) {
            lines.append(L10n.tr("control.install.pathHint", binDir))
        }
        lines.append(L10n.tr("control.install.restartTerminal"))
        showAlert(
            style: .informational,
            message: L10n.tr("control.install.successTitle"),
            informative: lines.joined(separator: "\n\n"))
    }

    @MainActor
    private static func showFailure(outcome: InstallOutcome) {
        showAlert(
            style: .critical,
            message: L10n.tr("control.install.failureTitle"),
            informative: failureDetail(outcome: outcome))
    }

    private static func failureDetail(outcome: InstallOutcome) -> String {
        let detail = outcome.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
        let source =
            detail.isEmpty
            ? outcome.stdout.trimmingCharacters(in: .whitespacesAndNewlines) : detail
        if source.isEmpty {
            return L10n.tr("control.install.failureUnknown", outcome.exitCode)
        }
        return source
    }

    private static func isInPath(_ dir: String) -> Bool {
        let normalized = dir.hasSuffix("/") && dir.count > 1 ? String(dir.dropLast()) : dir
        let path = ProcessInfo.processInfo.environment["PATH"] ?? ""
        return path.split(separator: ":").map(String.init).contains(normalized)
    }

    @MainActor
    private static func showAlert(style: NSAlert.Style, message: String, informative: String) {
        let alert = NSAlert()
        alert.alertStyle = style
        alert.messageText = message
        alert.informativeText = informative
        alert.addButton(withTitle: "OK")
        if let window = NSApp.keyWindow ?? NSApp.mainWindow {
            alert.beginSheetModal(for: window, completionHandler: nil)
        } else {
            alert.runModal()
        }
    }
}

// MARK: - Confirmation panel accessory

/// Builds and owns the editable-path accessory view shown inside the
/// confirmation `NSAlert`: bin dir field, skill-parent field with a popup
/// of detected skills directories, folder pickers, a live exact-destination
/// preview, and an opt-in overwrite checkbox (unchecked = no `--force`).
@MainActor
private final class ControlInstallPanelController: NSObject, NSTextFieldDelegate {
    let rootView: NSStackView
    private let binField = NSTextField()
    private let skillField = NSTextField()
    private let destinationLabel = NSTextField(wrappingLabelWithString: "")
    private let forceCheckbox: NSButton
    private let skillSuggestions: [String]
    weak var installButton: NSButton?

    init(binDir: String, skillParent: String, skillSuggestions: [String]) {
        self.skillSuggestions = skillSuggestions
        self.forceCheckbox = NSButton(
            checkboxWithTitle: L10n.tr("control.install.force"), target: nil, action: nil)
        self.rootView = NSStackView()
        super.init()

        binField.stringValue = binDir
        binField.delegate = self
        binField.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        skillField.stringValue = skillParent
        skillField.delegate = self
        skillField.font = .monospacedSystemFont(ofSize: 12, weight: .regular)

        destinationLabel.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        destinationLabel.textColor = .secondaryLabelColor
        destinationLabel.isSelectable = true

        let binRow = row(
            label: L10n.tr("control.install.binDir"),
            field: binField,
            chooseAction: #selector(chooseBinDir))
        var rows: [NSView] = [binRow]

        if !skillSuggestions.isEmpty {
            let popup = NSPopUpButton(frame: .zero, pullsDown: false)
            popup.target = self
            popup.action = #selector(skillPopupChanged(_:))
            for suggestion in skillSuggestions {
                popup.addItem(withTitle: suggestion)
                popup.lastItem?.representedObject = suggestion
            }
            if let index = skillSuggestions.firstIndex(of: skillParent) {
                popup.selectItem(at: index)
            }
            let popupRow = NSStackView(views: [
                labelView(L10n.tr("control.install.detectedSkills")),
                popup,
            ])
            popupRow.orientation = .horizontal
            popupRow.spacing = 8
            popupRow.alignment = .centerY
            rows.append(popupRow)
        }
        rows.append(
            row(
                label: L10n.tr("control.install.skillParent"),
                field: skillField,
                chooseAction: #selector(chooseSkillParent)))
        rows.append(destinationLabel)
        rows.append(forceCheckbox)

        rootView.orientation = .vertical
        rootView.alignment = .leading
        rootView.spacing = 10
        rootView.edgeInsets = NSEdgeInsets(top: 12, left: 0, bottom: 4, right: 0)
        for row in rows {
            row.translatesAutoresizingMaskIntoConstraints = false
            rootView.addArrangedSubview(row)
        }
        // Fixed accessory width so paths stay readable in the alert.
        rootView.widthAnchor.constraint(equalToConstant: 560).isActive = true
        destinationLabel.widthAnchor.constraint(equalToConstant: 560).isActive = true
    }

    private func labelView(_ text: String) -> NSTextField {
        let label = NSTextField(labelWithString: text)
        label.font = .preferredFont(forTextStyle: .callout)
        label.alignment = .right
        label.widthAnchor.constraint(equalToConstant: 118).isActive = true
        return label
    }

    private func row(label: String, field: NSTextField, chooseAction: Selector) -> NSStackView {
        let choose = NSButton(
            title: L10n.tr("control.install.choose"), target: self, action: chooseAction)
        choose.bezelStyle = .rounded
        let stack = NSStackView(views: [labelView(label), field, choose])
        stack.orientation = .horizontal
        stack.spacing = 8
        stack.alignment = .centerY
        field.translatesAutoresizingMaskIntoConstraints = false
        field.widthAnchor.constraint(equalToConstant: 330).isActive = true
        return stack
    }

    // MARK: Paths

    private func expanded(_ value: String) -> String {
        (value.trimmingCharacters(in: .whitespacesAndNewlines) as NSString).expandingTildeInPath
    }

    var expandedBinDir: String { expanded(binField.stringValue) }
    var expandedSkillParent: String { expanded(skillField.stringValue) }
    var forceOverwrite: Bool { forceCheckbox.state == .on }

    var pathsAreValid: Bool {
        expandedBinDir.hasPrefix("/") && expandedSkillParent.hasPrefix("/")
    }

    func refreshDestinations() {
        let bin = expandedBinDir
        let skill = expandedSkillParent
        let cli = bin.isEmpty ? "—" : (bin as NSString).appendingPathComponent("rmp")
        let skillFile =
            skill.isEmpty
            ? "—"
            : ((skill as NSString).appendingPathComponent("retro-music-player") as NSString)
                .appendingPathComponent("SKILL.md")
        destinationLabel.stringValue =
            L10n.tr("control.install.willCreateCLI", cli) + "\n"
            + L10n.tr("control.install.willCreateSkill", skillFile)
    }

    func validateInstallButton() {
        installButton?.isEnabled = pathsAreValid
    }

    func controlTextDidChange(_ notification: Notification) {
        refreshDestinations()
        validateInstallButton()
    }

    // MARK: Pickers

    @objc private func chooseBinDir() {
        pickFolder(into: binField)
    }

    @objc private func chooseSkillParent() {
        pickFolder(into: skillField)
    }

    @objc private func skillPopupChanged(_ sender: NSPopUpButton) {
        guard let suggestion = sender.selectedItem?.representedObject as? String else { return }
        skillField.stringValue = suggestion
        refreshDestinations()
        validateInstallButton()
    }

    private func pickFolder(into field: NSTextField) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = L10n.tr("control.install.choose")
        let current = expanded(field.stringValue)
        panel.directoryURL = URL(
            fileURLWithPath: current.hasPrefix("/") ? current : NSHomeDirectory())
        guard panel.runModal() == .OK, let url = panel.url else { return }
        field.stringValue = url.path
        refreshDestinations()
        validateInstallButton()
    }
}
