import Foundation
import Observation

/// Latest published release on `sichx/jplus-releases`, used to tell whether the
/// running copy is behind, up to date, or ahead of GitHub.
struct PublishedRelease: Equatable, Sendable {
    /// Version without a leading "v", e.g. "1.1.11".
    let version: String
    /// When the GitHub release / appcast item was published.
    let publishedAt: Date?
    /// Exact app build timestamp stamped into `appcast.xml` by `scripts/release.sh`, when present.
    let buildDate: Date?
    /// Web page for this release on GitHub.
    let releaseURL: URL

    /// Most accurate timestamp available for comparing against this app's build date.
    var comparisonDate: Date? { buildDate ?? publishedAt }
    var hasExactBuildDate: Bool { buildDate != nil }
}

/// Checks `https://github.com/sichx/jplus-releases` on launch and periodically,
/// comparing both version number and build date against the running app.
@Observable
final class ReleaseChecker {
    enum DifferenceReason: Equatable {
        case newerVersion
        case newerBuildDate
    }

    enum Status: Equatable {
        case idle
        case updateAvailable(PublishedRelease, reason: DifferenceReason)
        case upToDate(PublishedRelease)
        case ahead(PublishedRelease, reason: DifferenceReason)
        case failed(String)
    }

    static let releasesPageURL = URL(string: "https://github.com/sichx/jplus-releases/releases")!
    private static let appcastURL = URL(string: "https://github.com/sichx/jplus-releases/releases/latest/download/appcast.xml")!
    private static let latestAPIURL = URL(string: "https://api.github.com/repos/sichx/jplus-releases/releases/latest")!
    /// Periodic refresh interval while the app stays open.
    private static let refreshInterval: Duration = .seconds(4 * 3600)
    /// Grace window when comparing `localBuildDate` against a release's `publishedAt`
    /// (notarization + DMG upload takes a few minutes after compilation).
    private static let publishGraceWindow: TimeInterval = 15 * 60
    /// Small tolerance when comparing exact timestamps.
    private static let exactTolerance: TimeInterval = 60

    private(set) var status: Status = .idle
    private(set) var latestRelease: PublishedRelease?
    private(set) var isChecking = false
    private(set) var lastCheckedAt: Date?

    @ObservationIgnored private var periodicTask: Task<Void, Never>?

    /// Starts checking on launch and repeats periodically. Safe to call repeatedly.
    func start() {
        guard periodicTask == nil else { return }
        periodicTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                await self.checkNow()
                try? await Task.sleep(for: Self.refreshInterval)
            }
        }
    }

    /// Fetches the latest release from `sichx/jplus-releases` and updates `status`.
    func checkNow() async {
        guard !isChecking else { return }
        isChecking = true
        defer { isChecking = false }

        do {
            let release = try await fetchLatestRelease()
            latestRelease = release
            lastCheckedAt = .now
            status = Self.compare(
                localVersion: AppInfo.shortVersion,
                localBuildDate: AppInfo.buildDate,
                against: release
            )
        } catch {
            lastCheckedAt = .now
            // Keep the last known comparison if we already have one; only show
            // an error state if we've never succeeded yet.
            if latestRelease == nil {
                status = .failed(error.localizedDescription)
            }
        }
    }

    // MARK: - Comparison

    /// Compares the running app's version and build date against a GitHub release.
    static func compare(
        localVersion: String,
        localBuildDate: Date?,
        against remote: PublishedRelease
    ) -> Status {
        switch compareVersions(localVersion, remote.version) {
        case .orderedAscending:
            return .updateAvailable(remote, reason: .newerVersion)
        case .orderedDescending:
            return .ahead(remote, reason: .newerVersion)
        case .orderedSame:
            break
        }

        guard let localDate = localBuildDate, let remoteDate = remote.comparisonDate else {
            return .upToDate(remote)
        }

        let delta = remoteDate.timeIntervalSince(localDate)
        let behindThreshold = remote.hasExactBuildDate ? exactTolerance : publishGraceWindow
        if delta > behindThreshold {
            return .updateAvailable(remote, reason: .newerBuildDate)
        }
        if -delta > exactTolerance {
            return .ahead(remote, reason: .newerBuildDate)
        }
        return .upToDate(remote)
    }

    /// Numeric dot-separated version comparison ("1.1.12" > "1.1.9", "1.1" == "1.1.0").
    static func compareVersions(_ lhs: String, _ rhs: String) -> ComparisonResult {
        let a = normalizeVersion(lhs)
        let b = normalizeVersion(rhs)
        let aParts = a.split(separator: ".").map(String.init)
        let bParts = b.split(separator: ".").map(String.init)
        let count = max(aParts.count, bParts.count)

        for i in 0..<count {
            let aSeg = i < aParts.count ? aParts[i] : "0"
            let bSeg = i < bParts.count ? bParts[i] : "0"
            if let aNum = Int(aSeg), let bNum = Int(bSeg) {
                if aNum < bNum { return .orderedAscending }
                if aNum > bNum { return .orderedDescending }
            } else {
                let cmp = aSeg.localizedStandardCompare(bSeg)
                if cmp != .orderedSame { return cmp }
            }
        }
        return .orderedSame
    }

    static func normalizeVersion(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.hasPrefix("v") || s.hasPrefix("V") {
            s.removeFirst()
        }
        return s
    }

    // MARK: - Networking

    private func fetchLatestRelease() async throws -> PublishedRelease {
        if let appcastRelease = try? await fetchFromAppcast() {
            return appcastRelease
        }
        return try await fetchFromGitHubAPI()
    }

    private func fetchFromAppcast() async throws -> PublishedRelease? {
        var request = URLRequest(url: Self.appcastURL)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.timeoutInterval = 15
        request.setValue("JPlus/\(AppInfo.shortVersion)", forHTTPHeaderField: "User-Agent")

        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            return nil
        }
        return AppcastParser.parse(data)
    }

    private func fetchFromGitHubAPI() async throws -> PublishedRelease {
        var request = URLRequest(url: Self.latestAPIURL)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.timeoutInterval = 15
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("JPlus/\(AppInfo.shortVersion)", forHTTPHeaderField: "User-Agent")

        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            throw URLError(.badServerResponse)
        }

        struct GitHubRelease: Decodable {
            let tag_name: String
            let published_at: String?
            let created_at: String?
            let html_url: String?
        }

        let decoded = try JSONDecoder().decode(GitHubRelease.self, from: data)
        let version = Self.normalizeVersion(decoded.tag_name)
        let dateStr = decoded.published_at ?? decoded.created_at
        let publishedAt = dateStr.flatMap { Self.parseISO8601($0) }
        let url = decoded.html_url.flatMap(URL.init(string:))
            ?? URL(string: "https://github.com/sichx/jplus-releases/releases/tag/v\(version)")
            ?? Self.releasesPageURL

        return PublishedRelease(
            version: version,
            publishedAt: publishedAt,
            buildDate: nil,
            releaseURL: url
        )
    }

    nonisolated static func parseISO8601(_ string: String) -> Date? {
        let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
        if let date = try? Date(trimmed, strategy: .iso8601) {
            return date
        }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.date(from: trimmed)
    }

    nonisolated static func parseRFC2822(_ string: String) -> Date? {
        let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
        let formats = [
            "EEE, dd MMM yyyy HH:mm:ss Z",
            "EEE, d MMM yyyy HH:mm:ss Z",
            "EEE, dd MMM yyyy HH:mm:ss zzz",
            "dd MMM yyyy HH:mm:ss Z",
        ]
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        for format in formats {
            formatter.dateFormat = format
            if let date = formatter.date(from: trimmed) {
                return date
            }
        }
        return nil
    }
}

