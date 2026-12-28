import SwiftUI

/// The OBD tab: the board's Bluetooth bridge to an ELM327 adapter (firmware 1.7+), and a terminal.
struct ObdView: View {
    @Environment(BoardStore.self) private var store
    @State private var obd = ObdModel()
    @State private var working = false
    @State private var message: String?
    @State private var failed = false
    @State private var pinEntry = ""
    @State private var askPassword = false
    @State private var passwordEntry = ""
    @State private var pending: [String: String]?

    var body: some View {
        NavigationStack {
            Form {
                if !store.isConnected {
                    Section { Text("Not connected to the board.").foregroundStyle(.secondary) }
                } else if let err = obd.statusError, obd.status == nil {
                    Section { Label(err, systemImage: "exclamationmark.triangle").foregroundStyle(.orange) }
                } else if let s = obd.status {
                    bridgeSection(s)
                    if s.on { adapterSection(s) }
                    Section {
                        NavigationLink {
                            ObdTerminalView(obd: obd)
                        } label: {
                            Label("Terminal", systemImage: "terminal")
                        }
                        .disabled(!s.on)
                    } footer: {
                        Text("Type ELM327 commands (ATZ, ATRV, 0105, 03…). Other OBD apps that support a Wi-Fi ELM327 can use the bridge too: \(store.client?.host ?? "the board"), port \(s.port ?? 35000).")
                    }
                } else {
                    Section { HStack { ProgressView(); Text("Loading…").foregroundStyle(.secondary) } }
                }
                if let message {
                    Section {
                        Label(message, systemImage: failed ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                            .foregroundStyle(failed ? .red : .green)
                    }
                }
            }
            .navigationTitle("OBD")
            .toolbar { ToolbarItem(placement: .topBarTrailing) { LinkBadge() } }
            .task(id: store.client?.host) {
                while !Task.isCancelled {
                    await obd.refresh(store.client)
                    let fast = obd.status?.state == "scanning" || obd.status?.state == "connecting" || obd.status?.state == "starting"
                    try? await Task.sleep(for: .seconds(fast ? 1 : 3))
                }
            }
            .alert("Admin password", isPresented: $askPassword) {
                SecureField("Password", text: $passwordEntry)
                Button("Cancel", role: .cancel) { pending = nil }
                Button("OK") {
                    store.adminPassword = passwordEntry
                    if let f = pending { send(f) }
                }
            } message: {
                Text("The board's admin password. Saved in this iPhone's Keychain.")
            }
        }
    }

    private func bridgeSection(_ s: ObdStatus) -> some View {
        Section {
            Toggle("OBD bridge", isOn: Binding(get: { s.on }, set: { send(["on": $0 ? "1" : "0"]) }))
                .disabled(working)
            if s.on {
                LabeledContent("State") {
                    HStack(spacing: 6) {
                        if ["starting", "connecting", "scanning"].contains(s.state) { ProgressView() }
                        Text(s.stateText).foregroundStyle(s.state == "connected" ? .green : .secondary)
                    }
                }
                if let e = s.error, s.state != "connected" {
                    Text(e).font(.footnote).foregroundStyle(.orange)
                }
                if let b = s.blocked, b > 0 {
                    LabeledContent("Refused while moving", value: "\(b)")
                }
            }
        } header: {
            Text("Bridge")
        } footer: {
            Text("The board connects to a classic-Bluetooth ELM327 adapter (like the Vgate iCar2) and passes its traffic to this app over Wi-Fi. Only the adapter talks to the car; the board stays listen-only. Commands that clear codes, reset or write are refused while the car moves.")
        }
    }

    private func adapterSection(_ s: ObdStatus) -> some View {
        Section {
            if !s.mac.isEmpty {
                LabeledContent("Adapter", value: s.name.isEmpty ? s.mac : s.name)
                LabeledContent("Address", value: s.mac).font(.footnote)
            }
            Button {
                send(["scan": "1"])
            } label: {
                if s.state == "scanning" {
                    HStack { ProgressView(); Text("Looking for adapters (8 s)…") }
                } else {
                    Label("Find adapters", systemImage: "antenna.radiowaves.left.and.right")
                }
            }
            .disabled(working || s.state == "scanning")
            ForEach(s.found) { d in
                Button {
                    send(["mac": d.mac, "name": d.name])
                } label: {
                    HStack {
                        VStack(alignment: .leading) {
                            Text(d.name.isEmpty ? "(no name)" : d.name)
                            Text(d.mac).font(.caption.monospaced()).foregroundStyle(.secondary)
                        }
                        Spacer()
                        if d.mac == s.mac { Image(systemName: "checkmark").foregroundStyle(.tint) }
                        else if let r = d.rssi, r != 0 { Text("\(r) dBm").font(.caption).foregroundStyle(.secondary) }
                    }
                }
                .foregroundStyle(.primary)
            }
            HStack {
                TextField("PIN", text: $pinEntry, prompt: Text(s.pin ?? "1234"))
                    .keyboardType(.numberPad)
                Button("Save PIN") { send(["pin": pinEntry]); pinEntry = "" }
                    .disabled(pinEntry.isEmpty || working)
            }
            if !s.mac.isEmpty {
                Button("Forget adapter", role: .destructive) { send(["mac": "", "name": ""]) }
            }
        } header: {
            Text("Adapter")
        } footer: {
            Text("Plug the adapter into the OBD port and turn the ignition on, then Find adapters and tap yours (often \"OBDII\", \"V-LINK\" or \"Android-Vlink\"). Most use PIN 1234.")
        }
    }

    private func send(_ form: [String: String]) {
        guard !store.adminPassword.isEmpty else {
            pending = form
            passwordEntry = ""
            askPassword = true
            return
        }
        pending = nil
        working = true
        message = nil
        Task {
            defer { working = false }
            do {
                try await obd.post(store.client, form, password: store.adminPassword)
            } catch {
                if case BoardError.unauthorized = error {
                    store.adminPassword = ""
                    pending = form
                    passwordEntry = ""
                    askPassword = true
                }
                message = error.localizedDescription
                failed = true
            }
        }
    }
}

/// ELM327 terminal over the bridge.
struct ObdTerminalView: View {
    @Environment(BoardStore.self) private var store
    let obd: ObdModel
    @State private var input = ""
    @State private var confirm: (line: String, why: String)?
    @FocusState private var focused: Bool

