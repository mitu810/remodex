// Purpose: Resolves stable releases of the bridge package from this fork.

import Foundation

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
        guard (response as? HTTPURLResponse)?.statusCode == 200 else {
            throw URLError(.badServerResponse)
        }
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let release = try decoder.decode(Release.self, from: data)
        guard let version = release.bridgeVersion else {
            throw URLError(.cannotParseResponse)
        }
        return version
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
