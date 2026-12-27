import Foundation
import Network

// Live CAN frames from the board's read-only SLCAN stream (TCP 3333). The board refuses every
// transmit command on this port; the app only ever sends "O" (open) and "C" (close).

struct CanFrame: Sendable, Equatable {
    let id: UInt32
    let ext: Bool
    let rtr: Bool
    let data: [UInt8]
    /// Seconds since 1970, taken when the line arrived on the iPhone (TCP sessions carry no board timestamp).
    let time: Double

    /// One key per ID; extended IDs never collide with standard ones.
    var key: UInt32 { ext ? id | 0x8000_0000 : id }

    var idText: String { CanFrame.idText(id, ext: ext) }

    static func idText(_ id: UInt32, ext: Bool) -> String {
        ext ? String(format: "%08X", id) : String(format: "%03X", id)
    }

    var dataText: String { data.map { String(format: "%02X", $0) }.joined(separator: " ") }

    /// candump -l format: "(1735400000.123456) can0 0B4#0011223344556677"
    var candumpLine: String {
        let payload = rtr ? "R" : data.map { String(format: "%02X", $0) }.joined()
        return String(format: "(%.6f) can0 %@#%@\n", time, idText, payload)
    }

    /// Parses one SLCAN frame line (without the trailing CR): tIIILDD.., TIIIIIIIILDD.., rIIIL, RIIIIIIIIL.
    /// A 4-digit timestamp after the data, if present, is ignored.
    static func parse(_ line: ArraySlice<UInt8>, time: Double) -> CanFrame? {
        guard let kind = line.first else { return nil }
        let ext: Bool, rtr: Bool
        switch kind {
        case UInt8(ascii: "t"): ext = false; rtr = false
        case UInt8(ascii: "T"): ext = true; rtr = false
        case UInt8(ascii: "r"): ext = false; rtr = true
        case UInt8(ascii: "R"): ext = true; rtr = true
        default: return nil
        }
        let idDigits = ext ? 8 : 3
        var i = line.startIndex + 1
        guard line.endIndex - i >= idDigits + 1 else { return nil }
        var id: UInt32 = 0
        for _ in 0..<idDigits {
            guard let v = hex(line[i]) else { return nil }
            id = id << 4 | UInt32(v)
            i += 1
        }
        guard let len = hex(line[i]), len <= 8 else { return nil }
        i += 1
        var data: [UInt8] = []
        if !rtr {
            guard line.endIndex - i >= Int(len) * 2 else { return nil }
            data.reserveCapacity(Int(len))
            for _ in 0..<len {
                guard let hi = hex(line[i]), let lo = hex(line[i + 1]) else { return nil }
                data.append(hi << 4 | lo)
                i += 2
            }
        }
        return CanFrame(id: id, ext: ext, rtr: rtr, data: data, time: time)
    }

    private static func hex(_ c: UInt8) -> UInt8? {
        switch c {
        case 48...57: return c - 48  // 0-9
        case 65...70: return c - 55  // A-F
        case 97...102: return c - 87  // a-f
        default: return nil
        }
    }
}

/// What the sniffer knows about one ID.
struct IdStat: Sendable {
    let key: UInt32
    let id: UInt32
    let ext: Bool
    var count = 0
    var data: [UInt8] = []
    /// when each byte last changed value (0 = never since first seen)
    var byteChanged = [Double](repeating: 0, count: 8)
    var firstSeen: Double = 0
    var lastSeen: Double = 0
    /// last time any byte (or the length) changed; 0 = never changed since first seen
    var lastChange: Double = 0
    /// frames per second, counted over windows of about a second (frames arrive in TCP bursts that
    /// share one timestamp, so gaps between single frames would mislead)
    var hz: Double = 0
    var windowStart: Double = 0
    var windowCount = 0
}

/// Connects to the stream, parses lines, keeps per-ID stats and a recent-frames log, and can record
/// everything to a candump file. Runs on its own queue; the UI reads `snapshot()` ~10 times a second.
final class CanEngine: @unchecked Sendable {
    enum Status: Equatable, Sendable {
        case idle, connecting, live, failed(String)
    }

    struct Snapshot: Sendable {
        var status: Status
        var stats: [IdStat]
        var log: [CanFrame]
        var total: Int
        var fps: Double
        var recording: URL?
        var recordedFrames: Int
    }

    static let port: UInt16 = 3333
    static let logCapacity = 20_000

    private let queue = DispatchQueue(label: "bustap.can", qos: .userInitiated)
    private let lock = NSLock()
    private var connection: NWConnection?
    private var host: String?
    private var wanted = false
    private var buffer: [UInt8] = []

    // guarded by lock
    private var status: Status = .idle
    private var stats: [UInt32: IdStat] = [:]
    private var log: [CanFrame] = []
    private var logStart = 0  // ring: oldest entry index once full
    private var total = 0
    private var fps: Double = 0
    private var fpsCount = 0
    private var fpsSince: Double = 0

    // recording (queue only, except URL/counter read under lock)
    private var recordHandle: FileHandle?
    private var recordURL: URL?
    private var recordBuffer = ""
    private var recordedFrames = 0
    private var lastFlush: Double = 0

    func start(host: String) {
        queue.async {
            if self.wanted, self.host == host, self.connection != nil { return }
            self.wanted = true
            self.host = host
            self.connect()
        }
    }

    func stop() {
        queue.async {
            self.wanted = false
            self.connection?.cancel()
            self.connection = nil
            self.setStatus(.idle)
        }
    }

    func clear() {
        lock.lock()
        stats.removeAll()
        log.removeAll(keepingCapacity: true)
        logStart = 0
        total = 0
        lock.unlock()
    }

