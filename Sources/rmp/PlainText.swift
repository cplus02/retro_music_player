// SPDX-License-Identifier: GPL-3.0-or-later
import CoreFoundation
import Foundation

/// Text from filenames and MIDI metadata must not control the terminal.
enum PlainText {
    static func safe(_ text: String) -> String {
        var out = ""
        out.reserveCapacity(text.utf8.count)
        for scalar in text.unicodeScalars {
            switch scalar.value {
            case 0x1B: out += "\\e"
            case 9: out += "\\t"
            case 10: out += "\\n"
            case 13: out += "\\r"
            case 0..<32, 0x7F..<0xA0, 0x2028...0x202E, 0x2066...0x2069, 0xFEFF:
                out += String(format: "\\u%04X", scalar.value)
            default: out.unicodeScalars.append(scalar)
            }
        }
        return out
    }

    private static func scalar(_ value: Any?) -> String {
        if let text = value as? String { return safe(text) }
        guard let number = value as? NSNumber else { return "—" }
        if CFGetTypeID(number) == CFBooleanGetTypeID() { return number.boolValue ? "yes" : "no" }
        return number.stringValue
    }

    private static func clock(_ value: Any?) -> String {
        guard let seconds = value as? Double, seconds >= 0, seconds < Double(Int32.max) else {
            return "—"
        }
        return String(format: "%d:%02d", Int(seconds) / 60, Int(seconds) % 60)
    }

    private static func status(_ d: [String: Any]) -> String {
        let title = d["hasSong"] as? Bool == true ? scalar(d["title"]) : "No track loaded"
        let state = scalar(d["state"]).capitalized
        let level = d["muted"] as? Bool == true ? "muted" : scalar(d["volume"]) + "%"
        var lines = ["\(state) — \(title)"]
        if d["hasSong"] as? Bool == true {
            lines.append(
                "\(clock(d["positionSeconds"])) / \(clock(d["durationSeconds"]))   Queue \(scalar(d["queueIndex"])) / \(scalar(d["queueCount"]))"
            )
        }
        lines.append(
            "Volume \(level)   Tempo \(scalar(d["tempo"]))×   Transpose \(scalar(d["transpose"]))   Loop \(scalar(d["loop"]))   Synth \(safe(currentSourceLabel(d)))"
        )
        if let source = d["playbackSource"] as? String, !source.isEmpty {
            let fellBack = d["playbackSourceFellBack"] as? Bool == true ? " (fallback)" : ""
            lines.append("Playback source: \(safe(source))\(fellBack)")
        }
        if d["stepped"] as? Bool == false { lines.append("No track change") }
        return lines.joined(separator: "\n")
    }

    private static func row(_ item: Any, index: Int) -> String {
        guard let d = item as? [String: Any] else { return scalar(item) }
        if let title = (d["title"] ?? d["name"]) as? String, d["id"] != nil {
            var fields = [scalar(d["index"] ?? index), safe(title)]
            if d["missing"] as? Bool == true { fields.append("[missing]") }
            if d["selected"] as? Bool == true { fields.append("[selected]") }
            if d["durationSeconds"] is NSNumber { fields.append(clock(d["durationSeconds"])) }
            if let count = d["count"] as? Int { fields.append("\(count) tracks") }
            if let category = d["category"] as? String { fields.append(safe(category)) }
            fields.append(scalar(d["id"]))
            return fields.joined(separator: "  ")
        }
        return fields(d, separator: "   ")
    }

    private static func fields(_ d: [String: Any], separator: String) -> String {
        var lines = [String]()
        for key in d.keys.sorted() {
            guard let value = d[key], !(value is NSNull) else { continue }
            let label = safe(key)
            if value is [Any] || value is [String: Any] {
                let nested = render(value).replacingOccurrences(of: "\n", with: "\n  ")
                lines.append("\(label):\n  \(nested)")
            } else {
                let text = scalar(value)
                lines.append("\(label): \(key == "backend" ? sourceLabel(text) : text)")
            }
        }
        return lines.isEmpty ? "(empty)" : lines.joined(separator: separator)
    }

    static func render(_ value: Any) -> String {
        if let d = value as? [String: Any] {
            if d["hasSong"] != nil, d["state"] != nil { return status(d) }
            if let mode = d["mode"] as? String, let bank = d["bankPath"] {
                let name = bank is NSNull ? "DMXOPL3 (bundled)" : scalar(bank)
                return "FM 音源: \(safe(mode))   Active: \(scalar(d["active"]))\nBank: \(name)"
            }
            if let proFX = d["proFX"], let gu = d["generalUserMapping"] {
                let quality = (d["quality"] as? String) == "high" ? "high" : "normal"
                return
                    "FluidSynth: ProFX \(scalar(proFX))   GU Mapping \(scalar(gu))   Quality \(quality)   Active: \(scalar(d["active"]))"
            }
            return fields(d, separator: "\n")
        }
        if let array = value as? [Any] {
            if array.isEmpty { return "(empty)" }
            return array.enumerated().map { row($0.element, index: $0.offset + 1) }.joined(
                separator: "\n")
        }
        return scalar(value)
    }
}
