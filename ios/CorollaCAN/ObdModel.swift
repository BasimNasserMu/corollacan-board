import Foundation
import Network
import Observation

/// GET /api/obd (firmware 1.7+): the board's Bluetooth OBD bridge.
struct ObdStatus: Decodable, Equatable {
    struct Found: Decodable, Equatable, Identifiable {
        let mac: String
        let name: String
        let rssi: Int?
        var id: String { mac }
    }

    let on: Bool
    let state: String
    let port: Int?
    let client: Bool?
    let tx: Int?
    let rxBytes: Int?
    let blocked: Int?
    let mac: String
    let name: String
    let pin: String?
    let error: String?
    let scanAgeS: Int?
    let found: [Found]

    var stateText: String {
        switch state {
        case "off": return "Off"
        case "starting": return "Starting Bluetooth…"
        case "no_adapter": return "No adapter chosen"
        case "connecting": return "Connecting to adapter…"
        case "connected": return "Adapter connected"
        case "scanning": return "Looking for adapters…"
        default: return state
        }
    }
}

/// ELM327 command checks, the same list the board uses to refuse writes while moving.
enum ObdCommand {
    /// OBD/UDS services that change something in an ECU: clear codes, resets, sessions, writes,
    /// routines, downloads. Reads pass.
    static let writeServices: [UInt8: String] = [
        0x04: "clears trouble codes and readiness monitors",
        0x08: "runs an on-board test or control",
        0x10: "changes the ECU's diagnostic session",
        0x11: "resets the ECU",
        0x14: "clears trouble codes",
        0x27: "unlocks ECU security access",
        0x28: "turns ECU communication on or off",
        0x2E: "writes data into the ECU",
        0x2F: "drives an output (actuator test)",
        0x31: "starts an ECU routine",
        0x34: "starts a download to the ECU",
        0x35: "starts an upload from the ECU",
        0x36: "transfers data to the ECU",
        0x37: "ends a data transfer",
        0x3B: "writes data into the ECU",
        0x3D: "writes ECU memory",
        0x85: "turns trouble-code logging on or off",
    ]

    /// Why a command needs a confirm, or nil for a plain read.
    static func warning(_ line: String) -> String? {
        let t = line.uppercased().filter { $0 != " " }
        if t.hasPrefix("ATPP"), t != "ATPPS" { return "This changes the adapter's stored settings." }
        guard t.count >= 2, t.allSatisfy(\.isHexDigit), let sid = UInt8(t.prefix(2), radix: 16) else { return nil }
        return writeServices[sid].map { "Service \(String(format: "%02X", sid)) \($0)." }
    }
}

/// The terminal: one TCP connection to the board's OBD bridge port (35000), ELM327 style:
/// a command ends in CR, the reply ends with the ">" prompt.
@MainActor
@Observable
final class ObdModel {
    struct Entry: Identifiable, Equatable {
        let id = UUID()
        let time: Date
        let command: String
        var reply: String
        var done: Bool
    }

    enum Link: Equatable {
        case idle
        case connecting
        case ready
        case failed(String)
    }

    private(set) var status: ObdStatus?
    private(set) var statusError: String?
    private(set) var link: Link = .idle
    private(set) var entries: [Entry] = []
    var busy: Bool { entries.last.map { !$0.done } ?? false }

    @ObservationIgnored private var connection: NWConnection?
    @ObservationIgnored private var host: String?
    @ObservationIgnored private var queue: [String] = []
    @ObservationIgnored private var timeout: Task<Void, Never>?

    // MARK: status over HTTP

    func refresh(_ client: BoardClient?) async {
        guard let client else { status = nil; return }
        do {
            status = try await client.get("/api/obd", as: ObdStatus.self, timeout: 4)
            statusError = nil
        } catch BoardError.http(404, _) {
            status = nil
            statusError = "This firmware has no OBD bridge. Update the board to 1.7 or newer."
        } catch {
            statusError = error.localizedDescription
        }
    }

