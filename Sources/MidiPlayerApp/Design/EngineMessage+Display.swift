// SPDX-License-Identifier: GPL-3.0-or-later
import MidiEngineKit

extension BackendNameKey {
    var displayName: String {
        switch self {
        case .gmGS: L10n.tr("EngineMessage+Display.gmGS")
        case .fm: L10n.tr("EngineMessage+Display.fm")
        case .mt32: L10n.tr("EngineMessage+Display.mt32")
        case .mu2000: L10n.tr("EngineMessage+Display.mu2000")
        case .pc98: L10n.tr("EngineMessage+Display.pc98")
        case .system: L10n.tr("EngineMessage+Display.system")
        case .external: L10n.tr("EngineMessage+Display.external")
        }
    }
}

extension BackendDescriptor {
    public var displayName: String { nameKey.displayName }
    public var lcdLabelSegments: [String] { lcdLabelKeys.map(\.displayName) }
    public var menuTitle: String? {
        guard hasMenuTitle else { return nil }
        return nameKey == .system ? L10n.tr("ui.09917d9738") : displayName
    }
}

extension Diagnostic {
    var displayMessage: String { engineMessage?.displayMessage ?? message }
}

extension EngineMessage {
    var displayMessage: String {
        switch self {
        case .play5Converted(let name):
            L10n.tr("EngineMessage.play5Lead")
                + L10n.tr("EngineMessage.play5Using", "\(name.displayName)")
        case .missingROM:
            L10n.tr("ui.b4a3d3fb1e")
        case .missingMU2000ROM:
            L10n.tr("EngineMessage+Display.missingMU2000ROM")
        case .embeddedUnsupported(let name):
            L10n.tr("ui.4c6a753ab2", "\(name.displayName)")
        case .bankEmbedded(let bankName):
            L10n.tr("ui.03b879af0a", "\(bankName)")
        case .bankUnreadable(let bankName):
            L10n.tr("ui.78fb04af2d", "\(bankName)")
        case .bankTooLarge(let bankName):
            L10n.tr("ui.40024bc8b4", "\(bankName)")
        case .bankApplied(let bankName, let count):
            L10n.tr("ui.4322f54162", "\(bankName)", Int64(count))
        case .banksIgnored(let bankName, let count):
            L10n.tr("ui.82c54ee665", Int64(count), "\(bankName)")
        case .fmFallback: L10n.tr("EngineMessage+Display.fmFallback")
        case .fmPanic: L10n.tr("EngineMessage+Display.fmPanic")
        }
    }
}
