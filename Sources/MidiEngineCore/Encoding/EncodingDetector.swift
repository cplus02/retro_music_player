// SPDX-License-Identifier: GPL-3.0-or-later
// whole-file text encoding detection (ENGINE_SPEC §4.1 item 7).
//
// One decision per file: gather every text event (FF 01/02/03/05/06) plus
// RIFF INFO, keep texts containing non-ASCII bytes IN FULL (filtering to
// bare ≥0x80 bytes would destroy Big5/Shift-JIS/GBK trail bytes in
// 0x40-0x7F!), join with newlines (so no fake sequence spans two texts),
// then: forced override → strict UTF-8 → Foundation detector → strict
// per-region chain → lossy UTF-8 last resort.

import Foundation

/// Preferred region for encoding disambiguation (UI-persistable).
public enum RegionPreference: String, Sendable, CaseIterable, Codable {
    case automatic
    case traditionalChinese
    case simplifiedChinese
    case japanese
    case korean
    case other
}

/// CJK codecs missing from Swift's `String.Encoding` overlay, resolved once
/// via IANA names (present in ICU on every Apple platform).
extension EncodingDetector {
    public static let cjkBig5: String.Encoding = cjkEncoding(ianaName: "BIG5")
    public static let cjkGB18030: String.Encoding = cjkEncoding(ianaName: "GB18030")
    public static let cjkEUCKR: String.Encoding = cjkEncoding(ianaName: "EUC-KR")

    public static func cjkEncoding(ianaName: String) -> String.Encoding {
        let converted = CFStringConvertIANACharSetNameToEncoding(ianaName as CFString)
        precondition(
            converted != kCFStringEncodingInvalidId, "Missing ICU codec \(ianaName)"
        )
        return String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(converted))
    }
}

public struct EncodingDetector: Sendable {
    public var preferredRegion: RegionPreference
    public var forcedEncoding: String.Encoding?

    public init(
        preferredRegion: RegionPreference = .automatic,
        forcedEncoding: String.Encoding? = nil
    ) {
        self.preferredRegion = preferredRegion
        self.forcedEncoding = forcedEncoding
    }

    /// Detection outcome. Confidence tiers: forced/strict-UTF-8/vacuous are
    /// certain (high); detector and strict-chain are heuristic (medium);
    /// lossy last resort is a guess (low).
    public struct Detection: Sendable, Equatable {
        public enum Method: String, Sendable, Equatable {
            case forced
            case utf8Strict
            case detector
            case strictChain
            case lossy
        }

        public enum Confidence: String, Sendable, Equatable {
            case high
            case medium
            case low
        }

        public var encoding: String.Encoding
        public var confidence: Confidence
        public var method: Method

        public init(
            encoding: String.Encoding, confidence: Confidence, method: Method
        ) {
            self.encoding = encoding
            self.confidence = confidence
            self.method = method
        }
    }

    /// Detect the file's text encoding. Always returns exactly one decision
    /// plus its `.encodingDetected` info diagnostic. Sample buffers are
    /// reserved before allocation (texts can be lyric-bulk sized).
    public func detect(
        file: ParsedMIDIFile, riffInfo: [String: [UInt8]] = [:],
        budget: inout MemoryBudget
    ) throws -> (detection: Detection, diagnostic: Diagnostic) {
        // 1. Gather: full bytes of texts containing non-ASCII, \-joined.
        var parts: [[UInt8]] = []
        var textCount = 0
        for track in file.tracks {
            for event in track.events {
                guard event.kind == .meta else { continue }
                let type = event.data1
                guard
                    type == 0x01 || type == 0x02 || type == 0x03
                        || type == 0x05 || type == 0x06
                else {
                    continue
                }
                textCount += 1
                // Reserve-before-copy: scan for non-ASCII through the
                // zero-copy view, so an over-budget file throws before any
                // text bytes are duplicated.
                if let slice = event.payloadSlice {
                    let view = file.arena[slice]
                    if view.contains(where: { $0 >= 0x80 }) {
                        try budget.reserve(view.count, context: "encoding sample part")
                        parts.append(Array(view))
                    }
                } else {
                    let bytes = textBytes(event, in: file)  // inline ≤ 4 bytes
                    if bytes.contains(where: { $0 >= 0x80 }) {
                        try budget.reserve(bytes.count, context: "encoding sample part")
                        parts.append(bytes)
                    }
                }
            }
        }
        for key in riffInfo.keys.sorted() {
            let bytes = riffInfo[key] ?? []
            textCount += 1
            if bytes.contains(where: { $0 >= 0x80 }) {
                try budget.reserve(bytes.count, context: "encoding sample part")
                parts.append(bytes)
            }
        }
        let joinTotal = parts.reduce(0) { $0 + $1.count } + max(0, parts.count - 1)
        try budget.reserve(joinTotal, context: "encoding sample")
        var sample: [UInt8] = []
        sample.reserveCapacity(joinTotal)
        for (i, part) in parts.enumerated() {
            if i > 0 {
                sample.append(0x0A)
            }
            sample.append(contentsOf: part)
        }
        // 2. Decide.
        let params = resolve()
        let detection: Detection
        let how: String
        if let forced = forcedEncoding {
            detection = Detection(encoding: forced, confidence: .high, method: .forced)
            how = "forced override"
        } else if String(bytes: sample, encoding: .utf8) != nil {
            // Note: empty samples pass vacuously (correct: nothing to mis-decode).
            detection = Detection(encoding: .utf8, confidence: .high, method: .utf8Strict)
            how = "strict UTF-8"
        } else {
            var options: [StringEncodingDetectionOptionsKey: Any] = [
                .suggestedEncodingsKey: EncodingDetector.suggested.map(\.rawValue),
                .useOnlySuggestedEncodingsKey: true,
            ]
            if let language = params.likelyLanguage {
                options[.likelyLanguageKey] = language
            }
            var lossy = ObjCBool(false)
            // The detector input copies the sample (co-live with it briefly).
            try budget.reserve(sample.count, context: "encoding detector copy")
            let detected = NSString.stringEncoding(
                for: Data(sample), encodingOptions: options,
                convertedString: nil, usedLossyConversion: &lossy
            )
            if detected != 0, !lossy.boolValue {
                let encoding = String.Encoding(rawValue: detected)
                detection = Detection(encoding: encoding, confidence: .medium, method: .detector)
                how = "Foundation detector"
            } else if let found = strictFirstMatch(sample: sample, order: params.order) {
                detection = Detection(encoding: found, confidence: .medium, method: .strictChain)
                how = "strict \(Self.encodingName(found)) fallback"
            } else {
                detection = Detection(encoding: .utf8, confidence: .low, method: .lossy)
                how = "lossy UTF-8 last resort"
            }
        }
        let message =
            "\(Self.encodingName(detection.encoding)) (\(detection.confidence), \(how), "
            + "\(sample.count) sample bytes, \(textCount) texts)"
        let diagnostic = Diagnostic(
            severity: .info, code: .encodingDetected, location: nil, message: message
        )
        return (detection, diagnostic)
    }

