// SPDX-License-Identifier: GPL-3.0-or-later
// Numeric segmented version parser and comparator for release tags
// (e.g. "v1.1.10" > "1.1.9"). Strictly rejects prerelease suffixes,
// build metadata, and non-numeric tags so only stable releases pass.

import Foundation

public struct AppVersion: Comparable, Hashable, Sendable, CustomStringConvertible {
    public let components: [Int]

    public var canonicalString: String {
        components.map(String.init).joined(separator: ".")
    }

    public var description: String { canonicalString }

    /// Parses a stable dotted numeric version ("1.1.0", "1.1.10", or "v1.1.10").
    public init?(parsing raw: String, allowLeadingV: Bool = true) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let body: Substring
        if allowLeadingV, trimmed.hasPrefix("v") || trimmed.hasPrefix("V") {
            body = trimmed.dropFirst()
        } else {
            body = trimmed[...]
        }
        guard !body.isEmpty else { return nil }
        let parts = body.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count >= 2 else { return nil }
        var parsed: [Int] = []
        parsed.reserveCapacity(parts.count)
        for part in parts {
            guard !part.isEmpty, part.allSatisfy(\.isASCII), part.allSatisfy(\.isNumber) else {
                return nil
            }
            if part.count > 1, part.first == "0" {
                return nil
            }
            guard let value = Int(part), value >= 0 else { return nil }
            parsed.append(value)
        }
        self.components = parsed
    }

    /// Detects tags that look like prereleases (e.g. "v1.2.0-beta.1", "v1.2.0-rc1")
    /// so callers can surface an accurate reason instead of a generic parse error.
    public static func looksLikePrereleaseTag(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let body = trimmed.hasPrefix("v") ? String(trimmed.dropFirst()) : trimmed
        if body.contains("-") { return true }
        let markers = ["alpha", "beta", "rc", "preview", "prerelease", "nightly", "canary", "dev", "snapshot"]
        return markers.contains { body.contains($0) }
    }

    private var normalizedComponents: [Int] {
        var result = components
        while result.count > 2, result.last == 0 {
            result.removeLast()
        }
        return result
    }

    public static func == (lhs: AppVersion, rhs: AppVersion) -> Bool {
        lhs.normalizedComponents == rhs.normalizedComponents
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(normalizedComponents)
    }

    public static func < (lhs: AppVersion, rhs: AppVersion) -> Bool {
        let count = max(lhs.components.count, rhs.components.count)
        for index in 0..<count {
            let l = index < lhs.components.count ? lhs.components[index] : 0
            let r = index < rhs.components.count ? rhs.components[index] : 0
            if l != r { return l < r }
        }
        return false
    }
}
