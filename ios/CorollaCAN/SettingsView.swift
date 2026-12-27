import SwiftUI

// Settings: a short main list, one subpage per topic. Every action shows its result right under
// its own button (ActionStatus), not in a shared message at the bottom.

struct SettingsView: View {
    @Environment(BoardStore.self) private var store
    @Environment(AppUpdater.self) private var updater

    var body: some View {
        NavigationStack {
            List {
                if updater.updateAvailable {
                    Section {
                        NavigationLink {
                            AppUpdatePage()
                        } label: {
                            SettingsRow("Update to \(updater.latestVersion ?? "")", "arrow.down.app.fill", .red) {
                                Text("Tap to install").foregroundStyle(.secondary)
                            }
                        }
                    }
                }

                Section {
                    NavigationLink {
                        ConnectionPage()
                    } label: {
                        SettingsRow("Connection", "antenna.radiowaves.left.and.right", .blue) {
                            LinkStatusText().font(.subheadline).foregroundStyle(.secondary)
                        }
                    }
                    NavigationLink {
                        PasswordPage()
                    } label: {
                        SettingsRow("Admin password", "key.fill", .orange) { PasswordCheckText() }
                    }
                }

                Section("Board") {
                    NavigationLink {
                        WifiPage()
                    } label: {
                        SettingsRow("Wi-Fi networks", "wifi", .green) {
                            Text(wifiSummary).foregroundStyle(.secondary)
                        }
                    }
                    .disabled(!store.isConnected)
                    NavigationLink {
                        HotspotPage()
                    } label: {
                        SettingsRow("Board hotspot", "personalhotspot", .teal) {
                            Text(hotspotSummary).foregroundStyle(.secondary)
                        }
                    }
                    .disabled(!store.isConnected)
                    NavigationLink {
                        BoardPage()
                    } label: {
                        SettingsRow("Status LED and info", "cpu", .purple) {
                            Text(store.stats?.led == false ? "LED off" : store.stats?.led == true ? "LED on" : "")
                                .foregroundStyle(.secondary)
                        }
                    }
                    .disabled(!store.isConnected)
                }

                Section("About") {
                    LabeledContent("App version", value: appVersion)
                    NavigationLink {
                        AppUpdatePage()
                    } label: {
                        LabeledContent("App updates", value: updater.updateAvailable ? "\(updater.latestVersion ?? "") available" : "")
                    }
                    if let v = store.stats?.version { LabeledContent("Board firmware", value: v) }
                    Link("Releases on GitHub", destination: FirmwareSource.releasesPage)
                    if let client = store.client {
                        Link("Board web page", destination: client.url("/"))
                    }
                }
            }
            .navigationTitle("Settings")
            .toolbar { ToolbarItem(placement: .topBarTrailing) { LinkBadge() } }
            .task(id: store.isConnected) {
                if store.isConnected, store.config == nil { await store.loadConfig() }
            }
        }
    }

    private var appVersion: String {
        let info = Bundle.main.infoDictionary
        let v = info?["CFBundleShortVersionString"] as? String ?? "?"
        let b = info?["CFBundleVersion"] as? String ?? "?"
        return "\(v) (\(b))"
    }

    private var hotspotSummary: String {
        guard let ap = store.stats?.ap else { return "" }
        switch ap.mode {
        case "auto": return ap.on ? "Auto, on now" : "Auto, off now"
        case "off": return "Off"
        default: return "Always on"
        }
    }

    private var wifiSummary: String {
        guard let c = store.config else { return "" }
        let names = [c.ssid1, c.ssid2].filter { !$0.isEmpty }
        return names.isEmpty ? "None" : names.joined(separator: ", ")
    }
}

/// Icon in a coloured rounded square, title, and a value on the right (like iOS Settings).
private struct SettingsRow<Value: View>: View {
    let title: String
    let icon: String
    let color: Color
    let value: Value

