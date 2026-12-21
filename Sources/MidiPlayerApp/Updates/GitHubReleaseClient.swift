// SPDX-License-Identifier: GPL-3.0-or-later
// Non-blocking URLSession query against GitHub's official releases/latest
// endpoint for cplus02/retro_music_player. Sends zero personal data,
// rejects drafts/prereleases/missing DMG assets/malformed responses, and
// pins browser navigation strictly to this project's GitHub Release page.

import Foundation

public protocol UpdateFeedTransport: Sendable {
    func data(for request: URLRequest) async throws -> (Data, URLResponse)
}

public final class URLSessionUpdateTransport: UpdateFeedTransport {
    private let session: URLSession

    public init() {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = 30
        config.httpShouldSetCookies = false
        config.httpCookieAcceptPolicy = .never
        config.httpCookieStorage = nil
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        self.session = URLSession(configuration: config)
    }

    public func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        try await session.data(for: request)
    }
}

public struct GitHubReleaseCandidate: Equatable, Sendable {
    public let tagName: String
    public let version: AppVersion
    public let releaseTitle: String?
    public let releasePageURL: URL
    public let dmgAssetName: String
    public let publishedAt: Date?

    public init(
        tagName: String,
        version: AppVersion,
        releaseTitle: String?,
        releasePageURL: URL,
        dmgAssetName: String,
        publishedAt: Date?
    ) {
        self.tagName = tagName
        self.version = version
        self.releaseTitle = releaseTitle
        self.releasePageURL = releasePageURL
        self.dmgAssetName = dmgAssetName
        self.publishedAt = publishedAt
    }
}

public enum UpdateCheckError: Error, Equatable, Sendable {
    case offline
    case rateLimited(retryAfter: Date?)
    case httpError(statusCode: Int)
    case prereleaseOrDraft
    case missingExpectedAsset
    case malformedResponse
    case invalidLocalVersion
}

public enum UpdateCheckOutcome: Equatable, Sendable {
    case updateAvailable(GitHubReleaseCandidate)
    case upToDate(currentVersion: AppVersion)
    case failed(UpdateCheckError)
}

private struct GitHubReleasePayload: Decodable {
    struct Asset: Decodable {
        let name: String?
        let browserDownloadURL: String?
        let size: Int?
        let state: String?

        enum CodingKeys: String, CodingKey {
            case name
            case browserDownloadURL = "browser_download_url"
            case size
            case state
        }
    }

    let tagName: String?
    let name: String?
    let draft: Bool?
    let prerelease: Bool?
    let htmlURL: String?
    let publishedAt: String?
    let assets: [Asset]?

    enum CodingKeys: String, CodingKey {
        case tagName = "tag_name"
        case name
        case draft
        case prerelease
        case htmlURL = "html_url"
        case publishedAt = "published_at"
        case assets
    }
}

private struct GitHubErrorPayload: Decodable {
    let message: String?
}

public struct GitHubReleaseClient: Sendable {
    public static let owner = "cplus02"
    public static let repo = "retro_music_player"
    public static let latestReleaseAPIEndpoint = URL(
        string: "https://api.github.com/repos/cplus02/retro_music_player/releases/latest")!
    public static let expectedDMGAssetNames: Set<String> = [
        "Retro.Music.Player.dmg",
        "Retro Music Player.dmg",
    ]

    public let apiEndpoint: URL
    private let transport: any UpdateFeedTransport

    public init(
        apiEndpoint: URL = GitHubReleaseClient.latestReleaseAPIEndpoint,
        transport: any UpdateFeedTransport = URLSessionUpdateTransport()
    ) {
        self.apiEndpoint = apiEndpoint
        self.transport = transport
    }

