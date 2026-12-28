import SwiftUI

@main
struct CorollaCANApp: App {
    @State private var store = BoardStore()
    @State private var updater = AppUpdater()
    @State private var live = LiveModel()
    @Environment(\.scenePhase) private var scenePhase

    init() {
        // "On My iPhone > BusTap" in Files; a Firmware folder keeps it from being empty
        // (Files can hide app folders with nothing in them) and is where .bin files go.
        if let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first {
            try? FileManager.default.createDirectory(at: docs.appendingPathComponent("Firmware"), withIntermediateDirectories: true)
            try? FileManager.default.createDirectory(at: docs.appendingPathComponent("Recordings"), withIntermediateDirectories: true)
        }
    }

    var body: some Scene {
        WindowGroup {
            TabView {
                DashboardView()
                    .tabItem { Label("Dashboard", systemImage: "gauge.with.dots.needle.67percent") }
                LiveView()
                    .tabItem { Label("Live", systemImage: "waveform.path.ecg") }
                ObdView()
                    .tabItem { Label("OBD", systemImage: "stethoscope") }
                FirmwareView()
                    .tabItem { Label("Firmware", systemImage: "arrow.down.circle") }
                SettingsView()
                    .tabItem { Label("Settings", systemImage: "gearshape") }
                    .badge(updater.updateAvailable ? 1 : 0)
            }
            .environment(store)
            .environment(updater)
            .environment(live)
            .preferredColorScheme(.dark)
            .tint(.orange)
            .onAppear { store.start() }
            .onChange(of: scenePhase) { _, phase in
                if phase == .active {
                    store.start()
                    Task { await updater.check() }
                } else if phase == .background {
                    store.stop()
                }
            }
        }
    }
}

/// The connection status in the top-right toolbar: one coloured symbol inside the system's own
/// toolbar button (no capsule of our own, iOS already draws one). Tap for the address and Reconnect.
struct LinkBadge: View {
    @Environment(BoardStore.self) private var store

    var body: some View {
        Menu {
            Section(store.linkText) {
                Button("Reconnect", systemImage: "arrow.clockwise") { store.reconnect() }
            }
        } label: {
            Image(systemName: store.linkSymbol)
                .symbolRenderingMode(.monochrome)
                .foregroundStyle(store.linkColor)
                .accessibilityLabel(store.linkText)
        }
        .tint(store.linkColor)
    }
}

/// The same status as a plain line (dot + text), for inside lists.
struct LinkStatusText: View {
    @Environment(BoardStore.self) private var store

    var body: some View {
        HStack(spacing: 6) {
            Circle().fill(store.linkColor).frame(width: 8, height: 8)
            Text(store.linkText).lineLimit(1)
        }
    }
}

extension BoardStore {
    var linkColor: Color {
        switch link {
        case .connected: return .green
        case .searching: return .yellow
        case .offline: return .red
        }
    }

    var linkSymbol: String {
        switch link {
        case .connected: return "antenna.radiowaves.left.and.right"
        case .searching: return "antenna.radiowaves.left.and.right"
        case .offline: return "antenna.radiowaves.left.and.right.slash"
        }
    }

    var linkText: String {
        switch link {
        case let .connected(host): return "Connected · \(host)"
        case .searching: return "Looking for the board…"
        case .offline: return "Board not found"
        }
    }
}

/// Shown when the board can't be reached.
struct NotConnectedView: View {
    @Environment(BoardStore.self) private var store

    var body: some View {
        VStack(spacing: 18) {
            Image(systemName: "antenna.radiowaves.left.and.right.slash")
                .font(.system(size: 44))
                .foregroundStyle(.secondary)
            Text(store.link == .searching ? "Looking for the board…" : "Can't reach the board")
                .font(.title3.weight(.semibold))
            VStack(alignment: .leading, spacing: 10) {
                Label("Join the board's Wi-Fi **CorollaCAN** (password corolla2021), or", systemImage: "wifi")
                Label("turn on Personal Hotspot if the board was set up to join it, or", systemImage: "personalhotspot")
                Label("be on the same Wi-Fi network as the board.", systemImage: "house")
            }
            .font(.callout)
            .foregroundStyle(.secondary)
            if store.link == .searching {
                ProgressView()
            } else {
                Button("Try again") { store.reconnect() }
                    .buttonStyle(.borderedProminent)
            }
        }
        .padding(28)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

func formatUptime(_ s: Int) -> String {
    if s < 60 { return "\(s) s" }
    if s < 3600 { return "\(s / 60) min" }
    if s < 86400 { return "\(s / 3600) h \(s % 3600 / 60) min" }
    return "\(s / 86400) d \(s % 86400 / 3600) h"
}
