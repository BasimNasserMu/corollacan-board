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
        case tooBig(Int, Int)

        var errorDescription: String? {
            switch self {
            case .noRelease: return "No firmware release found on GitHub."
            case let .missingAsset(name): return "The release has no \(name)."
            case .checksum: return "The download doesn't match its SHA-256 checksum. Try again."
            case .notEsp32Image: return "That file isn't an ESP32 firmware image."
            case let .tooBig(n, slot): return "The image is \(n / 1024) KB, more than the board's \(slot / 1024) KB slot."
            }
        }
    }

    /// Each OTA slot was 0x140000 bytes up to firmware 1.6; 1.6.1 moves the board to 0x1E0000.
    static let slotSize = 0x140000

    /// The release that moves a board to the bigger flash layout. Boards still on the old
    /// layout are offered this one first: newer firmware (1.7+, Bluetooth) doesn't fit there.
    static let layoutStep = "1.6.1"

    /// Test builds of a branch, published as prereleases "bt-test-<version>". The app never
    /// offers them as updates; they are listed separately so they install without Files.
    static let testPrefix = "bt-test-"

    static func version(ofTag tag: String) -> String {
        if tag.hasPrefix("fw-") { return String(tag.dropFirst(3)) }
        if tag.hasPrefix(testPrefix) { return "\(tag.dropFirst(testPrefix.count)) (test)" }
        return tag
    }

    /// All releases of the repo (firmware "fw-*" and app "app-*"), from the public releases feed.
    static func releases() async throws -> [GitHubRelease] {
        let data = try await fetch(URL(string: "https://github.com/\(repo)/releases.atom")!)
        let parser = ReleaseFeedParser()
        let xml = XMLParser(data: data)
        xml.delegate = parser
        guard xml.parse() else { throw BoardError.http(0, "Couldn't read the GitHub releases feed.") }
        return parser.releases
    }

    /// GET that fails on anything but HTTP 200 (a missing release file is a 404 page, not data).
    static func fetch(_ url: URL) async throws -> Data {
        var r = URLRequest(url: url)
        r.cachePolicy = .reloadIgnoringLocalCacheData
        let (data, response) = try await URLSession.shared.data(for: r)
        if let http = response as? HTTPURLResponse, http.statusCode != 200 {
            if http.statusCode == 404 { throw Failure.missingAsset(url.lastPathComponent) }
            if http.statusCode == 403 || http.statusCode == 429 {
                throw BoardError.http(http.statusCode, "GitHub is limiting requests from this network right now. Try again in a few minutes.")
            }
            throw BoardError.http(http.statusCode, "GitHub answered HTTP \(http.statusCode).")
        }
        return data
    }

    /// The newest published (not draft, not prerelease) release whose tag starts with `prefix`.
    static func newest(_ prefix: String, in releases: [GitHubRelease]) -> GitHubRelease? {
        releases
            .filter { $0.tagName.hasPrefix(prefix) }
            .max { Version.isNewer(String($1.tagName.dropFirst(prefix.count)), than: String($0.tagName.dropFirst(prefix.count))) }
    }

    /// The newest firmware release.
    static func latest() async throws -> GitHubRelease {
        guard let r = newest("fw-", in: try await releases()) else { throw Failure.noRelease }
        return r
    }

    /// The release to offer this board: the newest, or the layout step if the board needs it
    /// first. `step` is true when the layout step is offered in place of a newer release.
    /// `test` is the newest test build, if any.
    static func offer(for stats: BoardStats?) async throws -> (release: GitHubRelease, step: Bool, test: GitHubRelease?) {
        let all = try await releases()
        let test = newest(testPrefix, in: all)
        guard let r = newest("fw-", in: all) else { throw Failure.noRelease }
        let v = version(ofTag: r.tagName)
        if let stats, stats.layout != "big", Version.isNewer(v, than: layoutStep),
           Version.isNewer(layoutStep, than: stats.version),
           let step = all.first(where: { $0.tagName == "fw-\(layoutStep)" }) {
            return (step, true, test)
        }
        return (r, false, test)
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
    static func download(_ release: GitHubRelease, slot: Int = slotSize) async throws -> Image {
        let sumData = try await fetch(release.asset("SHA256SUMS.txt").browserDownloadUrl)
        let data = try await fetch(release.asset("firmware.bin").browserDownloadUrl)
        let digest = sha256(data)
        guard listedSha256(sumData, for: "firmware.bin") == digest else { throw Failure.checksum }
        try validate(data, slot: slot)
        return Image(version: version(ofTag: release.tagName), data: data, sha256: digest, origin: "\(release.tagName) from GitHub")
    }

    /// A .bin picked from Files.
    static func load(file url: URL, slot: Int = slotSize) throws -> Image {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let data = try Data(contentsOf: url)
        try validate(data, slot: slot)
        return Image(version: "?", data: data, sha256: sha256(data), origin: url.lastPathComponent)
    }

    /// Cheap checks before sending: ESP32 app images start with magic byte 0xE9 and must fit the slot.
    /// The board checks the full image again before it will boot it.
    static func validate(_ data: Data, slot: Int) throws {
        guard data.count > 1024, data.first == 0xE9 else { throw Failure.notEsp32Image }
        guard data.count <= slot else { throw Failure.tooBig(data.count, slot) }
    }

    static func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

/// Reads <entry> elements of a GitHub releases.atom feed.
private final class ReleaseFeedParser: NSObject, XMLParserDelegate {
    private(set) var releases: [GitHubRelease] = []
    private var inEntry = false
    private var text = ""
    private var id = "", title = "", content = "", updated = "", link = ""

    func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?,
                qualifiedName: String?, attributes: [String: String] = [:]) {
        text = ""
        if name == "entry" {
            inEntry = true
            id = ""; title = ""; content = ""; updated = ""; link = ""
        } else if inEntry, name == "link", let href = attributes["href"] {
            link = href
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        text += string
    }

    func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
        guard inEntry else { return }
        switch name {
        case "id": id = text
        case "title": title = text
        case "content": content = text
        case "updated": updated = text
        case "entry":
            inEntry = false
            // id ends with ".../<tag>"; the tag is also the last part of the release link
            let tag = String(link.split(separator: "/").last ?? id.split(separator: "/").last ?? "")
            guard !tag.isEmpty, let url = URL(string: link) else { return }
            releases.append(GitHubRelease(
                tagName: tag,
                name: title,
                body: Self.plainText(content),
                publishedAt: ISO8601DateFormatter().date(from: updated),
                htmlUrl: url))
        default: break
        }
        text = ""
    }

    /// The feed's notes are HTML; keep the text.
    static func plainText(_ html: String) -> String {
        var s = html.replacingOccurrences(of: "<li>", with: "• ")
        s = s.replacingOccurrences(of: "</li>", with: "\n").replacingOccurrences(of: "</p>", with: "\n")
        s = s.replacingOccurrences(of: "<br>", with: "\n")
        s = s.replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
        for (k, v) in ["&amp;": "&", "&lt;": "<", "&gt;": ">", "&quot;": "\"", "&#39;": "'"] {
            s = s.replacingOccurrences(of: k, with: v)
        }
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
