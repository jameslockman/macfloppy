import Foundation

struct GitHubUpdateCheckResult: Sendable {
    let currentVersion: String
    let latestVersion: String
    let releaseURL: URL
    let isUpdateAvailable: Bool
}

enum GitHubUpdateCheckError: LocalizedError {
    case invalidEndpoint
    case invalidResponse
    case httpStatus(Int, String?)
    case unstableRelease
    case invalidReleaseURL
    case invalidVersion(String)
    case currentVersionUnavailable

    var errorDescription: String? {
        switch self {
        case .invalidEndpoint:
            "The GitHub releases endpoint is invalid."
        case .invalidResponse:
            "GitHub returned an invalid response."
        case .httpStatus(let status, let message):
            if let message, !message.isEmpty {
                "GitHub returned HTTP status \(status): \(message)"
            } else if status == 403 {
                "GitHub denied the request. Its unauthenticated API may be rate-limited or blocked on this network."
            } else {
                "GitHub returned HTTP status \(status)."
            }
        case .unstableRelease:
            "GitHub did not return a stable release."
        case .invalidReleaseURL:
            "GitHub returned an invalid release page URL."
        case .invalidVersion(let version):
            "The version '\(version)' is not in a comparable numeric format."
        case .currentVersionUnavailable:
            "MacFloppy's version information is unavailable."
        }
    }
}

enum GitHubUpdateChecker {
    private struct Release: Decodable {
        let tagName: String
        let htmlURL: URL
        let draft: Bool
        let prerelease: Bool

        enum CodingKeys: String, CodingKey {
            case tagName = "tag_name"
            case htmlURL = "html_url"
            case draft
            case prerelease
        }
    }

    private struct APIErrorResponse: Decodable {
        let message: String?
    }

    private struct NumericVersion: Comparable {
        let components: [Int]

        init?(_ string: String) {
            var value = string.trimmingCharacters(in: .whitespacesAndNewlines)
            if value.first == "v" || value.first == "V" {
                value.removeFirst()
            }

            let parts = value.split(separator: ".", omittingEmptySubsequences: false)
            guard !parts.isEmpty else { return nil }
            let parsed = parts.compactMap { part -> Int? in
                guard !part.isEmpty, part.allSatisfy({ $0 >= "0" && $0 <= "9" }) else {
                    return nil
                }
                return Int(part)
            }
            guard parsed.count == parts.count else { return nil }
            components = parsed
        }

        static func < (lhs: Self, rhs: Self) -> Bool {
            let count = max(lhs.components.count, rhs.components.count)
            for index in 0..<count {
                let left = index < lhs.components.count ? lhs.components[index] : 0
                let right = index < rhs.components.count ? rhs.components[index] : 0
                if left != right { return left < right }
            }
            return false
        }
    }

    static func check(
        currentVersion: String,
        session: URLSession = .shared
    ) async throws -> GitHubUpdateCheckResult {
        guard let currentNumericVersion = NumericVersion(currentVersion) else {
            throw GitHubUpdateCheckError.invalidVersion(currentVersion)
        }
        guard let endpoint = URL(string: "https://api.github.com/repos/jameslockman/macfloppy/releases/latest") else {
            throw GitHubUpdateCheckError.invalidEndpoint
        }

        var request = URLRequest(url: endpoint)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("MacFloppy/\(currentVersion)", forHTTPHeaderField: "User-Agent")
        request.timeoutInterval = 15

        let (data, response) = try await session.data(for: request)
        guard let response = response as? HTTPURLResponse else {
            throw GitHubUpdateCheckError.invalidResponse
        }
        guard response.statusCode == 200 else {
            let message = (try? JSONDecoder().decode(APIErrorResponse.self, from: data))?.message
            throw GitHubUpdateCheckError.httpStatus(response.statusCode, message)
        }

        let release = try JSONDecoder().decode(Release.self, from: data)
        guard !release.draft, !release.prerelease else {
            throw GitHubUpdateCheckError.unstableRelease
        }
        guard release.htmlURL.scheme == "https",
              release.htmlURL.host == "github.com",
              release.htmlURL.path.hasPrefix("/jameslockman/macfloppy/releases/") else {
            throw GitHubUpdateCheckError.invalidReleaseURL
        }
        guard let latestVersion = NumericVersion(release.tagName) else {
            throw GitHubUpdateCheckError.invalidVersion(release.tagName)
        }

        return GitHubUpdateCheckResult(
            currentVersion: currentVersion,
            latestVersion: release.tagName,
            releaseURL: release.htmlURL,
            isUpdateAvailable: latestVersion > currentNumericVersion
        )
    }

    static func isNewerVersion(_ latestVersion: String, than currentVersion: String) throws -> Bool {
        guard let latest = NumericVersion(latestVersion) else {
            throw GitHubUpdateCheckError.invalidVersion(latestVersion)
        }
        guard let current = NumericVersion(currentVersion) else {
            throw GitHubUpdateCheckError.invalidVersion(currentVersion)
        }
        return latest > current
    }
}