    init(_ title: String, _ icon: String, _ color: Color, @ViewBuilder value: () -> Value) {
        self.title = title
        self.icon = icon
        self.color = color
        self.value = value()
    }

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: icon)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 30, height: 30)
                .background(color, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
            Text(title)
            Spacer(minLength: 8)
            value.lineLimit(1)
        }
    }
}

/// "Works" / "Wrong" / "Not set" for the saved admin password.
private struct PasswordCheckText: View {
    @Environment(BoardStore.self) private var store

    var body: some View {
        switch store.passwordCheck {
        case .checking:
            ProgressView()
        case .ok:
            Label("Works", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
        case .wrong:
            Label("Wrong", systemImage: "xmark.circle.fill").foregroundStyle(.red)
        case .failed:
            Label("Not checked", systemImage: "exclamationmark.circle").foregroundStyle(.yellow)
        case .unknown:
            Text(store.adminPassword.isEmpty ? "Not set" : "Saved").foregroundStyle(.secondary)
        }
    }
}

// MARK: - action feedback

/// What happened to the last tap of a button, shown right below it.
enum ActionState: Equatable {
    case idle
    case working(String)
    case done(String)
    case failed(String)

    var isWorking: Bool {
        if case .working = self { return true }
        return false
    }
}

private struct ActionStatus: View {
    let state: ActionState

    var body: some View {
        switch state {
        case .idle:
            EmptyView()
        case let .working(text):
            HStack(spacing: 8) {
                ProgressView()
                Text(text).foregroundStyle(.secondary)
            }
        case let .done(text):
            Label(text, systemImage: "checkmark.circle.fill").foregroundStyle(.green)
        case let .failed(text):
            Label(text, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.red)
        }
    }
}

// MARK: - Connection

private struct ConnectionPage: View {
    @Environment(BoardStore.self) private var store
    @State private var host = ""

    var body: some View {
        Form {
            Section {
                LabeledContent("Status") { LinkStatusText() }
                if let w = store.stats?.wifiClient, w.connected {
                    LabeledContent("Board's Wi-Fi", value: "\(w.ssid ?? "?"), \(w.rssi.map { "\($0) dBm" } ?? "")")
                    if let ip = w.ip { LabeledContent("Board's IP", value: ip) }
                }
                Button("Reconnect") { store.reconnect() }
            }
            Section {
                TextField("e.g. 192.168.4.42", text: $host)
                    .keyboardType(.URL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .onSubmit { store.manualHost = host }
                Button("Use this address") { store.manualHost = host }
                    .disabled(host == store.manualHost)
                if !store.manualHost.isEmpty {
                    Button("Clear", role: .destructive) {
                        host = ""
                        store.manualHost = ""
                    }
                }
            } header: {
                Text("Address (optional)")
            } footer: {
                Text("Leave empty to find the board on its own: corollacan.local, the board's hotspot CorollaCAN (192.168.4.1), and the iPhone Personal Hotspot range.")
            }
        }
        .navigationTitle("Connection")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { host = store.manualHost }
    }
}

// MARK: - Admin password

private struct PasswordPage: View {
    @Environment(BoardStore.self) private var store
    @State private var password = ""
    @State private var newPassword = ""
    @State private var confirm = ""
    @State private var change: ActionState = .idle

