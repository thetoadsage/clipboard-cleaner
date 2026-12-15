import Foundation

/// Release tags use the same numeric version format as scripts/build_app.sh.
struct ReleaseVersion: Comparable, Sendable {
    let description: String
    private let components: [Int]

    init?(_ value: String) {
        let number = value.hasPrefix("v") ? String(value.dropFirst()) : value
        let parts = number.split(separator: ".", omittingEmptySubsequences: false)
        guard (1...3).contains(parts.count), parts.allSatisfy({
            !$0.isEmpty && $0.utf8.allSatisfy { (48...57).contains($0) } && Int($0) != nil
        }) else { return nil }
        description = number
        components = parts.map { Int($0)! } + Array(repeating: 0, count: 3 - parts.count)
    }

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.components == rhs.components }
    static func < (lhs: Self, rhs: Self) -> Bool {
        lhs.components.lexicographicallyPrecedes(rhs.components)
    }
}

struct UpdateCheckResult: Sendable {
    let installedVersion: ReleaseVersion
    let latestVersion: ReleaseVersion
    let releaseURL: URL

    var updateAvailable: Bool { latestVersion > installedVersion }
}

enum UpdateCheckError: LocalizedError, Equatable {
    case unknownInstalledVersion, noRelease, rateLimited, invalidResponse, serverError

    var errorDescription: String? {
        switch self {
        case .unknownInstalledVersion:
            return "This build has no release version to compare. You can view the latest release on GitHub."
        case .noRelease:
            return "No published release is available yet. Please try again later."
        case .rateLimited:
            return "GitHub is limiting update requests. Please try again later."
        case .invalidResponse:
            return "GitHub returned release information the app couldn’t read. Please try again later."
        case .serverError:
            return "GitHub couldn’t complete the update check. Please try again later."
        }
    }
}

/// Called only by the manual menu action. Never receives clipboard data.
struct UpdateChecker: Sendable {
    static let latestReleaseURL = URL(string: "https://github.com/thetoadsage/clipboard-cleaner/releases/latest")!
    static let endpoint = URL(string: "https://api.github.com/repos/thetoadsage/clipboard-cleaner/releases/latest")!

    typealias Fetch = @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse)
    private let fetch: Fetch

    init(fetch: @escaping Fetch = UpdateChecker.fetchRelease) {
        self.fetch = fetch
    }

    func check(installedVersion: String?) async throws -> UpdateCheckResult {
        guard let installedVersion, let current = ReleaseVersion(installedVersion),
              current > ReleaseVersion("0")! else {
            throw UpdateCheckError.unknownInstalledVersion
        }

        var request = URLRequest(url: Self.endpoint, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")
        request.setValue("ClipboardCleaner-UpdateCheck", forHTTPHeaderField: "User-Agent")

        let (data, response) = try await fetch(request)
        try Task.checkCancellation()
        switch response.statusCode {
        case 200: break
        case 404: throw UpdateCheckError.noRelease
        case 403, 429: throw UpdateCheckError.rateLimited
        default: throw UpdateCheckError.serverError
        }

        struct Release: Decodable {
            let tag_name: String
            let draft: Bool
            let prerelease: Bool
        }
        guard data.count <= Self.maxResponseBytes,
              let release = try? JSONDecoder().decode(Release.self, from: data),
              !release.draft, !release.prerelease,
              let latest = ReleaseVersion(release.tag_name) else {
            throw UpdateCheckError.invalidResponse
        }

        // Construct the destination from a validated numeric tag, rather than
        // trusting an arbitrary URL supplied in the response.
        let url = URL(string: "https://github.com/thetoadsage/clipboard-cleaner/releases/tag/\(release.tag_name)")!
        return UpdateCheckResult(installedVersion: current, latestVersion: latest, releaseURL: url)
    }

    static let maxResponseBytes = 1_048_576

    static func readBody<Bytes: AsyncSequence>(_ bytes: Bytes) async throws -> Data where Bytes.Element == UInt8 {
        var data = Data()
        for try await byte in bytes {
            guard data.count < maxResponseBytes else { throw UpdateCheckError.invalidResponse }
            data.append(byte)
        }
        return data
    }

    private static func fetchRelease(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        configuration.timeoutIntervalForResource = 20
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let (bytes, response) = try await session.bytes(for: request)
        guard let response = response as? HTTPURLResponse else { throw UpdateCheckError.invalidResponse }
        guard response.statusCode == 200 else { return (Data(), response) }
        guard response.expectedContentLength <= Int64(maxResponseBytes) else {
            throw UpdateCheckError.invalidResponse
        }
        return (try await readBody(bytes), response)
    }
}