    /// Decode bytes with a detected encoding (strict, U+FFFD fallback —
    /// corrupt text degrades, never traps).
    public static func decode(_ bytes: [UInt8], as encoding: String.Encoding) -> String {
        if let exact = String(bytes: bytes, encoding: encoding) {
            return exact
        }
        return String(decoding: bytes, as: UTF8.self)
    }

    // MARK: - internals

    static let suggested: [String.Encoding] = [
        EncodingDetector.cjkBig5, .shiftJIS, EncodingDetector.cjkGB18030,
        EncodingDetector.cjkEUCKR, .windowsCP1252,
    ]

    /// First encoding in `order` that strict-decodes the sample (region
    /// prior); nil when none does. Internal for direct unit tests.
    func strictFirstMatch(sample: [UInt8], order: [String.Encoding]) -> String.Encoding? {
        order.first(where: { String(bytes: sample, encoding: $0) != nil })
    }

    /// Read a text event's bytes via either payload mode (MIDI core model stores texts
    /// in the arena; inline is handled defensively for other producers).
    func textBytes(_ event: RawMIDIEvent, in file: ParsedMIDIFile) -> [UInt8] {
        if let slice = event.payloadSlice {
            return Array(file.arena[slice])
        }
        if case .inlineValue(let value, let length) = event.payload {
            let count = min(Int(length), 4)
            return (0..<count).map { i in
                UInt8((value >> (8 * (count - 1 - i))) & 0xFF)
            }
        }
        return []
    }

    /// Display name for an encoding (MIDIPlayerEngine metadata + CLI share it).
    public static func encodingName(_ encoding: String.Encoding) -> String {
        if encoding == .utf8 { return "UTF-8" }
        if encoding == EncodingDetector.cjkBig5 { return "Big5" }
        if encoding == .shiftJIS { return "Shift-JIS" }
        if encoding == EncodingDetector.cjkGB18030 { return "GB18030" }
        if encoding == EncodingDetector.cjkEUCKR { return "EUC-KR" }
        if encoding == .windowsCP1252 { return "Windows-1252" }
        return "encoding(\(encoding.rawValue))"
    }

    func resolve() -> (likelyLanguage: String?, order: [String.Encoding]) {
        switch resolvedRegion() {
        case .traditionalChinese:
            return (
                "zh-Hant",
                [
                    EncodingDetector.cjkBig5, .shiftJIS, EncodingDetector.cjkGB18030,
                    EncodingDetector.cjkEUCKR, .windowsCP1252,
                ]
            )
        case .simplifiedChinese:
            return (
                "zh-Hans",
                [
                    EncodingDetector.cjkGB18030, EncodingDetector.cjkBig5, .shiftJIS,
                    EncodingDetector.cjkEUCKR, .windowsCP1252,
                ]
            )
        case .japanese:
            return (
                "ja",
                [
                    .shiftJIS, EncodingDetector.cjkBig5, EncodingDetector.cjkGB18030,
                    EncodingDetector.cjkEUCKR, .windowsCP1252,
                ]
            )
        case .korean:
            return (
                "ko",
                [
                    EncodingDetector.cjkEUCKR, .shiftJIS, EncodingDetector.cjkBig5,
                    EncodingDetector.cjkGB18030, .windowsCP1252,
                ]
            )
        case .other, .automatic:
            return (
                Locale.current.language.languageCode?.identifier,
                [
                    .shiftJIS, EncodingDetector.cjkBig5, EncodingDetector.cjkGB18030,
                    EncodingDetector.cjkEUCKR, .windowsCP1252,
                ]
            )
        }
    }

    func resolvedRegion() -> RegionPreference {
        guard preferredRegion == .automatic else { return preferredRegion }
        let language = Locale.current.language
        let code = language.languageCode?.identifier ?? ""
        if code.hasPrefix("zh") {
            switch language.script?.identifier {
            case "Hans": return .simplifiedChinese
            case "Hant": return .traditionalChinese
            default: break
            }
            switch language.region?.identifier {
            case "CN", "SG": return .simplifiedChinese
            case "TW", "HK", "MO": return .traditionalChinese
            default: break
            }
            return .traditionalChinese
        }
        if code.hasPrefix("ja") { return .japanese }
        if code.hasPrefix("ko") { return .korean }
        return .other
    }
}