    var body: some View {
        Form {
            Section {
                SecureField("Admin password", text: $password)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .onSubmit { Task { await saveAndTest() } }
                Button("Save and test") { Task { await saveAndTest() } }
                    .disabled(password.isEmpty || !store.isConnected || store.passwordCheck == .checking)
                testResult
            } header: {
                Text("Password the app uses")
            } footer: {
                Text("Needed for Wi-Fi settings, firmware updates, rollback and restart. The default is corolla2021. Kept in this iPhone's Keychain.")
            }

            Section {
                SecureField("New password (8+ characters)", text: $newPassword)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                SecureField("Repeat new password", text: $confirm)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                Button("Change on the board") { Task { await changePassword() } }
                    .disabled(newPassword.count < 8 || newPassword != confirm || store.passwordCheck != .ok || change.isWorking)
                if newPassword.count >= 8, !confirm.isEmpty, newPassword != confirm {
                    Text("The two passwords don't match.").foregroundStyle(.red)
                }
                ActionStatus(state: change)
            } header: {
                Text("Change the board's password")
            } footer: {
                if store.config?.adminDefault == true {
                    Text("The board still uses the default password.").foregroundStyle(.yellow)
                } else if store.passwordCheck != .ok {
                    Text("Save a working password above first.")
                }
            }
        }
        .navigationTitle("Admin password")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { password = store.adminPassword }
    }

    @ViewBuilder private var testResult: some View {
        switch store.passwordCheck {
        case .checking:
            ActionStatus(state: .working("Testing on the board…"))
        case .ok:
            ActionStatus(state: .done("Password works. Saved on this iPhone."))
        case .wrong:
            ActionStatus(state: .failed("Wrong password: the board refused it."))
        case let .failed(why):
            ActionStatus(state: .failed("Couldn't test it: \(why)"))
        case .unknown:
            if !store.isConnected {
                Text("Connect to the board to test the password.").foregroundStyle(.secondary)
            }
        }
    }

    private func saveAndTest() async {
        store.adminPassword = password
        await store.loadConfig()
    }

    private func changePassword() async {
        guard let client = store.client else { return }
        change = .working("Changing…")
        do {
            try await client.post("/api/config", form: ["admin": newPassword], password: store.adminPassword)
            store.adminPassword = newPassword
            password = newPassword
            newPassword = ""
            confirm = ""
            await store.loadConfig()
            change = .done("Changed on the board and saved on this iPhone.")
        } catch {
            change = .failed(error.localizedDescription)
        }
    }
}

// MARK: - Wi-Fi

private struct WifiPage: View {
    @Environment(BoardStore.self) private var store
    @State private var ssid1 = ""
    @State private var pass1 = ""
    @State private var ssid2 = ""
    @State private var pass2 = ""
    @State private var save: ActionState = .idle
    @State private var loaded = false

    var body: some View {
        Form {
            if store.config == nil {
                Section {
                    if store.passwordCheck == .checking {
                        ActionStatus(state: .working("Loading…"))
                    } else {
                        NavigationLink("Enter the admin password first") { PasswordPage() }
                    }
                }
            } else {
                Section {
                    TextField("Name", text: $ssid1)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    SecureField("Password (empty = keep the saved one)", text: $pass1)
                } header: {
                    Text("Network 1: phone hotspot")
                }
                Section {
                    TextField("Name (optional)", text: $ssid2)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    SecureField("Password (empty = keep the saved one)", text: $pass2)
                } header: {
                    Text("Network 2: home Wi-Fi")
                } footer: {
                    Text("The board joins one of these, and switches between them every 20 s until one connects. Its own CorollaCAN hotspot is set under Board hotspot.")
                }
                Section {
                    Button("Save networks") { Task { await saveNetworks() } }
                        .disabled(!changed || save.isWorking)
                    ActionStatus(state: save)
                } footer: {
                    Text("Saving makes the board rejoin Wi-Fi, which can drop this connection for a few seconds.")
                }
            }
        }
        .navigationTitle("Wi-Fi networks")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear(perform: fill)
        .onChange(of: store.config) { _, _ in fill() }
    }

    private var changed: Bool {
        guard let c = store.config else { return false }
        return ssid1 != c.ssid1 || ssid2 != c.ssid2 || !pass1.isEmpty || !pass2.isEmpty
    }

    private func fill() {
        guard !loaded, let c = store.config else { return }
        ssid1 = c.ssid1
        ssid2 = c.ssid2
        loaded = true
    }

