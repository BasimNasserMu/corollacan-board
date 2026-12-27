import SwiftUI

@main
struct CorollaCANApp: App {
    @State private var store = BoardStore()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            TabView {
                DashboardView()
                    .tabItem { Label("Dashboard", systemImage: "gauge.with.dots.needle.67percent") }
                FirmwareView()
                    .tabItem { Label("Firmware", systemImage: "arrow.down.circle") }
                SettingsView()
                    .tabItem { Label("Settings", systemImage: "gearshape") }
            }
            .environment(store)
            .preferredColorScheme(.dark)
            .tint(.orange)
            .onAppear { store.start() }
            .onChange(of: scenePhase) { _, phase in
                if phase == .active { store.start() } else if phase == .background { store.stop() }
            }
        }
    }
}

/// The connection pill shown at the top of every tab.
struct LinkBadge: View {
    @Environment(BoardStore.self) private var store

    var body: some View {
        HStack(spacing: 6) {
            Circle().fill(color).frame(width: 8, height: 8)
            Text(text).font(.footnote.weight(.medium)).lineLimit(1)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(.thinMaterial, in: Capsule())
    }

    private var color: Color {
        switch store.link {
        case .connected: return .green
        case .searching: return .yellow
        case .offline: return .red
        }
    }

    private var text: String {
        switch store.link {
        case let .connected(host): return host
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
