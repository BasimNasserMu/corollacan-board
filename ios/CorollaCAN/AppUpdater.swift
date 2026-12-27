import Foundation
import Observation
import SwiftUI

/// Self-update for a sideloaded app: finds a newer "app-<version>" release on GitHub, downloads the
/// unsigned .ipa, and (with the user's Dokkan group ID set) has Dokkan's server sign it, then opens
/// the itms-services install link it returns: one tap, then iOS's own Install prompt.
/// Dokkan's signing call (traced 2026-12-28): POST https://dokkankd.me/API/UsersSign.php?...&Group_id=<id>
/// with multipart field "file" -> {"app":[{"url":"itms-services://...","status":"Ok"}]}.
///
/// Without a group ID it falls back to downloading the
/// unsigned .ipa (checked against SHA256SUMS.txt) into Documents/Updates (Files > On My iPhone >
/// CorollaCAN > Updates), then launches Dokkan. Dokkan ignores files handed to it from outside
/// (share sheet or tapping in Files both just open its home screen), so the file is picked inside
/// Dokkan; as the newest file it is at the top of Recents in Dokkan's picker.
@MainActor
@Observable
final class AppUpdater {
    enum Phase: Equatable {
        case idle
        case checking
        case downloading
        case signing
        case installing
        case ready(URL)
        case failed(String)
    }

    /// Dokkan group (subscription) ID, entered once by the user. It is what identifies the account to
    /// Dokkan's signing server, so it stays on this iPhone (never in the public repo).
    var dokkanGroup: String = UserDefaults.standard.string(forKey: "dokkanGroup") ?? "" {
        didSet { UserDefaults.standard.set(dokkanGroup.trimmingCharacters(in: .whitespaces), forKey: "dokkanGroup") }
    }

    var canSignDirectly: Bool { !dokkanGroup.trimmingCharacters(in: .whitespaces).isEmpty }

    var busy: Bool {
        switch phase {
        case .checking, .downloading, .signing, .installing: return true
        default: return false
        }
    }

    private(set) var latest: GitHubRelease?
    private(set) var phase: Phase = .idle
    private(set) var lastCheck: Date?

    static var currentVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
    }

    var latestVersion: String? { latest.map { String($0.tagName.dropFirst("app-".count)) } }

    var updateAvailable: Bool {
        guard let v = latestVersion else { return false }
        return Version.isNewer(v, than: Self.currentVersion)
    }

    /// Checks at most every 10 minutes unless forced.
    func check(force: Bool = false) async {
        if !force, let last = lastCheck, Date().timeIntervalSince(last) < 600 { return }
        if case .downloading = phase { return }
        phase = .checking
        do {
            latest = FirmwareSource.newest("app-", in: try await FirmwareSource.releases())
            lastCheck = Date()
            phase = .idle
        } catch {
            phase = .failed(error.localizedDescription)
        }
    }

    /// `open` is the view's SwiftUI `openURL` action, used to hand the install link to iOS.
    func download(open: OpenURLAction) async {
        guard let release = latest else { return }
        guard let version = latestVersion else { return }
        // CI names it CorollaCAN-<version>-unsigned.ipa (see .github/workflows/ios.yml)
        let ipa = release.asset("CorollaCAN-\(version)-unsigned.ipa")
        phase = .downloading
        do {
            let data = try await FirmwareSource.fetch(ipa.browserDownloadUrl)
            let sumData = try await FirmwareSource.fetch(release.asset("SHA256SUMS.txt").browserDownloadUrl)
            guard FirmwareSource.listedSha256(sumData, for: ipa.name) == FirmwareSource.sha256(data) else {
                phase = .failed("The download doesn't match its SHA-256 checksum. Try again.")
                return
            }
            let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            let dir = docs.appendingPathComponent("Updates", isDirectory: true)
            // keep only the newest download
            try? FileManager.default.removeItem(at: dir)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let file = dir.appendingPathComponent(ipa.name)
            try data.write(to: file)
            if canSignDirectly {
                phase = .signing
                let link = try await DokkanSigner.sign(data, fileName: ipa.name, group: dokkanGroup.trimmingCharacters(in: .whitespaces))
                phase = .installing
                open(link)
                // iOS shows its Install prompt; installing replaces (and quits) this app.
                phase = .ready(file)
            } else {
                phase = .ready(file)
            }
        } catch {
            phase = .failed(error.localizedDescription)
        }
    }
}