    func post(_ client: BoardClient?, _ form: [String: String], password: String) async throws {
        guard let client else { return }
        _ = try await client.post("/api/obd", form: form, password: password, timeout: 6)
        await refresh(client)
    }

    // MARK: terminal

    func connect(host: String) {
        if self.host == host, connection != nil { return }
        disconnect()
        self.host = host
        link = .connecting
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.connectionTimeout = 5
        let c = NWConnection(host: NWEndpoint.Host(host), port: 35000, using: NWParameters(tls: nil, tcp: tcp))
        connection = c
        c.stateUpdateHandler = { [weak self] state in
            Task { @MainActor in self?.changed(state, c) }
        }
        c.start(queue: .main)
        receive(c)
    }

    func disconnect() {
        connection?.cancel()
        connection = nil
        host = nil
        queue.removeAll()
        timeout?.cancel()
        if busy { finishLast(note: "(disconnected)") }
        link = .idle
    }

    func clear() {
        entries.removeAll { $0.done }
    }

    /// Queue commands; each waits for the ">" prompt of the one before.
    func send(_ lines: [String]) {
        queue += lines.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        pump()
    }

    private func changed(_ state: NWConnection.State, _ c: NWConnection) {
        guard c === connection else { return }
        switch state {
        case .ready:
            link = .ready
            pump()
        case let .failed(e):
            link = .failed(e.localizedDescription)
            connection = nil
            if busy { finishLast(note: "(connection lost)") }
        case let .waiting(e):
            link = .failed(e.localizedDescription)
        case .cancelled:
            if connection === c { connection = nil; link = .idle }
        default:
            break
        }
    }

    private func pump() {
        guard link == .ready, !busy, !queue.isEmpty, let c = connection else { return }
        let cmd = queue.removeFirst()
        entries.append(Entry(time: Date(), command: cmd, reply: "", done: false))
        if entries.count > 300 { entries.removeFirst(entries.count - 300) }
        c.send(content: Data((cmd + "\r").utf8), completion: .contentProcessed { _ in })
        timeout?.cancel()
        let id = entries.last?.id
        timeout = Task { [weak self] in
            // ATZ and the first request after power-up (protocol search) can take a few seconds
            try? await Task.sleep(for: .seconds(12))
            guard let self, !Task.isCancelled, self.entries.last?.id == id, self.busy else { return }
            self.finishLast(note: "(no prompt after 12 s)")
            self.pump()
        }
    }

    private func receive(_ c: NWConnection) {
        c.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { [weak self] data, _, done, error in
            Task { @MainActor in
                guard let self, c === self.connection else { return }
                if let data, !data.isEmpty { self.consume(String(decoding: data, as: UTF8.self)) }
                if done || error != nil {
                    self.link = .failed(error?.localizedDescription ?? "The board closed the connection.")
                    self.connection = nil
                    if self.busy { self.finishLast(note: "(connection lost)") }
                    return
                }
                self.receive(c)
            }
        }
    }

    private func consume(_ text: String) {
        for ch in text {
            if ch == ">" {
                if busy {
                    finishLast(note: nil)
                    timeout?.cancel()
                    pump()
                }
                continue
            }
            guard busy, var last = entries.popLast() else { continue }
            last.reply.append(ch == "\r" ? "\n" : ch)
            entries.append(last)
        }
    }

    private func finishLast(note: String?) {
        guard var last = entries.popLast() else { return }
        var r = last.reply.replacingOccurrences(of: "\n\n", with: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        // with echo on (ELM default) the reply starts with the command itself
        if r.hasPrefix(last.command) { r = String(r.dropFirst(last.command.count)).trimmingCharacters(in: .whitespacesAndNewlines) }
        if let note { r += r.isEmpty ? note : "\n" + note }
        last.reply = r
        last.done = true
        entries.append(last)
    }
}