// MARK: - Appcast XML Parser

private nonisolated final class AppcastParser: NSObject, XMLParserDelegate {
    private var insideItem = false
    private var finishedFirstItem = false
    private var currentElement = ""
    private var buffer = ""

    private var shortVersion: String?
    private var sparkleVersion: String?
    private var title: String?
    private var pubDateString: String?
    private var buildDateString: String?

    static func parse(_ data: Data) -> PublishedRelease? {
        let parser = XMLParser(data: data)
        let delegate = AppcastParser()
        parser.delegate = delegate
        guard parser.parse() else { return nil }

        let rawVersion = delegate.shortVersion
            ?? delegate.sparkleVersion
            ?? delegate.title.flatMap { title -> String? in
                let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
                return trimmed.hasPrefix("JPlus ") ? String(trimmed.dropFirst("JPlus ".count)) : trimmed
            }

        guard let rawVersion, !rawVersion.isEmpty else { return nil }
        let version = rawVersion.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: #"^[vV]"#, with: "", options: .regularExpression)
        guard !version.isEmpty else { return nil }

        let publishedAt = delegate.pubDateString.flatMap { ReleaseChecker.parseRFC2822($0) }
        let buildDate = delegate.buildDateString.flatMap { ReleaseChecker.parseISO8601($0) }
        let url = URL(string: "https://github.com/sichx/jplus-releases/releases/tag/v\(version)")
            ?? URL(string: "https://github.com/sichx/jplus-releases/releases")!

        return PublishedRelease(
            version: version,
            publishedAt: publishedAt,
            buildDate: buildDate,
            releaseURL: url
        )
    }

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
        guard !finishedFirstItem else { return }
        if elementName == "item" {
            insideItem = true
            return
        }
        guard insideItem else { return }
        currentElement = elementName
        buffer = ""
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        guard insideItem, !finishedFirstItem else { return }
        buffer += string
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        guard insideItem, !finishedFirstItem else { return }
        let value = buffer.trimmingCharacters(in: .whitespacesAndNewlines)
        switch elementName {
        case "sparkle:shortVersionString", "shortVersionString":
            if !value.isEmpty { shortVersion = value }
        case "sparkle:version", "version":
            if !value.isEmpty { sparkleVersion = value }
        case "title":
            if !value.isEmpty { title = value }
        case "pubDate":
            if !value.isEmpty { pubDateString = value }
        case "jplus:buildDate", "buildDate":
            if !value.isEmpty { buildDateString = value }
        case "item":
            insideItem = false
            finishedFirstItem = true
        default:
            break
        }
        currentElement = ""
        buffer = ""
    }
}
