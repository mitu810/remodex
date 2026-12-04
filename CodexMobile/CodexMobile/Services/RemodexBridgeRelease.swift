// Purpose: Resolves stable releases of the bridge package from this fork.

import Foundation

enum RemodexBridgeReleaseError: Error {
    case httpStatus(Int)
    case missingReleaseAsset
}

enum RemodexBridgeRelease {
    static let repository = "mitu810/remodex"
    static let url = URL(string: "https://github.com/\(repository)/releases/latest")!
    static let updateCommand = "node update-remodex-bridge.cjs"

    private static let latestReleaseAPI = URL(string: "https://api.github.com/repos/\(repository)/releases/latest")!

    static func fetchLatestVersion() async throws -> String {
        var request = URLRequest(url: latestReleaseAPI, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 10)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let httpResponse = response as? HTTPURLResponse else {
            throw URLError(.badServerResponse)
        }
        guard httpResponse.statusCode == 200 else {
            throw RemodexBridgeReleaseError.httpStatus(httpResponse.statusCode)
        }
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let release = try decoder.decode(Release.self, from: data)
        guard let version = release.bridgeVersion else {
            throw RemodexBridgeReleaseError.missingReleaseAsset
        }
        return version
    }

    static func failureGuidanceMessage(for error: Error) -> String {
        if let releaseError = error as? RemodexBridgeReleaseError {
            switch releaseError {
            case .httpStatus(let code) where code == 403 || code == 429:
                return String(localized: "GitHub API rate limit reached (HTTP \(code)). Tap Status to try again later.")
            case .httpStatus(let code):
                return String(localized: "GitHub returned HTTP \(code) while checking bridge updates. Tap Status to try again.")
            case .missingReleaseAsset:
                return String(localized: "The latest GitHub release is missing a valid bridge update package. Tap Status to try again.")
            }
        }

        if let urlError = error as? URLError {
            switch urlError.code {
            case .timedOut:
                return String(localized: "Timed out after 10s reaching api.github.com. Check your network or proxy and tap Status to try again.")
            case .notConnectedToInternet, .networkConnectionLost, .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed:
                return String(localized: "Could not reach api.github.com (\(urlError.localizedDescription)). Tap Status to try again.")
            default:
                return String(localized: "GitHub update check failed (\(urlError.localizedDescription)). Tap Status to try again.")
            }
        }

        return String(localized: "Could not check GitHub for bridge updates (\(error.localizedDescription)). Tap Status to try again.")
    }

    private struct Release: Decodable {
        struct Asset: Decodable {
            let name: String
            let state: String
            let size: Int
            let digest: String?
            let browserDownloadUrl: String
        }

        let tagName: String
        let draft: Bool
        let prerelease: Bool
        let assets: [Asset]

        var bridgeVersion: String? {
            guard !draft, !prerelease,
                  tagName.range(of: #"^v(0|[1-9][0-9]*)(\.(0|[1-9][0-9]*)){2}$"#, options: .regularExpression) != nil else {
                return nil
            }
            let archive = "remodex-bridge-update.zip"
            let downloadURL = "https://github.com/\(repository)/releases/download/\(tagName)/\(archive)"
            guard let asset = assets.first(where: { $0.name == archive }),
                  asset.state == "uploaded", (1...(8 * 1024 * 1024)).contains(asset.size),
                  asset.browserDownloadUrl == downloadURL,
                  asset.digest?.range(of: #"^sha256:[0-9a-f]{64}$"#, options: .regularExpression) != nil else {
                return nil
            }
            return String(tagName.dropFirst())
        }
    }
}
