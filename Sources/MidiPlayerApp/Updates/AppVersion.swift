// SPDX-License-Identifier: GPL-3.0-or-later
// Numeric segmented version parser and comparator for release tags
// (e.g. "v1.1.10" > "1.1.9"). The default parser strictly rejects
// prerelease suffixes, build metadata, and non-numeric tags so only
// stable releases pass. Local test builds may opt in to a valid ASCII
// prerelease suffix (e.g. "1.5.0-swift-opl3-test"); such a version sorts
// below the same numeric stable version.

import Foundation

public struct AppVersion: Comparable, Hashable, Sendable, CustomStringConvertible {
    public let components: [Int]
    /// ASCII prerelease suffix (without the leading "-"), present only for
    /// local test versions parsed with `allowPrereleaseSuffix: true`.
    public let prereleaseSuffix: String?

    /// Dotted numeric form without any prerelease suffix (e.g. "1.6.0").
    public var numericString: String {
        components.map(String.init).joined(separator: ".")
    }

    public var canonicalString: String {
        if let prereleaseSuffix {
            return "\(numericString)-\(prereleaseSuffix)"
        }
        return numericString
    }

    public var description: String { canonicalString }

    /// Parses a stable dotted numeric version ("1.1.0", "1.1.10", or "v1.1.10").
    /// With `allowPrereleaseSuffix: true` (local test builds only), also accepts
    /// a "-suffix" of dot-separated nonempty ASCII `[0-9A-Za-z-]` identifiers
    /// that neither start nor end with "-". Build metadata ("+..."), empty or
    /// malformed suffixes, whitespace, and non-ASCII suffixes are rejected.
    public init?(
        parsing raw: String, allowLeadingV: Bool = true, allowPrereleaseSuffix: Bool = false
    ) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains("+") else { return nil }
        let body: Substring
        if allowLeadingV, trimmed.hasPrefix("v") || trimmed.hasPrefix("V") {
            body = trimmed.dropFirst()
        } else {
            body = trimmed[...]
        }
        guard !body.isEmpty else { return nil }
        let coreBody: Substring
        var suffix: String?
        if let hyphen = body.firstIndex(of: "-") {
            guard allowPrereleaseSuffix else { return nil }
            coreBody = body[..<hyphen]
            let suffixPart = body[body.index(after: hyphen)...]
            guard !suffixPart.isEmpty else { return nil }
            for identifier in suffixPart.split(separator: ".", omittingEmptySubsequences: false) {
                guard !identifier.isEmpty,
                    !identifier.hasPrefix("-"), !identifier.hasSuffix("-"),
                    identifier.allSatisfy({
                        $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-")
                    })
                else { return nil }
            }
            suffix = String(suffixPart)
        } else {
            coreBody = body
        }
        guard !coreBody.isEmpty else { return nil }
        let parts = coreBody.split(separator: ".", omittingEmptySubsequences: false)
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
        self.prereleaseSuffix = suffix
    }

    /// Detects tags that look like prereleases (e.g. "v1.2.0-beta.1", "v1.2.0-rc1")
    /// so callers can surface an accurate reason instead of a generic parse error.
    public static func looksLikePrereleaseTag(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let body = trimmed.hasPrefix("v") ? String(trimmed.dropFirst()) : trimmed
        if body.contains("-") { return true }
        let markers = [
            "alpha", "beta", "rc", "preview", "prerelease", "nightly", "canary", "dev", "snapshot",
        ]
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
            && lhs.prereleaseSuffix == rhs.prereleaseSuffix
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(normalizedComponents)
        hasher.combine(prereleaseSuffix)
    }

    public static func < (lhs: AppVersion, rhs: AppVersion) -> Bool {
        let count = max(lhs.components.count, rhs.components.count)
        for index in 0..<count {
            let l = index < lhs.components.count ? lhs.components[index] : 0
            let r = index < rhs.components.count ? rhs.components[index] : 0
            if l != r { return l < r }
        }
        // Same numeric version: a stable release sorts after any prerelease.
        switch (lhs.prereleaseSuffix, rhs.prereleaseSuffix) {
        case (nil, nil):
            return false
        case (nil, _):
            return false
        case (_, nil):
            return true
        case (let left?, let right?):
            // Product only compares local test builds against stable remote
            // releases; plain string order keeps a consistent total order
            // (aligned with ==) between two suffixed versions.
            return left < right
        }
    }
}
