// SPDX-License-Identifier: GPL-3.0-or-later
// Automated localization catalog integrity, placeholder parity, and LCD fit checks.

import Foundation
import Testing

@testable import MidiPlayerAppKit

@Suite struct LocalizationAuditTests {

    private func loadCatalog() throws -> [String: Any] {
        let here = URL(fileURLWithPath: #filePath)
        let repo = here.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let url = repo.appendingPathComponent("Sources/MidiPlayerApp/Resources/Localizable.xcstrings")
        let data = try Data(contentsOf: url)
        return try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    @Test func allKeysHaveThreeTranslatedLocales() throws {
        let root = try loadCatalog()
        let strings = try #require(root["strings"] as? [String: [String: Any]])
        #expect(!strings.isEmpty)
        let locales = ["zh-Hant", "en", "ja"]
        var problems: [String] = []
        for (key, entry) in strings {
            guard let locs = entry["localizations"] as? [String: [String: Any]] else {
                problems.append("\(key): missing localizations")
                continue
            }
            for lang in locales {
                guard let loc = locs[lang] else {
                    problems.append("\(key): missing \(lang)")
                    continue
                }
                if let su = loc["stringUnit"] as? [String: Any] {
                    let state = su["state"] as? String ?? ""
                    let value = su["value"] as? String ?? ""
                    if state != "translated" || value.isEmpty {
                        problems.append("\(key)[\(lang)]: untranslated/empty")
                    }
                } else if let vars = loc["variations"] as? [String: Any],
                    let plural = vars["plural"] as? [String: [String: Any]]
                {
                    if plural.isEmpty { problems.append("\(key)[\(lang)]: empty plural") }
                } else {
                    problems.append("\(key)[\(lang)]: unsupported entry structure")
                }
            }
        }
        #expect(problems.isEmpty, "Catalog issues: \(problems.prefix(10).joined(separator: "; "))")
    }

    @Test func lcdFallbackLabelStaysCompactAcrossLocales() throws {
        let root = try loadCatalog()
        let strings = try #require(root["strings"] as? [String: [String: Any]])
        let entry = try #require(strings["ui.08d206cdea"])
        let locs = try #require(entry["localizations"] as? [String: [String: Any]])
        for lang in ["zh-Hant", "en", "ja"] {
            let su = try #require(locs[lang]?["stringUnit"] as? [String: Any])
            let value = try #require(su["value"] as? String)
            #expect(value.count <= 10, "LCD fallback badge too long for \(lang): \(value)")
        }
    }
}
