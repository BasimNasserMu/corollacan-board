import SwiftUI

/// Live tab: every CAN frame from the board, as a sniffer (one row per ID) or a log.
struct LiveView: View {
    @Environment(BoardStore.self) private var store
    @Environment(LiveModel.self) private var live
    @State private var view: Mode = .sniffer
    @State private var showFilter = false
    @State private var showRecordings = false

    enum Mode: String, CaseIterable { case sniffer = "Sniffer", log = "Log" }

    var body: some View {
        @Bindable var live = live
        NavigationStack {
            Group {
                if store.isConnected {
                    VStack(spacing: 0) {
                        header
                        Picker("View", selection: $view) {
                            ForEach(Mode.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                        }
                        .pickerStyle(.segmented)
                        .padding(.horizontal)
                        .padding(.bottom, 6)
                        switch view {
                        case .sniffer: SnifferList()
                        case .log: LogList()
                        }
                    }
                } else {
                    NotConnectedView()
                }
            }
            .navigationTitle("Live")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItemGroup(placement: .topBarLeading) {
                    Button {
                        live.paused.toggle()
                        if !live.paused { live.refresh() }
                    } label: {
                        Image(systemName: live.paused ? "play.fill" : "pause.fill")
                    }
                    .accessibilityLabel(live.paused ? "Resume display" : "Pause display")
                    Button {
                        live.toggleRecording()
                    } label: {
                        Image(systemName: live.isRecording ? "stop.circle.fill" : "record.circle")
                            .foregroundStyle(.red)
                    }
                    .accessibilityLabel(live.isRecording ? "Stop recording" : "Record")
                    .disabled(!store.isConnected)
                }
                ToolbarItemGroup(placement: .topBarTrailing) {
                    Button { showFilter = true } label: {
                        Image(systemName: live.filter.isActive ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease.circle")
                    }
                    .accessibilityLabel("Filter")
                    Menu {
                        if view == .sniffer {
                            Picker("Sort by", selection: $live.sort) {
                                ForEach(LiveModel.Sort.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                            }
                        }
                        Button("Recordings", systemImage: "folder") { showRecordings = true }
                        Button("Clear", systemImage: "trash", role: .destructive) { live.clear() }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                    }
                    .accessibilityLabel("More")
                }
            }
            .sheet(isPresented: $showFilter) { FilterSheet() }
            .sheet(isPresented: $showRecordings) { RecordingsSheet() }
        }
        .onAppear { live.setVisible(true, host: store.client?.host) }
        .onDisappear { live.setVisible(false, host: store.client?.host) }
        .onChange(of: store.client?.host) { _, host in live.update(host: host) }
        .onChange(of: view, initial: true) { _, v in live.showingLog = v == .log }
    }

    private var header: some View {
        HStack(spacing: 12) {
            statusDot
            Text(statusText).font(.footnote).foregroundStyle(.secondary).lineLimit(1)
            Spacer()
            if live.isRecording {
                Label("\(live.recordedFrames)", systemImage: "record.circle.fill")
                    .font(.footnote.monospacedDigit())
                    .foregroundStyle(.red)
            }
            Text("\(Int(live.fps.rounded())) fps · \(live.idCount) IDs")
                .font(.footnote.monospacedDigit())
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal)
        .padding(.vertical, 8)
    }

    private var statusDot: some View {
        Circle()
            .fill(live.paused ? Color.yellow : live.status == .live ? (live.fps > 0 ? .green : .blue) : .gray)
            .frame(width: 8, height: 8)
    }

    private var statusText: String {
        if live.paused { return "Paused (still receiving)" }
        switch live.status {
        case .idle: return "Not streaming"
        case .connecting: return "Connecting…"
        case .live: return live.fps > 0 ? "Live" : "Connected, no CAN traffic"
        case let .failed(why): return why
        }
    }
}

// MARK: - sniffer

private struct SnifferList: View {
    @Environment(LiveModel.self) private var live

    var body: some View {
        List {
            if live.filter.isActive, live.hiddenIds > 0 {
                Text("\(live.hiddenIds) IDs hidden by the filter")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            ForEach(live.rows) { row in
                SnifferRowView(row: row)
                    .contextMenu {
                        Button("Show only \(row.idText)", systemImage: "scope") { live.only(row.canId, ext: row.ext) }
                        Button("Mute \(row.idText)", systemImage: "speaker.slash") { live.mute(row.id) }
                        // ShareLink's sheet has Copy; no UIKit pasteboard needed
                        ShareLink("Share \(row.idText)", item: "\(row.idText)#\(row.bytes.map { String(format: "%02X", $0) }.joined())")
                    }
            }
            if live.rows.isEmpty {
                Text(live.idCount == 0 ? "Waiting for frames…" : "Nothing matches the filter.")
                    .foregroundStyle(.secondary)
            }
        }
        .listStyle(.plain)
    }
}

private struct SnifferRowView: View {
    let row: LiveModel.Row

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline) {
                Text(row.idText).font(.system(.body, design: .monospaced).weight(.semibold))
                if let label = row.label {
                    Text(label).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer()
                Text(row.stale ? "stopped" : rate)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(row.stale ? .orange : .secondary)
            }
            HStack(spacing: 4) {
                ForEach(Array(row.bytes.enumerated()), id: \.offset) { i, b in
                    Text(String(format: "%02X", b))
                        .font(.system(.callout, design: .monospaced))
                        .padding(.horizontal, 3)
                        .padding(.vertical, 1)
                        .background(Color.orange.opacity(0.75 * row.heat[i]), in: RoundedRectangle(cornerRadius: 4))
                }
                if row.bytes.isEmpty { Text("no data").font(.callout).foregroundStyle(.secondary) }
            }
        }
        .opacity(row.stale ? 0.55 : 1)
        .accessibilityElement(children: .combine)
    }

    private var rate: String {
        row.hz >= 10 ? "\(Int(row.hz.rounded())) Hz" : row.hz > 0 ? String(format: "%.1f Hz", row.hz) : "\(row.count)×"
    }
}

// MARK: - log

private struct LogList: View {
    @Environment(LiveModel.self) private var live

