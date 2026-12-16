// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import Observation
import Synchronization

public enum AppLanguage: String, CaseIterable, Sendable {
    case system
    case traditionalChinese = "zh-Hant"
    case english = "en"
    case japanese = "ja"

    var title: String {
        switch self {
        case .system: L10n.tr("language.system")
        case .traditionalChinese: "繁體中文"
        case .english: "English"
        case .japanese: "日本語"
        }
    }

    func resolved(preferences: [String]) -> AppLanguage {
        guard self == .system else { return self }
        for identifier in preferences {
            let language = Locale.Language(identifier: identifier)
            switch language.languageCode?.identifier {
            case "zh" where language.script?.identifier == "Hant": return .traditionalChinese
            case "en": return .english
            case "ja": return .japanese
            default: continue
            }
        }
        return .english
    }
}

// SwiftUI tracks reads of the language, including those inside L10n.tr.
// Background exports can read the same selection without a main-actor hop.
@Observable
final class LanguageState: Sendable {
    private let storage = Mutex(AppLanguage.system.resolved(preferences: Locale.preferredLanguages))

    var current: AppLanguage {
        get {
            access(keyPath: \.current)
            return storage.withLock { $0 }
        }
        set {
            guard newValue != current else { return }
            withMutation(keyPath: \.current) { storage.withLock { $0 = newValue } }
        }
    }
}

public enum L10n {
    @TaskLocal public static var bundle: Bundle = .main
    @TaskLocal public static var locale: Locale = .current
    private static let state = LanguageState()

    public static var interfaceLocale: Locale { Locale(identifier: state.current.rawValue) }

    @MainActor public static func apply(_ preference: AppLanguage) {
        state.current = preference.resolved(preferences: Locale.preferredLanguages)
    }

    private static let localizedBundles: [AppLanguage: Bundle] = {
        let resources = Bundle.main.bundlePath.hasSuffix(".app") ? Bundle.main : Bundle.module
        var result: [AppLanguage: Bundle] = [:]
        for language in AppLanguage.allCases where language != .system {
            if let url = resources.url(forResource: language.rawValue, withExtension: "lproj") {
                result[language] = Bundle(url: url)
            }
        }
        return result
    }()

    public static func tr(_ key: StaticString, _ args: CVarArg...) -> String {
        let name = key.description
        let selected = state.current
        let injected = bundle !== Bundle.main
        let source = injected ? bundle : localizedBundles[selected]
        if let value = translation(name, in: source) {
            guard !args.isEmpty else { return value }
            let language = injected ? locale : Locale(identifier: selected.rawValue)
            return String(format: value, locale: language, arguments: args)
        }
        guard let english = translation(name, in: localizedBundles[.english]) else { return name }
        guard !args.isEmpty else { return english }
        return String(format: english, locale: Locale(identifier: "en"), arguments: args)
    }

    private static func translation(_ name: String, in source: Bundle?) -> String? {
        guard let value = source?.localizedString(forKey: name, value: "", table: nil),
              !value.isEmpty, value != name else { return nil }
        return value
    }
}