    private func saveNetworks() async {
        guard let client = store.client else { return }
        save = .working("Saving…")
        var form = ["ssid": ssid1, "ssid2": ssid2]
        if !pass1.isEmpty { form["pass"] = pass1 }
        if !pass2.isEmpty { form["pass2"] = pass2 }
        do {
            let reply = try await client.post("/api/config", form: form, password: store.adminPassword)
            pass1 = ""
            pass2 = ""
            save = .done(reply)
            loaded = false
            await store.loadConfig()
        } catch {
            save = .failed(error.localizedDescription)
        }
    }
}

// MARK: - Board hotspot

private struct HotspotPage: View {
    @Environment(BoardStore.self) private var store
    /// "always" | "auto" | "off"
    @State private var mode = "always"
    @State private var action: ActionState = .idle
    @State private var confirmOff = false

    var body: some View {
        Form {
            if let ap = store.stats?.ap {
                Section {
                    Picker("Hotspot", selection: $mode) {
                        Text("Always on").tag("always")
                        Text("Auto").tag("auto")
                        Text("Off").tag("off")
                    }
                    .pickerStyle(.segmented)
                    .disabled(store.passwordCheck != .ok || action.isWorking)
                    .onChange(of: mode) { _, m in
                        guard m != store.stats?.ap?.mode, !action.isWorking else { return }
                        if m == "off" { confirmOff = true } else { Task { await apply(m) } }
                    }
                    ActionStatus(state: action)
                    if store.passwordCheck != .ok {
                        NavigationLink("Enter the admin password first") { PasswordPage() }
                    }
                } footer: {
                    Text(footer)
                }

                Section("Now") {
                    LabeledContent("CorollaCAN hotspot", value: ap.on ? "On" : "Off")
                    if let w = store.stats?.wifiClient, w.connected {
                        LabeledContent("Board's Wi-Fi", value: "\(w.ssid ?? "?") (\(w.ip ?? "?"))")
                    } else {
                        LabeledContent("Board's Wi-Fi", value: "Not connected")
                    }
                    LabeledContent("This iPhone reaches it via", value: ap.viaSta == true ? "Wi-Fi network" : "Hotspot")
                    if let left = ap.confirmS {
                        Label("Not confirmed over Wi-Fi: back to Always on in \(left) s.", systemImage: "clock")
                            .foregroundStyle(.orange)
                    }
                }

                Section {
                    if ap.mode != "off" {
                        Label("Auto: the hotspot is on for 60 s after every power-up.", systemImage: "power")
                        Label("Auto: it returns 30 s after the board loses Wi-Fi.", systemImage: "wifi.exclamationmark")
                        Label("Auto: it stays on while a device is connected to it.", systemImage: "iphone")
                    }
                    Label("Hold the board's BOOT button 5 s: back to Always on (LED blinks white 3 times).", systemImage: "hand.tap")
                    Label("Or over the USB cable, send !ap=always.", systemImage: "cable.connector")
                } header: {
                    Text("Getting the hotspot back")
                }
            } else {
                Section {
                    Text("Needs board firmware 1.4 or newer. Update it on the Firmware tab.")
                        .foregroundStyle(.secondary)
                }
            }
        }
        .navigationTitle("Board hotspot")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { mode = store.stats?.ap?.mode ?? "always" }
        .alert("Turn the hotspot off?", isPresented: $confirmOff) {
            Button("Turn off", role: .destructive) { Task { await apply("off") } }
            Button("Cancel", role: .cancel) { mode = store.stats?.ap?.mode ?? "always" }
        } message: {
            Text("It stays off even after power-up or if the board loses Wi-Fi. If the board can't join your Wi-Fi, the only way back in is holding its BOOT button for 5 s (or the USB cable).")
        }
    }