    private struct Quick: Identifiable {
        let title: String
        let commands: [String]
        var id: String { title }
    }

    private let quick: [Quick] = [
        Quick(title: "Init", commands: ["ATZ", "ATE0", "ATL0", "ATS1", "ATH0", "ATSP0"]),
        Quick(title: "Battery V", commands: ["ATRV"]),
        Quick(title: "Protocol", commands: ["ATDP"]),
        Quick(title: "PIDs", commands: ["0100"]),
        Quick(title: "RPM", commands: ["010C"]),
        Quick(title: "Coolant", commands: ["0105"]),
        Quick(title: "Fuel %", commands: ["012F"]),
        Quick(title: "Codes", commands: ["03"]),
        Quick(title: "Pending", commands: ["07"]),
        Quick(title: "VIN", commands: ["0902"]),
    ]

    var body: some View {
        VStack(spacing: 0) {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 10) {
                        ForEach(obd.entries) { e in
                            VStack(alignment: .leading, spacing: 2) {
                                Text("> " + e.command).foregroundStyle(.orange)
                                if e.done {
                                    Text(e.reply.isEmpty ? "(no reply)" : e.reply)
                                        .foregroundStyle(e.reply.contains("BLOCKED") || e.reply.contains("NO ADAPTER") ? .red : .primary)
                                        .textSelection(.enabled)
                                } else {
                                    HStack { ProgressView().controlSize(.small); Text(e.reply).foregroundStyle(.secondary) }
                                }
                            }
                            .font(.system(.footnote, design: .monospaced))
                            .id(e.id)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding()
                }
                .onChange(of: obd.entries.last) { _, last in
                    if let last { withAnimation { proxy.scrollTo(last.id, anchor: .bottom) } }
                }
            }
            Divider()
            ScrollView(.horizontal, showsIndicators: false) {
                HStack {
                    ForEach(quick) { q in
                        Button(q.title) { obd.send(q.commands) }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                    }
                }
                .padding(.horizontal)
                .padding(.vertical, 6)
            }
            .disabled(obd.link != .ready)
            HStack {
                TextField("Command (e.g. 010D or ATSH 7E0)", text: $input)
                    .font(.body.monospaced())
                    .textInputAutocapitalization(.characters)
                    .autocorrectionDisabled()
                    .focused($focused)
                    .onSubmit(submit)
                    .submitLabel(.send)
                Button(action: submit) { Image(systemName: "paperplane.fill") }
                    .disabled(input.trimmingCharacters(in: .whitespaces).isEmpty || obd.link != .ready)
            }
            .padding()
        }
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Button("Clear", systemImage: "trash") { obd.clear() }
                    Button("Reconnect", systemImage: "arrow.clockwise") {
                        obd.disconnect()
                        if let h = store.client?.host { obd.connect(host: h) }
                    }
                    ShareLink(item: transcript) { Label("Share transcript", systemImage: "square.and.arrow.up") }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
            }
        }
        .onAppear { if let h = store.client?.host { obd.connect(host: h) } }
        .onDisappear { obd.disconnect() }
        .alert("Send this command?", isPresented: Binding(get: { confirm != nil }, set: { if !$0 { confirm = nil } })) {
            Button("Cancel", role: .cancel) { confirm = nil }
            Button("Send", role: .destructive) {
                if let c = confirm { obd.send([c.line]) }
                confirm = nil
                input = ""
            }
        } message: {
            Text("\(confirm?.line ?? ""): \(confirm?.why ?? "") It changes something in the car. The board refuses it while the car moves.")
        }
    }

    private var title: String {
        switch obd.link {
        case .idle: return "Terminal"
        case .connecting: return "Connecting…"
        case .ready: return "Terminal"
        case .failed: return "Not connected"
        }
    }

    private var transcript: String {
        obd.entries.map { "> \($0.command)\n\($0.reply)" }.joined(separator: "\n\n")
    }

    private func submit() {
        let line = input.trimmingCharacters(in: .whitespaces)
        guard !line.isEmpty else { return }
        if let why = ObdCommand.warning(line) {
            confirm = (line, why)
            return
        }
        obd.send([line])
        input = ""
        focused = true
    }
}
