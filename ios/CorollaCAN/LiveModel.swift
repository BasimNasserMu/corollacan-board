import Foundation
import Observation

/// The Live tab's filter. Only changes what is shown; recording always keeps every frame.
struct CanFilter: Equatable {
    enum Mode: String, CaseIterable { case include = "Only these", exclude = "Hide these" }

    /// "0B4, 2C1, 600-6FF" (hex). Empty = every ID.
    var idText = ""
    var mode: Mode = .include
    /// sniffer: hide IDs whose data hasn't changed for `changingWindow` seconds
    var onlyChanging = false
    var changingWindow: Double = 5
    /// "?? ?? 40": hex bytes, ?? or xx = any; shorter patterns match the first bytes only
    var dataText = ""
    /// IDs hidden with "Mute" (frame keys)
    var muted: Set<UInt32> = []

    var isActive: Bool {
        !idText.trimmingCharacters(in: .whitespaces).isEmpty || onlyChanging
            || !dataText.trimmingCharacters(in: .whitespaces).isEmpty || !muted.isEmpty
    }

    /// nil = the text doesn't parse
    var idRanges: [ClosedRange<UInt32>]? { CanFilter.parseIds(idText) }
    var dataPattern: [UInt8?]? { CanFilter.parseData(dataText) }

    static func parseIds(_ text: String) -> [ClosedRange<UInt32>]? {
        var out: [ClosedRange<UInt32>] = []
        for part in text.split(whereSeparator: { $0 == "," || $0 == " " || $0 == ";" }) {
            let s = part.replacingOccurrences(of: "0x", with: "").replacingOccurrences(of: "0X", with: "")
            let ends = s.split(separator: "-", maxSplits: 1).map(String.init)
            guard let a = UInt32(ends[0], radix: 16) else { return nil }
            if ends.count == 2 {
                guard let b = UInt32(ends[1], radix: 16), b >= a else { return nil }
                out.append(a...b)
            } else {
                out.append(a...a)
            }
        }
        return out
    }

    static func parseData(_ text: String) -> [UInt8?]? {
        var out: [UInt8?] = []
        for tok in text.split(whereSeparator: { $0 == " " || $0 == "," }) {
            let t = tok.lowercased()
            if t == "??" || t == "xx" || t == "*" || t == "?" { out.append(nil); continue }
            guard t.count <= 2, let v = UInt8(t, radix: 16) else { return nil }
            out.append(v)
        }
        return out.count <= 8 ? out : nil
    }
}

/// Compiled once per refresh so matching thousands of frames stays cheap.
struct CompiledFilter {
    let ranges: [ClosedRange<UInt32>]
    let exclude: Bool
    let pattern: [UInt8?]
    let muted: Set<UInt32>
    let onlyChanging: Bool
    let window: Double

    init(_ f: CanFilter) {
        ranges = f.idRanges ?? []
        exclude = f.mode == .exclude
        pattern = f.dataPattern ?? []
        muted = f.muted
        onlyChanging = f.onlyChanging
        window = f.changingWindow
    }

    func idPasses(_ id: UInt32, key: UInt32) -> Bool {
        if muted.contains(key) { return false }
        if ranges.isEmpty { return true }
        let hit = ranges.contains { $0.contains(id) }
        return exclude ? !hit : hit
    }

    func dataPasses(_ data: [UInt8]) -> Bool {
        for (i, p) in pattern.enumerated() {
            guard let p else { continue }
            if i >= data.count || data[i] != p { return false }
        }
        return true
    }
}

/// IDs the board's dashboard already decodes (see firmware SLOTS and tools/car_live.py).
enum CanLabels {
    static let known: [UInt32: String] = [
        0x025: "Steering", 0x0B4: "Speed", 0x1C4: "RPM", 0x1D0: "Gear P/R/N/D", 0x226: "Brake",
        0x2C1: "Gas pedal", 0x2D8: "Light switch", 0x2F3: "Wiper stalk", 0x2F9: "Wiper motor",
        0x361: "Cruise", 0x380: "A/C, blower", 0x3B0: "Outside temp, A/C", 0x3B7: "TRAC / VSC off",
        0x3BB: "Coolant", 0x3BC: "Gear M / step", 0x3C3: "Rear demist", 0x610: "Seatbelts",
        0x611: "Odometer", 0x614: "Indicators", 0x620: "Doors, trunk, handbrake", 0x621: "Lock buttons",
        0x622: "Lamps", 0x63B: "Ignition timer",
    ]

    static func label(_ id: UInt32, ext: Bool) -> String? { ext ? nil : known[id] }
}

@MainActor
@Observable
final class LiveModel {
    enum Sort: String, CaseIterable { case id = "ID", rate = "Rate", recent = "Changed" }