    private var footer: String {
        switch mode {
        case "auto": return "Auto turns the CorollaCAN hotspot off while the board is on one of your Wi-Fi networks, and back on when it isn't."
        case "off": return "Off: no CorollaCAN hotspot at all. The board is reached only over your Wi-Fi."
        default: return "The board always runs its own CorollaCAN hotspot, plus your Wi-Fi if one is set."
        }
    }

    private func apply(_ m: String) async {
        guard let client = store.client else { return }
        let password = store.adminPassword
        let previous = store.stats?.ap?.mode ?? "always"
        if m == "always" {
            action = .working("Turning the hotspot back on…")
            do {
                try await client.post("/api/config", form: ["ap": "always"], password: password)
                await store.refreshStats()
                action = .done("Hotspot always on.")
            } catch {
                action = .failed(error.localizedDescription)
                mode = previous
            }
            return
        }
        guard let w = store.stats?.wifiClient, w.connected, let ip = w.ip else {
            action = .failed("The board isn't on any Wi-Fi network, so the hotspot is its only way in. Add one under Wi-Fi networks first.")
            mode = previous
            return
        }
        let name = m == "off" ? "Off" : "Auto"
        action = .working("Switching to \(name)…")
        do {
            try await client.post("/api/config", form: ["ap": m], password: password)
        } catch {
            action = .failed(error.localizedDescription)
            mode = previous
            return
        }
        do {
            // Prove the board answers over its Wi-Fi link before its hotspot goes away: a
            // logged-in request that arrives there confirms it (else the board undoes it in 2 min).
            action = .working("Checking the board answers over \(w.ssid ?? "Wi-Fi")…")
            try await BoardClient(host: ip).post("/api/ap/confirm", password: password, timeout: 5)
            store.use(host: ip)
            await store.refreshStats()
            action = .done(m == "off"
                ? "Hotspot off. The app now talks to the board over \(w.ssid ?? "Wi-Fi")."
                : "Auto on. The app now talks to the board over \(w.ssid ?? "Wi-Fi"); the hotspot turns off in about 30 s.")
        } catch {
            await store.refreshStats()
            action = .failed("Couldn't reach the board over \(w.ssid ?? "its Wi-Fi") from this iPhone (\(error.localizedDescription)). Join that network on the iPhone, or the board goes back to Always on in 2 min.")
        }
    }
}

// MARK: - Board

private struct BoardPage: View {
    @Environment(BoardStore.self) private var store
    @State private var ledOn = true
    @State private var led: ActionState = .idle

    var body: some View {
        Form {
            Section {
                Toggle("Status LED", isOn: $ledOn)
                    .onChange(of: ledOn) { _, on in
                        guard on != store.stats?.led else { return }
                        Task { await setLed(on) }
                    }
                ActionStatus(state: led)
            } footer: {
                Text("Blue: no CAN traffic. Green: frames arriving. Red: CAN not running. Off stays dark, including at power-on.")
            }
            if let s = store.stats {
                Section("Board") {
                    LabeledContent("Firmware", value: s.version)
                    LabeledContent("CAN", value: "\(s.state), \(s.bitrate / 1000)k \(s.mode)")
                    LabeledContent("Uptime", value: formatUptime(s.uptimeS))
                    LabeledContent("Own hotspot", value: s.apIp ?? "192.168.4.1")
                    if let n = s.apClients { LabeledContent("Hotspot clients", value: "\(n)") }
                    if let mac = s.mac { LabeledContent("MAC", value: mac) }
                }
            }
        }
        .navigationTitle("Status LED and info")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { if let on = store.stats?.led { ledOn = on } }
    }

    private func setLed(_ on: Bool) async {
        guard let client = store.client else { return }
        led = .working(on ? "Turning on…" : "Turning off…")
        do {
            try await client.post("/api/led", form: ["on": on ? "1" : "0"])
            await store.refreshStats()
            led = .done(on ? "LED on" : "LED off")
        } catch {
            led = .failed(error.localizedDescription)
            ledOn = !on
        }
    }
}