    /// `withLog: false` skips copying the 20 000-frame log (the sniffer doesn't need it).
    func snapshot(withLog: Bool) -> Snapshot {
        lock.lock()
        defer { lock.unlock() }
        let ordered = !withLog ? [] : log.count < CanEngine.logCapacity ? log : Array(log[logStart...] + log[..<logStart])
        return Snapshot(status: status, stats: Array(stats.values), log: ordered, total: total, fps: fps,
                        recording: recordURL, recordedFrames: recordedFrames)
    }

    // MARK: recording

    static var recordingsFolder: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Recordings", isDirectory: true)
    }

    func startRecording() {
        queue.async {
            guard self.recordHandle == nil else { return }
            let dir = CanEngine.recordingsFolder
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let f = DateFormatter()
            f.dateFormat = "yyyyMMdd-HHmmss"
            f.locale = Locale(identifier: "en_US_POSIX")
            let url = dir.appendingPathComponent("bustap-\(f.string(from: Date())).log")
            FileManager.default.createFile(atPath: url.path, contents: nil)
            guard let h = try? FileHandle(forWritingTo: url) else { return }
            self.recordHandle = h
            self.recordBuffer = ""
            self.lock.lock()
            self.recordURL = url
            self.recordedFrames = 0
            self.lock.unlock()
        }
    }

    func stopRecording() {
        queue.async {
            self.flushRecording()
            try? self.recordHandle?.close()
            self.recordHandle = nil
            self.lock.lock()
            self.recordURL = nil
            self.lock.unlock()
        }
    }

    private func flushRecording() {
        guard let h = recordHandle, !recordBuffer.isEmpty else { return }
        h.write(Data(recordBuffer.utf8))
        recordBuffer = ""
    }

    // MARK: connection (queue)

    private func setStatus(_ s: Status) {
        lock.lock()
        status = s
        lock.unlock()
    }

    private func connect() {
        guard wanted, let host else { return }
        connection?.cancel()
        buffer.removeAll(keepingCapacity: true)
        setStatus(.connecting)
        let c = NWConnection(host: NWEndpoint.Host(host), port: NWEndpoint.Port(rawValue: CanEngine.port)!, using: .tcp)
        connection = c
        c.stateUpdateHandler = { [weak self, weak c] state in
            guard let self, let c, c === self.connection else { return }
            switch state {
            case .ready:
                // close first in case an old session on this socket left it open, then open
                c.send(content: Data("C\rO\r".utf8), completion: .contentProcessed { _ in })
                self.setStatus(.live)
                self.receive(on: c)
            case let .failed(err):
                self.setStatus(.failed(err.localizedDescription))
                self.retry()
            case let .waiting(err):
                self.setStatus(.failed(err.localizedDescription))
                self.retry()
            default:
                break
            }
        }
        c.start(queue: queue)
    }

    private func retry() {
        connection?.cancel()
        connection = nil
        queue.asyncAfter(deadline: .now() + 2) { [weak self] in
            guard let self, self.wanted, self.connection == nil else { return }
            self.connect()
        }
    }

    private func receive(on c: NWConnection) {
        c.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self, weak c] data, _, done, error in
            guard let self, let c, c === self.connection else { return }
            if let data, !data.isEmpty { self.consume(data) }
            if done || error != nil {
                self.setStatus(.failed(error?.localizedDescription ?? "The board closed the stream."))
                self.retry()
                return
            }
            self.receive(on: c)
        }
    }

    private func consume(_ data: Data) {
        buffer.append(contentsOf: data)
        let now = Date().timeIntervalSince1970
        var start = 0
        var frames: [CanFrame] = []
        for i in 0..<buffer.count where buffer[i] == 0x0D || buffer[i] == 0x0A {
            if i > start, let f = CanFrame.parse(buffer[start..<i], time: now) { frames.append(f) }
            else if i - start == 4, buffer[start..<i].elementsEqual("busy".utf8) {
                setStatus(.failed("The board already has 3 stream clients."))
            }
            start = i + 1
        }
        buffer.removeFirst(start)
        if buffer.count > 4096 { buffer.removeAll() }  // garbage without line ends
        guard !frames.isEmpty else { return }

        if recordHandle != nil {
            for f in frames { recordBuffer += f.candumpLine }
            if now - lastFlush > 0.5 || recordBuffer.utf8.count > 64_000 {
                flushRecording()
                lastFlush = now
            }
        }

        lock.lock()
        for f in frames { ingest(f) }
        if recordHandle != nil { recordedFrames += frames.count }
        fpsCount += frames.count
        if fpsSince == 0 { fpsSince = now }
        if now - fpsSince >= 1 {
            fps = Double(fpsCount) / (now - fpsSince)
            fpsCount = 0
            fpsSince = now
        }
        lock.unlock()
    }

    /// lock held
    private func ingest(_ f: CanFrame) {
        total += 1
        if log.count < CanEngine.logCapacity {
            log.append(f)
        } else {
            log[logStart] = f
            logStart = (logStart + 1) % CanEngine.logCapacity
        }
        var s = stats[f.key] ?? IdStat(key: f.key, id: f.id, ext: f.ext)
        if s.count == 0 {
            s.firstSeen = f.time
            s.windowStart = f.time
            s.data = f.data
        } else {
            if f.data != s.data {
                for b in 0..<8 where (b < f.data.count ? f.data[b] : nil) != (b < s.data.count ? s.data[b] : nil) {
                    s.byteChanged[b] = f.time
                }
                s.lastChange = f.time
                s.data = f.data
            }
        }
        s.count += 1
        s.windowCount += 1
        if f.time - s.windowStart >= 1 {
            s.hz = Double(s.windowCount) / (f.time - s.windowStart)
            s.windowCount = 0
            s.windowStart = f.time
        }
        s.lastSeen = f.time
        stats[f.key] = s
    }
}