    /// Reads the current bundle version strictly from CFBundleShortVersionString
    /// when packaged as a `.app`; falls back to repo `VERSION` only in unpackaged
    /// dev runs outside `.app`/test hosts.
    public static func currentAppVersionString(
        bundle: Bundle = .main,
        fallbackDirectories: [URL] = LicenseTextLoader.defaultSearchDirectories
    ) -> String? {
        if let shortVersion = bundle.infoDictionary?["CFBundleShortVersionString"] as? String {
            let trimmed = shortVersion.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty, AppVersion(parsing: trimmed, allowPrereleaseSuffix: true) != nil {
                return trimmed
            }
        }
        guard !bundle.bundlePath.hasSuffix(".app"), !bundle.bundlePath.hasSuffix(".xctest") else {
            return nil
        }
        for directory in fallbackDirectories {
            let url = directory.appendingPathComponent("VERSION")
            if let text = try? String(contentsOf: url, encoding: .utf8) {
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                if AppVersion(parsing: trimmed, allowPrereleaseSuffix: true) != nil {
                    return trimmed
                }
            }
        }
        return nil
    }

    public static func isAllowedReleasePageURL(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "https",
            url.host?.lowercased() == "github.com",
            url.port == nil,
            url.user == nil,
            url.password == nil
        else { return false }
        let path = url.path
        guard !path.contains("..") else { return false }
        return path.hasPrefix("/\(owner)/\(repo)/releases/")
    }

    public static func isAllowedDownloadURL(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "https",
            url.host?.lowercased() == "github.com",
            url.port == nil,
            url.user == nil,
            url.password == nil
        else { return false }
        let path = url.path
        guard !path.contains("..") else { return false }
        return path.hasPrefix("/\(owner)/\(repo)/releases/download/")
    }

    public static func releasePageURL(forTag tagName: String) -> URL? {
        var components = URLComponents()
        components.scheme = "https"
        components.host = "github.com"
        components.path = "/\(owner)/\(repo)/releases/tag/\(tagName)"
        guard let url = components.url, isAllowedReleasePageURL(url) else { return nil }
        return url
    }

    public func makeRequest(localVersion: AppVersion) -> URLRequest {
        var request = URLRequest(url: apiEndpoint)
        request.httpMethod = "GET"
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.httpShouldHandleCookies = false
        request.timeoutInterval = 15
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")
        request.setValue(
            "RetroMusicPlayer/\(localVersion.numericString)", forHTTPHeaderField: "User-Agent")
        return request
    }

    public func checkLatestRelease(
        localVersionString: String?,
        now: Date = Date()
    ) async -> UpdateCheckOutcome {
        guard let localVersionString,
            let localVersion = AppVersion(parsing: localVersionString, allowPrereleaseSuffix: true)
        else {
            return .failed(.invalidLocalVersion)
        }

        let request = makeRequest(localVersion: localVersion)
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await transport.data(for: request)
        } catch is CancellationError {
            return .failed(.offline)
        } catch let urlError as URLError {
            _ = urlError
            return .failed(.offline)
        } catch {
            return .failed(.offline)
        }

        guard let http = response as? HTTPURLResponse else {
            return .failed(.malformedResponse)
        }

        if http.statusCode == 429 {
            return .failed(.rateLimited(retryAfter: parseRateLimitReset(from: http, now: now)))
        }
        if http.statusCode == 403 {
            if isRateLimitResponse(http, body: data) {
                return .failed(.rateLimited(retryAfter: parseRateLimitReset(from: http, now: now)))
            }
            return .failed(.httpError(statusCode: 403))
        }
        guard http.statusCode == 200 else {
            return .failed(.httpError(statusCode: http.statusCode))
        }