    struct Row: Identifiable, Equatable {
        let id: UInt32  // key
        let canId: UInt32
        let ext: Bool
        let idText: String
        let label: String?
        let hz: Double
        let count: Int
        let bytes: [UInt8]
        /// per byte: 0...1, how recently it changed (1 = just now, fades over 2 s)
        let heat: [Double]
        let stale: Bool
    }

    struct LogRow: Identifiable, Equatable {
        let id: Int
        let time: Double
        let key: UInt32
        let idText: String
        let label: String?
        let rtr: Bool
        let bytes: [UInt8]
    }

    let engine = CanEngine()
    var filter = CanFilter()
    var sort: Sort = .id
    /// freezes the display; the stream (and any recording) keeps running
    var paused = false
    /// the Log view is on screen (only then is the frame log copied and filtered)
    var showingLog = false

    private(set) var status: CanEngine.Status = .idle
    private(set) var rows: [Row] = []
    private(set) var logRows: [LogRow] = []
    private(set) var fps: Double = 0
    private(set) var total = 0
    private(set) var idCount = 0
    private(set) var hiddenIds = 0
    private(set) var recordingURL: URL?
    private(set) var recordedFrames = 0

    static let logShown = 500

    private var ticker: Task<Void, Never>?
    private var host: String?
    private var visible = false

    /// set at once on tap; `recordingURL` follows when the engine has opened the file
    private(set) var isRecording = false

    /// The tab is on screen (or not). The stream runs while visible or while recording.
    func setVisible(_ v: Bool, host: String?) {
        visible = v
        update(host: host)
    }

    func update(host: String?) {
        self.host = host
        if let host, visible || isRecording {
            engine.start(host: host)
            startTicker()
        } else if !isRecording {
            engine.stop()
            stopTicker()
        }
    }

    func toggleRecording() {
        isRecording.toggle()
        if isRecording { engine.startRecording() } else { engine.stopRecording() }
        update(host: host)
    }

    func clear() {
        engine.clear()
        refresh()
    }

    func mute(_ key: UInt32) { filter.muted.insert(key) }

    func only(_ id: UInt32, ext: Bool) {
        filter.muted.removeAll()
        filter.mode = .include
        filter.idText = CanFrame.idText(id, ext: ext)
    }

    private func startTicker() {
        guard ticker == nil else { return }
        ticker = Task { [weak self] in
            while !Task.isCancelled {
                self?.refresh()
                try? await Task.sleep(for: .milliseconds(100))
            }
        }
    }

    private func stopTicker() {
        ticker?.cancel()
        ticker = nil
        status = .idle
    }

    func refresh() {
        let snap = engine.snapshot(withLog: showingLog && !paused)
        status = snap.status
        fps = snap.fps
        total = snap.total
        idCount = snap.stats.count
        recordingURL = snap.recording
        recordedFrames = snap.recordedFrames
        guard !paused else { return }

        let now = Date().timeIntervalSince1970
        let f = CompiledFilter(filter)
        var shown: [Row] = []
        shown.reserveCapacity(snap.stats.count)
        for s in snap.stats {
            guard f.idPasses(s.id, key: s.key), f.dataPasses(s.data) else { continue }
            if f.onlyChanging, s.lastChange == 0 || now - s.lastChange > f.window { continue }
            let heat = (0..<s.data.count).map { b -> Double in
                let t = s.byteChanged[b]
                return t == 0 ? 0 : max(0, 1 - (now - t) / 2)
            }
            shown.append(Row(id: s.key, canId: s.id, ext: s.ext, idText: CanFrame.idText(s.id, ext: s.ext),
                             label: CanLabels.label(s.id, ext: s.ext), hz: s.hz, count: s.count,
                             bytes: s.data, heat: heat, stale: now - s.lastSeen > 2))
        }
        hiddenIds = snap.stats.count - shown.count
        switch sort {
        case .id: shown.sort { ($0.ext ? 1 : 0, $0.canId) < ($1.ext ? 1 : 0, $1.canId) }
        case .rate: shown.sort { $0.hz > $1.hz }
        case .recent: shown.sort { ($0.heat.max() ?? 0) > ($1.heat.max() ?? 0) }
        }
        rows = shown

        // log: newest first, up to logShown matches
        var out: [LogRow] = []
        out.reserveCapacity(LiveModel.logShown)
        let base = snap.total - snap.log.count
        guard showingLog else {
            logRows = []
            return
        }
        var i = snap.log.count - 1
        while i >= 0, out.count < LiveModel.logShown {
            let fr = snap.log[i]
            if f.idPasses(fr.id, key: fr.key), f.dataPasses(fr.data) {
                out.append(LogRow(id: base + i, time: fr.time, key: fr.key, idText: fr.idText,
                                  label: CanLabels.label(fr.id, ext: fr.ext), rtr: fr.rtr, bytes: fr.data))
            }
            i -= 1
        }
        logRows = out
    }
}
