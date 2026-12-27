import SwiftUI

struct SettingsView: View {
    @Environment(BoardStore.self) private var store

    @State private var hostField = ""
    @State private var passwordField = ""
    @State private var config: BoardConfig?
    @State private var ssid1 = ""
    @State private var pass1 = ""
    @State private var ssid2 = ""
    @State private var pass2 = ""
    @State private var newAdmin = ""
    @State private var message: String?
    @State private var failed = false
    @State private var working = false
    @State private var ledOn = true

    var body: some View {
        NavigationStack {
            Form {
                connectionSection
                passwordSection
                if store.isConnected {
                    boardSection
                    wifiSection
                    adminSection
                }
                if let message {
                    Section {
                        Label(message, systemImage: failed ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                            .foregroundStyle(failed ? .red : .green)
                    }
                }
                aboutSection
            }
            .navigationTitle("Settings")
            .toolbar { ToolbarItem(placement: .topBarTrailing) { LinkBadge() } }
            .onAppear {
                hostField = store.manualHost
                passwordField = store.adminPassword
                if let led = store.stats?.led { ledOn = led }
            }
            .task(id: store.isConnected) { if store.isConnected { await loadConfig() } }
            .disabled(working)
        }
    }

    // MARK: sections

    private var connectionSection: some View {
        Section {
            LabeledContent("Status") { LinkStatusText() }
            TextField("Address (optional), e.g. 192.168.4.42", text: $hostField)
                .keyboardType(.URL)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .onSubmit { store.manualHost = hostField }
            Button("Reconnect") {
                store.manualHost = hostField
                store.reconnect()
            }
        } header: {
            Text("Connection")
        } footer: {
            Text("The app tries this address first, then corollacan.local, the board's own hotspot (192.168.4.1) and the iPhone hotspot range.")
        }
    }

    private var passwordSection: some View {
        Section {
            SecureField("Admin password", text: $passwordField)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            Button("Save and test") {
                store.adminPassword = passwordField
                Task { await loadConfig(report: true) }
            }
            .disabled(!store.isConnected)
        } header: {
            Text("Admin password")
        } footer: {
            Text("Needed for settings, updates and rollback. The default is corolla2021. Kept in this iPhone's Keychain.")
        }
    }

    private var boardSection: some View {
        Section("Board") {
            Toggle("Status LED", isOn: $ledOn)
                .onChange(of: ledOn) { _, on in
                    guard on != store.stats?.led else { return }
                    Task { await setLed(on) }
                }
            if let s = store.stats {
                LabeledContent("Board address (own hotspot)", value: s.apIp ?? "192.168.4.1")
                if let mac = s.mac { LabeledContent("MAC", value: mac) }
            }
        }
    }

    private var wifiSection: some View {
        Section {
            if config == nil {
                Text(store.adminPassword.isEmpty ? "Enter the admin password above to see the networks." : "Loading…")
                    .foregroundStyle(.secondary)
            } else {
                TextField("Network 1 (phone hotspot)", text: $ssid1)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                SecureField("Password (empty = keep)", text: $pass1)
                TextField("Network 2 (home Wi-Fi, optional)", text: $ssid2)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                SecureField("Password (empty = keep)", text: $pass2)
                Button("Save networks") { Task { await saveNetworks() } }
            }
        } header: {
            Text("Wi-Fi the board joins")
        } footer: {
            Text("The board keeps its own CorollaCAN hotspot and also joins one of these, switching between them every 20 s until one connects. Saving can drop this connection for a moment.")
        }
    }

    private var adminSection: some View {
        Section {
            SecureField("New admin password (8+ characters)", text: $newAdmin)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            Button("Change admin password") { Task { await changeAdmin() } }
                .disabled(newAdmin.count < 8 || config == nil)
            if config?.adminDefault == true {
                Label("The board still uses the default password.", systemImage: "exclamationmark.shield")
                    .foregroundStyle(.yellow)
            }
        } header: {
            Text("Change admin password")
        }
    }

    private var aboutSection: some View {
        Section("About") {
            LabeledContent("App", value: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?")
            Link("Releases on GitHub", destination: FirmwareSource.releasesPage)
            if let client = store.client {
                Link("Board web page", destination: client.url("/"))
            }
        }
    }

    // MARK: actions

    private func loadConfig(report: Bool = false) async {
        guard let client = store.client, !store.adminPassword.isEmpty else { return }
        do {
            let c = try await client.get("/api/config", as: BoardConfig.self, password: store.adminPassword)
            config = c
            ssid1 = c.ssid1
            ssid2 = c.ssid2
            ledOn = c.led
            if report { say("Password OK.") }
        } catch {
            config = nil
            var unauthorized = false
            if case BoardError.unauthorized = error { unauthorized = true }
            if report || unauthorized { say(error) }
        }
    }

    private func setLed(_ on: Bool) async {
        guard let client = store.client else { return }
        do {
            try await client.post("/api/led", form: ["on": on ? "1" : "0"])
            await store.refreshStats()
        } catch {
            say(error)
            ledOn = !on
        }
    }

    private func saveNetworks() async {
        guard let client = store.client else { return }
        working = true
        defer { working = false }
        var form = ["ssid": ssid1, "ssid2": ssid2]
        if !pass1.isEmpty { form["pass"] = pass1 }
        if !pass2.isEmpty { form["pass2"] = pass2 }
        do {
            let reply = try await client.post("/api/config", form: form, password: store.adminPassword)
            say(reply)
            pass1 = ""
            pass2 = ""
        } catch {
            say(error)
        }
    }

    private func changeAdmin() async {
        guard let client = store.client else { return }
        working = true
        defer { working = false }
        do {
            try await client.post("/api/config", form: ["admin": newAdmin], password: store.adminPassword)
            store.adminPassword = newAdmin
            passwordField = newAdmin
            newAdmin = ""
            say("Admin password changed and saved on this iPhone.")
            await loadConfig()
        } catch {
            say(error)
        }
    }

    private func say(_ text: String) {
        message = text
        failed = false
    }

    private func say(_ error: Error) {
        message = error.localizedDescription
        failed = true
    }
}