/// Dokkan's server-side signing call (the same request the Dokkan app makes).
enum DokkanSigner {
    private struct Reply: Decodable {
        struct App: Decodable {
            let url: String?
            let status: String?
        }

        let app: [App]?
    }

    static func sign(_ ipa: Data, fileName: String, group: String) async throws -> URL {
        var c = URLComponents(string: "https://dokkankd.me/API/UsersSign.php")!
        c.queryItems = [
            URLQueryItem(name: "app", value: "yes"),
            URLQueryItem(name: "language", value: "ar"),
            URLQueryItem(name: "url", value: "https://dokkankd.me"),
            URLQueryItem(name: "ipa", value: "a"),
            URLQueryItem(name: "Group_id", value: group),
            URLQueryItem(name: "Bundle", value: ""),
            URLQueryItem(name: "Name", value: ""),
            URLQueryItem(name: "Version", value: ""),
            URLQueryItem(name: "Risgn", value: "app_file"),
            URLQueryItem(name: "profile", value: ""),
        ]
        let boundary = "corollacan-\(UUID().uuidString)"
        var r = URLRequest(url: c.url!, timeoutInterval: 180)
        r.httpMethod = "POST"
        r.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        // Dokkan's server only hands out a working download link when the sign request comes
        // from its own app: with any other User-Agent the manifest's download URL leads to /404
        // and iOS cancels the install without a word. So present the same headers its app sends.
        r.setValue(dokkanUserAgent, forHTTPHeaderField: "User-Agent")
        r.setValue("ar;q=1.0", forHTTPHeaderField: "Accept-Language")
        var body = Data()
        body.append(Data("--\(boundary)\r\n".utf8))
        body.append(Data("Content-Disposition: form-data; name=\"file\"; filename=\"\(fileName)\"\r\n".utf8))
        body.append(Data("Content-Type: application/octet-stream\r\n\r\n".utf8))
        body.append(ipa)
        body.append(Data("\r\n--\(boundary)--\r\n".utf8))

        let (data, response) = try await URLSession.shared.upload(for: r, from: body)
        if let http = response as? HTTPURLResponse, http.statusCode != 200 {
            throw BoardError.http(http.statusCode, "Dokkan's server answered HTTP \(http.statusCode).")
        }
        guard let app = (try? JSONDecoder().decode(Reply.self, from: data))?.app?.first,
              app.status?.lowercased() == "ok",
              let s = app.url, let link = URL(string: s), link.scheme == "itms-services"
        else {
            let text = String(decoding: data.prefix(300), as: UTF8.self)
            throw BoardError.http(0, "Dokkan didn't sign it. Check the group ID. Reply: \(text)")
        }
        try await checkDownload(link)
        return link
    }

    static var dokkanUserAgent: String {
        "ShopPlus/3.4 (seipa.dokkankd.me; build:9.5.0.0; iOS \(osVersion)) Alamofire/5.0.5"
    }

    /// iOS version as Settings shows it ("27.2.1", or "27.2" when there's no patch number).
    static var osVersion: String {
        let v = ProcessInfo.processInfo.operatingSystemVersion
        return v.patchVersion > 0 ? "\(v.majorVersion).\(v.minorVersion).\(v.patchVersion)" : "\(v.majorVersion).\(v.minorVersion)"
    }

    /// Follows the itms link's manifest to the package URL and makes sure it reaches the .ipa,
    /// so a refused download shows as an error here instead of a silent failure in iOS.
    static func checkDownload(_ link: URL) async throws {
        guard let manifest = URLComponents(url: link, resolvingAgainstBaseURL: false)?
                .queryItems?.first(where: { $0.name == "url" })?.value.flatMap({ URL(string: $0) }) else { return }
        let (data, _) = try await URLSession.shared.data(from: manifest)
        guard let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let items = plist["items"] as? [[String: Any]],
              let assets = items.first?["assets"] as? [[String: Any]],
              let s = assets.first(where: { $0["kind"] as? String == "software-package" })?["url"] as? String,
              let package = URL(string: s) else { return }
        var head = URLRequest(url: package, timeoutInterval: 30)
        head.httpMethod = "HEAD"
        // The download link also only answers iOS's installer (appstored); anything else gets
        // /404. Ask the way appstored will, so this checks what the real install will see.
        head.setValue("com.apple.appstored/1.0 iOS/\(osVersion)", forHTTPHeaderField: "User-Agent")
        let (_, response) = try await URLSession.shared.data(for: head)
        if let final = response.url, final.path.contains("404") || !final.path.lowercased().hasSuffix(".ipa") {
            throw BoardError.http(0, "Dokkan signed it, but its download link is refused (\(final.path)). Install it from Dokkan instead.")
        }
    }
}