    var body: some View {
        List {
            Text(live.paused ? "Paused. Newest first, last \(LiveModel.logShown) matching frames."
                             : "Newest first. Pause to read; the stream keeps running.")
                .font(.footnote)
                .foregroundStyle(.secondary)
            ForEach(live.logRows) { r in
                HStack(spacing: 8) {
                    Text(Self.time(r.time)).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    Text(r.idText).font(.system(.callout, design: .monospaced).weight(.semibold))
                    Text(r.rtr ? "remote" : r.bytes.map { String(format: "%02X", $0) }.joined(separator: " "))
                        .font(.system(.callout, design: .monospaced))
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                    Spacer(minLength: 0)
                }
                .contextMenu {
                    Button("Show only \(r.idText)", systemImage: "scope") { live.only(r.key & 0x7FFF_FFFF, ext: r.key & 0x8000_0000 != 0) }
                    Button("Mute \(r.idText)", systemImage: "speaker.slash") { live.mute(r.key) }
                }
            }
        }
        .listStyle(.plain)
    }

    private static let formatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss.SSS"
        return f
    }()

    static func time(_ t: Double) -> String { formatter.string(from: Date(timeIntervalSince1970: t)) }
}

// MARK: - filter

private struct FilterSheet: View {
    @Environment(LiveModel.self) private var live
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        @Bindable var live = live
        NavigationStack {
            Form {
                Section {
                    TextField("e.g. 0B4, 2C1, 600-6FF", text: $live.filter.idText)
                        .font(.system(.body, design: .monospaced))
                        .textInputAutocapitalization(.characters)
                        .autocorrectionDisabled()
                    Picker("Mode", selection: $live.filter.mode) {
                        ForEach(CanFilter.Mode.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    if live.filter.idRanges == nil {
                        Text("Use hex IDs and ranges separated by commas.").foregroundStyle(.red)
                    }
                } header: {
                    Text("IDs")
                } footer: {
                    Text("Empty shows every ID.")
                }

                Section {
                    Toggle("Only IDs whose data changes", isOn: $live.filter.onlyChanging)
                    if live.filter.onlyChanging {
                        Stepper("Changed in the last \(Int(live.filter.changingWindow)) s",
                                value: $live.filter.changingWindow, in: 1...60)
                    }
                } footer: {
                    Text("Hides the steady background traffic: press something in the car and only what reacts stays.")
                }

                Section {
                    TextField("e.g. ?? ?? 40", text: $live.filter.dataText)
                        .font(.system(.body, design: .monospaced))
                        .textInputAutocapitalization(.characters)
                        .autocorrectionDisabled()
                    if live.filter.dataPattern == nil {
                        Text("Up to 8 hex bytes; ?? matches any byte.").foregroundStyle(.red)
                    }
                } header: {
                    Text("Data")
                } footer: {
                    Text("Matches from byte 0. ?? or xx = any value.")
                }

                if !live.filter.muted.isEmpty {
                    Section("Muted") {
                        ForEach(Array(live.filter.muted).sorted(), id: \.self) { key in
                            HStack {
                                Text(CanFrame.idText(key & 0x7FFF_FFFF, ext: key & 0x8000_0000 != 0))
                                    .font(.system(.body, design: .monospaced))
                                Spacer()
                                Button("Unmute") { live.filter.muted.remove(key) }
                            }
                        }
                    }
                }

                Section {
                    Button("Reset filter", role: .destructive) { live.filter = CanFilter() }
                        .disabled(!live.filter.isActive && live.filter.mode == .include)
                } footer: {
                    Text("The filter only changes what is shown. Recordings always keep every frame.")
                }
            }
            .navigationTitle("Filter")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
        .presentationDetents([.medium, .large])
    }
}

// MARK: - recordings

private struct RecordingsSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var files: [URL] = []

    var body: some View {
        NavigationStack {
            List {
                if files.isEmpty {
                    Text("No recordings yet. Tap the red record button on the Live tab.")
                        .foregroundStyle(.secondary)
                }
                ForEach(files, id: \.self) { url in
                    HStack {
                        VStack(alignment: .leading) {
                            Text(url.lastPathComponent).font(.system(.callout, design: .monospaced))
                            Text(size(url)).font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        ShareLink(item: url) { Image(systemName: "square.and.arrow.up") }
                            .buttonStyle(.borderless)
                    }
                }
                .onDelete { idx in
                    for i in idx { try? FileManager.default.removeItem(at: files[i]) }
                    load()
                }
            }
            .navigationTitle("Recordings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
            .safeAreaInset(edge: .bottom) {
                Text("candump format (SavvyCAN, python-can, can-utils). Also in Files › On My iPhone › BusTap › Recordings.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .padding()
            }
            .onAppear(perform: load)
        }
    }

    private func load() {
        let dir = CanEngine.recordingsFolder
        let urls = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        files = urls.filter { $0.pathExtension == "log" }.sorted { $0.lastPathComponent > $1.lastPathComponent }
    }

    private func size(_ url: URL) -> String {
        let bytes = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        return ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
    }
}
