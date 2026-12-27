import CryptoKit
import Foundation

/// Firmware releases on GitHub: tags "fw-<version>" carrying firmware.bin and SHA256SUMS.txt.
enum FirmwareSource {
    static let repo = "BasimNasserMu/corollacan-board"
    static let releasesPage = URL(string: "https://github.com/\(repo)/releases")!

    struct Image: Equatable {
        let version: String
        let data: Data
        let sha256: String
        let origin: String  // "fw-1.3 from GitHub" or a file name
    }

    enum Failure: LocalizedError {
        case noRelease
        case missingAsset(String)
        case checksum
        case notEsp32Image
        case tooBig(Int)

        var errorDescription: String? {
            switch self {
            case .noRelease: return "No firmware release found on GitHub."
            case let .missingAsset(name): return "The release has no \(name)."
            case .checksum: return "The download doesn't match its SHA-256 checksum. Try again."
            case .notEsp32Image: return "That file isn't an ESP32 firmware image."
            case let .tooBig(n): return "The image is \(n / 1024) KB, more than the board's 1280 KB slot."
            }
        }
    }

    /// Each OTA slot on the board is 0x140000 bytes.
    static let slotSize = 0x140000

    private static let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.keyDecodingStrategy = .convertFromSnakeCase
        d.dateDecodingStrategy = .iso8601
        return d
    }()

    static func version(ofTag tag: String) -> String {
        tag.hasPrefix("fw-") ? String(tag.dropFirst(3)) : tag
    }

    /// All releases of the repo (firmware "fw-*" and app "app-*").
    static func releases() async throws -> [GitHubRelease] {
        var r = URLRequest(url: URL(string: "https://api.github.com/repos/\(repo)/releases?per_page=50")!)
        r.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        r.cachePolicy = .reloadIgnoringLocalCacheData
        let (data, response) = try await URLSession.shared.data(for: r)
        if let http = response as? HTTPURLResponse, http.statusCode != 200 {
            throw BoardError.http(http.statusCode, "GitHub answered HTTP \(http.statusCode).")
        }
        return try decoder.decode([GitHubRelease].self, from: data)
    }

    /// The newest published (not draft, not prerelease) release whose tag starts with `prefix`.
    static func newest(_ prefix: String, in releases: [GitHubRelease]) -> GitHubRelease? {
        releases
            .filter { !$0.draft && !$0.prerelease && $0.tagName.hasPrefix(prefix) }
            .max { Version.isNewer(String($1.tagName.dropFirst(prefix.count)), than: String($0.tagName.dropFirst(prefix.count))) }
    }

    /// The newest firmware release.
    static func latest() async throws -> GitHubRelease {
        guard let r = newest("fw-", in: try await releases()) else { throw Failure.noRelease }
        return r
    }

    /// The SHA-256 listed for `name` in a SHA256SUMS.txt ("<hex>  <name>" lines).
    static func listedSha256(_ sums: Data, for name: String) -> String? {
        String(decoding: sums, as: UTF8.self)
            .split(whereSeparator: \.isNewline)
            .compactMap { line -> String? in
                let parts = line.split(separator: " ", omittingEmptySubsequences: true)
                guard parts.count >= 2, parts.last?.trimmingCharacters(in: CharacterSet(charactersIn: "*")) == name else { return nil }
                return parts[0].lowercased()
            }.first
    }

    /// Downloads firmware.bin and checks it against SHA256SUMS.txt.
    static func download(_ release: GitHubRelease) async throws -> Image {
        guard let bin = release.asset("firmware.bin") else { throw Failure.missingAsset("firmware.bin") }
        guard let sums = release.asset("SHA256SUMS.txt") else { throw Failure.missingAsset("SHA256SUMS.txt") }
        let (sumData, _) = try await URLSession.shared.data(from: sums.browserDownloadUrl)
        let (data, _) = try await URLSession.shared.data(from: bin.browserDownloadUrl)
        let digest = sha256(data)
        guard listedSha256(sumData, for: "firmware.bin") == digest else { throw Failure.checksum }
        try validate(data)
        return Image(version: version(ofTag: release.tagName), data: data, sha256: digest, origin: "\(release.tagName) from GitHub")
    }

    /// A .bin picked from Files.
    static func load(file url: URL) throws -> Image {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let data = try Data(contentsOf: url)
        try validate(data)
        return Image(version: "?", data: data, sha256: sha256(data), origin: url.lastPathComponent)
    }

    /// Cheap checks before sending: ESP32 app images start with magic byte 0xE9 and must fit the slot.
    /// The board checks the full image again before it will boot it.
    static func validate(_ data: Data) throws {
        guard data.count > 1024, data.first == 0xE9 else { throw Failure.notEsp32Image }
        guard data.count <= slotSize else { throw Failure.tooBig(data.count) }
    }

    static func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}
