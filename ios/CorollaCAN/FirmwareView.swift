import SwiftUI
import UniformTypeIdentifiers

struct FirmwareView: View {
    @Environment(BoardStore.self) private var store

    @State private var release: GitHubRelease?
    @State private var testBuild: GitHubRelease?
    /// The offered release is the 1.6.1 layout step, not the newest one.
    @State private var layoutStep = false
    @State private var checking = false
    @State private var image: FirmwareSource.Image?
    @State private var downloading = false
    @State private var progress: Double?
    @State private var status: String?
    @State private var failed = false
    @State private var confirmInstall = false
    @State private var confirmRollback = false
    @State private var confirmReboot = false
    @State private var pickFile = false
    @State private var askPassword = false
    @State private var passwordEntry = ""
    @State private var pendingAction: Action?

    private enum Action { case install, rollback, reboot }

    private var busy: Bool { progress != nil || downloading }

    var body: some View {
        NavigationStack {
            Form {
                installedSection
                updateSection
                if let testBuild { testSection(testBuild) }
                if image != nil { installSection }
                if let status {
                    Section {
                        Label(status, systemImage: failed ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                            .foregroundStyle(failed ? .red : .green)
                    }
                }
                recoverySection
            }
            .navigationTitle("Firmware")
            .toolbar { ToolbarItem(placement: .topBarTrailing) { LinkBadge() } }
            .task(id: "\(store.stats?.version ?? "")/\(store.stats?.layout ?? "")") { await check() }
            .refreshable { await check() }
            // Files only: `.item` also matches folders, which switches the picker into a mode
            // where tapping a file does nothing.
            .fileImporter(isPresented: $pickFile, allowedContentTypes: Self.binTypes) { result in
                do {
                    image = try FirmwareSource.load(file: result.get(), slot: store.stats?.slotBytes ?? FirmwareSource.slotSize)
                    status = nil
                } catch {
                    show(error)
                }
            }
            .confirmationDialog(installTitle, isPresented: $confirmInstall, titleVisibility: .visible) {
                Button("Install") { run(.install) }
            } message: {
                Text(image?.version == FirmwareSource.layoutStep
                     ? "Park the car and keep its power on. After the upload the board restarts up to three times while it moves to the bigger flash layout (about 15 s). Settings are kept."
                     : "Park the car first: the board refuses updates while moving. CAN reading continues during the upload; the board restarts at the end (about 2 s).")
            }
            .confirmationDialog("Go back to the previous firmware?", isPresented: $confirmRollback, titleVisibility: .visible) {
                Button("Roll back", role: .destructive) { run(.rollback) }
            } message: {
                Text(store.stats?.fwOther.map { "The other slot (\($0.partition)) holds the firmware built \($0.built)." } ?? "")
            }
            .confirmationDialog("Restart the board?", isPresented: $confirmReboot, titleVisibility: .visible) {
                Button("Restart") { run(.reboot) }
            }
            .alert("Admin password", isPresented: $askPassword) {
                SecureField("Password", text: $passwordEntry)
                Button("Cancel", role: .cancel) { pendingAction = nil }
                Button("OK") {
                    store.adminPassword = passwordEntry
                    if let a = pendingAction { run(a) }
                }
            } message: {
                Text("The board's admin password (corolla2021 until you change it). Saved in this iPhone's Keychain.")
            }
        }
    }

    /// What the Files picker lets you choose: any regular file (firmware.bin is plain data).
    private static let binTypes: [UTType] = {
        var types: [UTType] = [.data]
        if let bin = UTType(filenameExtension: "bin"), !types.contains(bin) { types.append(bin) }
        return types
    }()

    private var installTitle: String {
        guard let image else { return "" }
        return image.version == "?" ? "Install \(image.origin)?" : "Install firmware \(image.version)?"
    }

    // MARK: sections

    private var installedSection: some View {
        Section("On the board") {
            if let s = store.stats {
                LabeledContent("Version", value: s.version)
                LabeledContent("Slot", value: s.partition ?? "?")
                if let b = s.build { LabeledContent("Built", value: b) }
                if let kb = s.slotKb {
                    LabeledContent("Flash layout", value: "\(s.layout == "big" ? "Large" : "Standard"), \(kb) KB slots")
                }
                if let note = s.layoutNote {
                    Label("Layout not changed: \(note)", systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                }
                LabeledContent("Previous firmware", value: s.fwOther.map { "\($0.partition), built \($0.built)" } ?? "none")
            } else {
                Text("Not connected").foregroundStyle(.secondary)
            }
        }
    }

    private var updateSection: some View {
        Section {
            if checking {
                HStack { ProgressView(); Text("Checking GitHub…").foregroundStyle(.secondary) }
            } else if let release {
                let v = FirmwareSource.version(ofTag: release.tagName)
                LabeledContent(layoutStep ? "Next step" : "Latest release", value: v)
                if layoutStep {
                    Label("Install \(v) first. It moves the board to a bigger flash layout that newer firmware (Bluetooth OBD) needs, and keeps your settings. Then come back for the newest version.", systemImage: "arrow.up.square")
                        .font(.footnote)
                }
                if let date = release.publishedAt {
                    LabeledContent("Published", value: date.formatted(date: .abbreviated, time: .omitted))
                }
                if let notes = release.body, !notes.isEmpty {
                    Text(notes).font(.footnote).foregroundStyle(.secondary)
                }
                if let installed = store.stats?.version, !Version.isNewer(v, than: installed) {
                    Label("The board is up to date.", systemImage: "checkmark.seal").foregroundStyle(.green)
                }
                Button {
                    Task { await download(release) }
                } label: {
                    if downloading { HStack { ProgressView(); Text("Downloading…") } } else { Text("Download \(v)") }
                }
                .disabled(busy)
            } else {
                Button("Check for updates") { Task { await check() } }
            }
            Button("Install a .bin from Files…") { pickFile = true }.disabled(busy)
        } header: {
            Text("Update")
        } footer: {
            Text("Releases come from github.com/\(FirmwareSource.repo). Download while the phone has internet, then install while connected to the board.")
        }
    }

    private func testSection(_ build: GitHubRelease) -> some View {
        Section {
            LabeledContent("Test build", value: FirmwareSource.version(ofTag: build.tagName))
            if let date = build.publishedAt {
                LabeledContent("Published", value: date.formatted(date: .abbreviated, time: .shortened))
            }
            Button("Download test build") { Task { await download(build) } }
                .disabled(busy)
        } header: {
            Text("Test builds")
        } footer: {
            Text("Experimental firmware from a branch. Install only when you are testing it; roll back here if it misbehaves.")
        }
    }

    private var installSection: some View {
        Section("Ready to install") {
            if let image {
                LabeledContent("Image", value: image.origin)
                LabeledContent("Size", value: "\(image.data.count / 1024) KB")
                LabeledContent("SHA-256", value: String(image.sha256.prefix(16)) + "…")
                if let progress {
                    ProgressView(value: progress) {
                        Text(progress < 1 ? "Uploading \(Int(progress * 100))%" : "Board is checking the image…")
                    }
                } else {
                    Button("Install on the board") { confirmInstall = true }
                        .bold()
                        .disabled(!store.isConnected)
                }
            }
        }
    }

    private var recoverySection: some View {
        Section {
            Button("Roll back to the previous firmware", role: .destructive) { confirmRollback = true }
                .disabled(!store.isConnected || store.stats?.fwOther == nil || busy)
            Button("Restart the board") { confirmReboot = true }
                .disabled(!store.isConnected || busy)
        } header: {
            Text("Recovery")
        } footer: {
            Text("If an update misbehaves, roll back here. If the board won't start at all, flash it over USB.")
        }
    }

    // MARK: actions

    private func check() async {
        checking = true
        defer { checking = false }
        do {
            let o = try await FirmwareSource.offer(for: store.stats)
            release = o.release
            layoutStep = o.step
            testBuild = o.test
        } catch {
            release = nil
            show(error)
        }
    }

    private func download(_ release: GitHubRelease) async {
        downloading = true
        defer { downloading = false }
        do {
            image = try await FirmwareSource.download(release, slot: store.stats?.slotBytes ?? FirmwareSource.slotSize)
            status = nil
        } catch {
            show(error)
        }
    }

    private func run(_ action: Action) {
        guard !store.adminPassword.isEmpty else {
            pendingAction = action
            passwordEntry = ""
            askPassword = true
            return
        }
        pendingAction = nil
        guard let client = store.client else { return }
        let password = store.adminPassword
        status = nil
        failed = false
        Task {
            do {
                switch action {
                case .install:
                    guard let image else { return }
                    progress = 0
                    store.paused = true
                    defer {
                        store.paused = false
                        progress = nil
                    }
                    let reply = try await client.uploadFirmware(image.data, password: password) { p in
                        Task { @MainActor in progress = p }
                    }
                    status = reply.isEmpty ? "Update sent. The board is restarting." : reply
                    self.image = nil
                    await waitForRestart()
                case .rollback:
                    status = try await client.post("/rollback", password: password)
                    await waitForRestart()
                case .reboot:
                    status = try await client.post("/api/reboot", password: password)
                    await waitForRestart()
                }
            } catch {
                if case BoardError.unauthorized = error {
                    store.adminPassword = ""
                    pendingAction = action
                    passwordEntry = ""
                    askPassword = true
                }
                show(error)
            }
        }
    }

    /// The board restarts after update/rollback/reboot: reconnect and show the version it came back with.
    private func waitForRestart() async {
        try? await Task.sleep(for: .seconds(3))
        store.reconnect()
        // the layout step restarts up to three times
        for _ in 0..<45 {
            try? await Task.sleep(for: .seconds(1))
            if let s = store.stats {
                if let note = s.layoutNote {
                    status = "Board is back, running \(s.version). The flash layout was not changed: \(note)."
                    failed = true
                } else {
                    status = "Board is back, running \(s.version)" + (s.layout == "big" ? " with the large flash layout." : ".")
                }
                await check()
                return
            }
        }
        status = "The board hasn't come back yet. It may have rejoined a different Wi-Fi."
        failed = true
    }

    private func show(_ error: Error) {
        status = error.localizedDescription
        failed = true
    }
}
