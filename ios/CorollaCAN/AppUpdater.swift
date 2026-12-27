import Foundation
import Observation
import SwiftUI

/// Self-update for a sideloaded app: finds a newer "app-<version>" release on GitHub, downloads the
/// unsigned .ipa (checked against SHA256SUMS.txt) into Documents/Updates, and hands it to the share
/// sheet so the signing app (Dokkan) can sign and install it.
@MainActor
@Observable
final class AppUpdater {
    enum Phase: Equatable {
        case idle
        case checking
        case downloading
        case ready(URL)
        case failed(String)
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

    func download() async {
        guard let release = latest else { return }
        guard let ipa = release.assets.first(where: { $0.name.hasSuffix(".ipa") }) else {
            phase = .failed("The release has no .ipa file.")
            return
        }
        phase = .downloading
        do {
            let (tmp, _) = try await URLSession.shared.download(from: ipa.browserDownloadUrl)
            let data = try Data(contentsOf: tmp)
            if let sums = release.asset("SHA256SUMS.txt") {
                let (sumData, _) = try await URLSession.shared.data(from: sums.browserDownloadUrl)
                guard FirmwareSource.listedSha256(sumData, for: ipa.name) == FirmwareSource.sha256(data) else {
                    phase = .failed("The download doesn't match its SHA-256 checksum. Try again.")
                    return
                }
            }
            let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            let dir = docs.appendingPathComponent("Updates", isDirectory: true)
            // keep only the newest download
            try? FileManager.default.removeItem(at: dir)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let file = dir.appendingPathComponent(ipa.name)
            try data.write(to: file)
            phase = .ready(file)
        } catch {
            phase = .failed(error.localizedDescription)
        }
    }
}

/// Settings > App update
struct AppUpdatePage: View {
    @Environment(AppUpdater.self) private var updater

    var body: some View {
        Form {
            Section {
                LabeledContent("Installed", value: AppUpdater.currentVersion)
                LabeledContent("Latest on GitHub", value: updater.latestVersion ?? "–")
                if let date = updater.latest?.publishedAt {
                    LabeledContent("Published", value: date.formatted(date: .abbreviated, time: .shortened))
                }
                Button("Check again") { Task { await updater.check(force: true) } }
                    .disabled(updater.phase == .checking || updater.phase == .downloading)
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
                    case let .ready(file):
                        ShareLink(item: file) {
                            Label("Open in Dokkan to install", systemImage: "square.and.arrow.up")
                                .bold()
                        }
                        Text("In the share sheet pick **دكـان KD**. It signs and installs the update; this app then restarts as \(updater.latestVersion ?? "the new version").")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    default:
                        Button("Download \(updater.latestVersion ?? "")") { Task { await updater.download() } }
                            .bold()
                    }
                } header: {
                    Text("Update")
                } footer: {
                    Text("The download is kept in Files > On My iPhone > CorollaCAN > Updates.")
                }
            }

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
}