        return parseAndValidateRelease(data: data, localVersion: localVersion)
    }

    public func parseAndValidateRelease(
        data: Data,
        localVersion: AppVersion
    ) -> UpdateCheckOutcome {
        guard let payload = try? JSONDecoder().decode(GitHubReleasePayload.self, from: data) else {
            return .failed(.malformedResponse)
        }
        guard let draft = payload.draft,
            let prerelease = payload.prerelease,
            let rawTag = payload.tagName?.trimmingCharacters(in: .whitespacesAndNewlines),
            !rawTag.isEmpty,
            let rawHTMLURL = payload.htmlURL?.trimmingCharacters(in: .whitespacesAndNewlines),
            !rawHTMLURL.isEmpty,
            let assets = payload.assets
        else {
            return .failed(.malformedResponse)
        }

        if draft || prerelease {
            return .failed(.prereleaseOrDraft)
        }

        guard let remoteVersion = AppVersion(parsing: rawTag, allowLeadingV: true) else {
            if AppVersion.looksLikePrereleaseTag(rawTag) {
                return .failed(.prereleaseOrDraft)
            }
            return .failed(.malformedResponse)
        }

        guard let parsedHTML = URL(string: rawHTMLURL),
            Self.isAllowedReleasePageURL(parsedHTML),
            let pinnedReleaseURL = Self.releasePageURL(forTag: rawTag)
        else {
            return .failed(.malformedResponse)
        }

        guard let matchedDMG = assets.first(where: Self.isValidExpectedDMGAsset) else {
            return .failed(.missingExpectedAsset)
        }

        let publishedAt = payload.publishedAt.flatMap(Self.parseISO8601Date)
        let title = payload.name?.trimmingCharacters(in: .whitespacesAndNewlines)
        let candidate = GitHubReleaseCandidate(
            tagName: rawTag,
            version: remoteVersion,
            releaseTitle: title?.isEmpty == true ? nil : title,
            releasePageURL: pinnedReleaseURL,
            dmgAssetName: matchedDMG.name ?? "Retro.Music.Player.dmg",
            publishedAt: publishedAt
        )

        if remoteVersion > localVersion {
            return .updateAvailable(candidate)
        }
        return .upToDate(currentVersion: localVersion)
    }

    private static func isValidExpectedDMGAsset(_ asset: GitHubReleasePayload.Asset) -> Bool {
        guard let name = asset.name, expectedDMGAssetNames.contains(name) else {
            return false
        }
        if let state = asset.state, state != "uploaded" {
            return false
        }
        if let size = asset.size, size <= 0 {
            return false
        }
        guard let downloadRaw = asset.browserDownloadURL,
            let downloadURL = URL(string: downloadRaw),
            isAllowedDownloadURL(downloadURL)
        else {
            return false
        }
        return true
    }

    private func isRateLimitResponse(_ http: HTTPURLResponse, body: Data) -> Bool {
        if http.value(forHTTPHeaderField: "Retry-After") != nil { return true }
        if http.value(forHTTPHeaderField: "X-RateLimit-Remaining")?.trimmingCharacters(
            in: .whitespacesAndNewlines) == "0"
        {
            return true
        }
        // X-RateLimit-Reset alone is sent on ordinary responses; with a
        // nonzero remaining quota it does not mean the request was limited.
        if let err = try? JSONDecoder().decode(GitHubErrorPayload.self, from: body),
            let message = err.message?.lowercased(),
            message.contains("rate limit")
        {
            return true
        }
        return false
    }

    private func parseRateLimitReset(from http: HTTPURLResponse, now: Date) -> Date? {
        if let retryRaw = http.value(forHTTPHeaderField: "Retry-After")?.trimmingCharacters(
            in: .whitespacesAndNewlines),
            !retryRaw.isEmpty
        {
            if let seconds = TimeInterval(retryRaw), seconds > 0 {
                return now.addingTimeInterval(seconds)
            }
            if let date = Self.parseHTTPDate(retryRaw), date > now {
                return date
            }
        }
        if let resetRaw = http.value(forHTTPHeaderField: "X-RateLimit-Reset")?.trimmingCharacters(
            in: .whitespacesAndNewlines),
            let epoch = TimeInterval(resetRaw),
            epoch > 0
        {
            let resetDate = Date(timeIntervalSince1970: epoch)
            if resetDate > now {
                return resetDate
            }
        }
        return nil
    }

    private static func parseHTTPDate(_ raw: String) -> Date? {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        return formatter.date(from: raw)
    }

    private static func parseISO8601Date(_ raw: String) -> Date? {
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = fractional.date(from: raw) { return date }
        let standard = ISO8601DateFormatter()
        standard.formatOptions = [.withInternetDateTime]
        return standard.date(from: raw)
    }
}
