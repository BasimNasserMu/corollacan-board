import Foundation
import Network

/// Dashboard push from firmware 1.6+: one TCP connection to port 3333, "#1\r", then the board
/// sends "#<dashboard JSON>\r" whenever a value changes (at most every 50 ms) and once a second.
/// Older firmware answers "#1" with plain JSON (no "#") or a bell; that is reported as unsupported.
final class StatePush: @unchecked Sendable {
    enum Event {
        case state(CarState)
        /// this firmware has no push; keep polling over HTTP
        case unsupported
    }

    private static let port: UInt16 = 3333
    private let queue = DispatchQueue(label: "bustap.push")
    private let onEvent: @Sendable (Event) -> Void
    private var connection: NWConnection?
    private var host: String?
    private var buffer: [UInt8] = []
    private var gotPush = false
    private var generation = 0

    init(onEvent: @escaping @Sendable (Event) -> Void) {
        self.onEvent = onEvent
    }

    func start(host: String) {
        queue.async {
            if self.host == host, self.connection != nil { return }
            self.host = host
            self.connect()
        }
    }

    func stop() {
        queue.async {
            self.host = nil
            self.drop()
        }
    }

    // MARK: - queue only

    private func drop() {
        generation += 1
        connection?.cancel()
        connection = nil
        buffer.removeAll()
        gotPush = false
    }

    private func connect() {
        drop()
        guard let host else { return }
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.connectionTimeout = 4
        let c = NWConnection(host: NWEndpoint.Host(host), port: NWEndpoint.Port(rawValue: StatePush.port)!,
                             using: NWParameters(tls: nil, tcp: tcp))
        connection = c
        let gen = generation
        c.stateUpdateHandler = { [weak self, weak c] state in
            guard let self, let c, c === self.connection else { return }
            switch state {
            case .ready:
                c.send(content: Data("#1\r".utf8), completion: .contentProcessed { _ in })
                self.receive(on: c)
                // no push line within 3 s: firmware without push (or a stuck board)
                self.queue.asyncAfter(deadline: .now() + 3) {
                    guard gen == self.generation, !self.gotPush else { return }
                    self.unsupported()
                }
            case .failed, .waiting:
                self.retry(gen)
            case .cancelled:
                break
            default:
                break
            }
        }
        c.start(queue: queue)
    }

    private func retry(_ gen: Int) {
        guard gen == generation else { return }
        drop()
        let g = generation
        queue.asyncAfter(deadline: .now() + 2) {
            guard g == self.generation, self.host != nil else { return }
            self.connect()
        }
    }

    private func unsupported() {
        host = nil
        drop()
        onEvent(.unsupported)
    }

    private func receive(on c: NWConnection) {
        let gen = generation
        c.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self, weak c] data, _, done, error in
            guard let self, let c, c === self.connection else { return }
            if let data, !data.isEmpty { self.consume(data) }
            guard gen == self.generation else { return }
            if done || error != nil {
                self.retry(gen)
                return
            }
            self.receive(on: c)
        }
    }

    private func consume(_ data: Data) {
        for b in data {
            if b == 0x0D || b == 0x0A {
                if !buffer.isEmpty { line(buffer) }
                buffer.removeAll(keepingCapacity: true)
            } else if b == 0x07 {
                // bell: "#1" refused
                if !gotPush { unsupported(); return }
            } else {
                buffer.append(b)
                if buffer.count > 16_384 { buffer.removeAll() }
            }
        }
    }

    private func line(_ bytes: [UInt8]) {
        guard let first = bytes.first else { return }
        if first == UInt8(ascii: "{"), !gotPush {
            unsupported()  // old firmware: "#1" read as the one-shot "#"
            return
        }
        guard first == UInt8(ascii: "#"), bytes.count > 1 else {
            if bytes.starts(with: Array("busy".utf8)) { retry(generation) }
            return
        }
        guard let car = try? BoardClient.decoder.decode(CarState.self, from: Data(bytes[1...])) else { return }
        gotPush = true
        onEvent(.state(car))
    }
}
