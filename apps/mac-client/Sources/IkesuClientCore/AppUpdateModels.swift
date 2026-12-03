import CryptoKit
import Foundation

public struct AppSemanticVersion: Comparable, Equatable, CustomStringConvertible, Sendable {
    public let major: Int
    public let minor: Int
    public let patch: Int

    public init(major: Int, minor: Int, patch: Int) {
        self.major = major
        self.minor = minor
        self.patch = patch
    }

    public var description: String {
        "\(major).\(minor).\(patch)"
    }

    public static func parse(_ raw: String) -> AppSemanticVersion? {
        var trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("ikesu-app-v") {
            trimmed = String(trimmed.dropFirst("ikesu-app-v".count))
        } else if trimmed.hasPrefix("v") {
            trimmed = String(trimmed.dropFirst())
        }
        let parts = trimmed.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3,
              let major = Int(parts[0]), major >= 0,
              let minor = Int(parts[1]), minor >= 0,
              let patch = Int(parts[2]), patch >= 0 else {
            return nil
        }
        return AppSemanticVersion(major: major, minor: minor, patch: patch)
    }

    public static func < (lhs: AppSemanticVersion, rhs: AppSemanticVersion) -> Bool {
        if lhs.major != rhs.major { return lhs.major < rhs.major }
        if lhs.minor != rhs.minor { return lhs.minor < rhs.minor }
        return lhs.patch < rhs.patch
    }
}

public struct AppReleaseInfo: Equatable, Sendable {
    public let version: AppSemanticVersion
    public let tagName: String
    public let zipURL: URL
    public let sha256SumsURL: URL
    public let htmlURL: URL?
    public let notes: String

    public init(
        version: AppSemanticVersion,
        tagName: String,
        zipURL: URL,
        sha256SumsURL: URL,
        htmlURL: URL?,
        notes: String
    ) {
        self.version = version
        self.tagName = tagName
        self.zipURL = zipURL
        self.sha256SumsURL = sha256SumsURL
        self.htmlURL = htmlURL
        self.notes = notes
    }
}

public enum AppUpdateSelector {
    public static let tagPrefix = "ikesu-app-v"
    public static let zipAssetName = "Ikesu-darwin-arm64.zip"
    public static let checksumAssetName = "SHA256SUMS"

    private struct GitHubRelease: Decodable {
        struct Asset: Decodable {
            let name: String
            let browser_download_url: String
        }

        let tag_name: String
        let draft: Bool
        let prerelease: Bool
        let html_url: String?
        let body: String?
        let assets: [Asset]
    }

    public static func selectLatestUpdate(
        fromReleasesJSON data: Data,
        currentVersion: AppSemanticVersion
    ) throws -> AppReleaseInfo? {
        let releases = try JSONDecoder().decode([GitHubRelease].self, from: data)
        var best: AppReleaseInfo?

        for release in releases {
            guard !release.draft, !release.prerelease else { continue }
            guard release.tag_name.hasPrefix(tagPrefix) else { continue }
            guard let version = AppSemanticVersion.parse(release.tag_name), version > currentVersion else {
                continue
            }
            guard let zipAsset = release.assets.first(where: { $0.name == zipAssetName }),
                  let sumsAsset = release.assets.first(where: { $0.name == checksumAssetName }),
                  let zipURL = URL(string: zipAsset.browser_download_url),
                  let sumsURL = URL(string: sumsAsset.browser_download_url),
                  zipURL.scheme == "https",
                  sumsURL.scheme == "https" else {
                continue
            }
            let candidate = AppReleaseInfo(
                version: version,
                tagName: release.tag_name,
                zipURL: zipURL,
                sha256SumsURL: sumsURL,
                htmlURL: release.html_url.flatMap(URL.init(string:)),
                notes: release.body ?? ""
            )
            if let existing = best {
                if candidate.version > existing.version {
                    best = candidate
                }
            } else {
                best = candidate
            }
        }
        return best
    }
}

public enum AppUpdateChecksum {
    public static func expectedSHA256(forFileName fileName: String, inSumsText text: String) -> String? {
        for rawLine in text.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty else { continue }
            let tokens = line.split(whereSeparator: { $0 == " " || $0 == "\t" })
            guard tokens.count >= 2 else { continue }
            let digest = String(tokens[0]).lowercased()
            var name = String(tokens[1])
            if name.hasPrefix("*") {
                name = String(name.dropFirst())
            }
            guard digest.count == 64,
                  digest.allSatisfy({ ("0"..."9").contains($0) || ("a"..."f").contains($0) }) else {
                continue
            }
            if name == fileName {
                return digest
            }
        }
        return nil
    }

    public static func sha256Hex(of data: Data) -> String {
        let digest = SHA256.hash(data: data)
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    public static func verify(data: Data, fileName: String, sumsText: String) -> Bool {
        guard let expected = expectedSHA256(forFileName: fileName, inSumsText: sumsText) else {
            return false
        }
        return sha256Hex(of: data) == expected
    }
}