/// Settings > App update
struct AppUpdatePage: View {
    @Environment(AppUpdater.self) private var updater
    @Environment(\.openURL) private var openURL

    var body: some View {
        Form {
            Section {
                LabeledContent("Installed", value: AppUpdater.currentVersion)
                LabeledContent("Latest on GitHub", value: updater.latestVersion ?? "–")
                if let date = updater.latest?.publishedAt {
                    LabeledContent("Published", value: date.formatted(date: .abbreviated, time: .shortened))
                }
                Button("Check again") { Task { await updater.check(force: true) } }
                    .disabled(updater.busy)
                if updater.phase == .checking {
                    HStack { ProgressView(); Text("Checking GitHub…").foregroundStyle(.secondary) }
                } else if updater.latest != nil, !updater.updateAvailable {
                    Label("This is the newest version.", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                }
            }

            if updater.updateAvailable, let release = updater.latest {
                if let notes = release.body, !notes.isEmpty {
                    Section("What's new") {
                        Text(notes).font(.footnote)
                    }
                }
                Section {
                    switch updater.phase {
                    case .downloading:
                        HStack { ProgressView(); Text("Downloading…").foregroundStyle(.secondary) }
                    case .signing:
                        HStack { ProgressView(); Text("Signing with Dokkan…").foregroundStyle(.secondary) }
                    case .installing:
                        HStack { ProgressView(); Text("Opening the installer…").foregroundStyle(.secondary) }
                    case .ready where updater.canSignDirectly:
                        Text("Tap **Install** in the iOS prompt. If it didn't appear, try again.")
                            .font(.footnote)
                        Button("Update now again") { Task { await updater.download(open: openURL) } }
                    case let .ready(file):
                        Button {
                            openDokkan()
                        } label: {
                            Label("Open دكـان KD", systemImage: "arrow.up.forward.app").bold()
                        }
                        Text("In دكـان KD, add an app and pick **\(file.lastPathComponent)**: it's the newest file under Recents, or in On My iPhone > BusTap > Updates.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    default:
                        if updater.canSignDirectly {
                            Button("Update now to \(updater.latestVersion ?? "")") { Task { await updater.download(open: openURL) } }
                                .bold()
                        } else {
                            Button("Download \(updater.latestVersion ?? "")") { Task { await updater.download(open: openURL) } }
                                .bold()
                        }
                    }
                } header: {
                    Text("Update")
                } footer: {
                    Text("The download is kept in Files > On My iPhone > BusTap > Updates.")
                }
            }

            DokkanSection()

            if case let .failed(why) = updater.phase {
                Section {
                    Label(why, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.red)
                }
            }
        }
        .navigationTitle("App update")
        .navigationBarTitleDisplayMode(.inline)
        .task { await updater.check() }
    }

    /// Dokkan's own URL scheme with nothing after it: just launches the app.
    private func openDokkan() {
        guard let url = URL(string: "emad.seipa.app://") else { return }
        openURL(url)
    }
}

/// The Dokkan group ID field (App update page).
private struct DokkanSection: View {
    @Environment(AppUpdater.self) private var updater
    @State private var group = ""

    var body: some View {
        Section {
            TextField("Group ID (numbers)", text: $group)
                .keyboardType(.numberPad)
                .onSubmit { updater.dokkanGroup = group }
            Button("Save") { updater.dokkanGroup = group }
                .disabled(group == updater.dokkanGroup)
        } header: {
            Text("One-tap install with دكـان KD")
        } footer: {
            Text(updater.canSignDirectly
                 ? "Set. Update now downloads the new version, has Dokkan's server sign it for your subscription, and opens iOS's Install prompt."
                 : "Optional. With your Dokkan group ID, Update now signs and installs in one tap. Without it, the update is downloaded and you pick it inside Dokkan.")
        }
        .onAppear { group = updater.dokkanGroup }
    }
}
