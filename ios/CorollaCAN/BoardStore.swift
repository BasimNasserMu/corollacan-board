import Foundation
import Observation

/// Finds the board, polls it, and holds what the screens show.
@MainActor
@Observable
final class BoardStore {
    enum Link: Equatable {
        case searching
        case connected(String)
        case offline
    }

    private(set) var link: Link = .searching
    private(set) var stats: BoardStats?
    private(set) var car: CarState?
    private(set) var lastSeen: Date?

    /// Extra address to try first (an IP or host name), from Settings.
    var manualHost: String = UserDefaults.standard.string(forKey: "manualHost") ?? "" {
        didSet {
            UserDefaults.standard.set(manualHost, forKey: "manualHost")
            reconnect()
        }
    }

    var adminPassword: String = Keychain.adminPassword() ?? "" {
        didSet {
            Keychain.setAdminPassword(adminPassword)
            if adminPassword != oldValue { passwordCheck = .unknown }
        }
    }

    /// Whether the saved admin password works on the board (checked with GET /api/config).
    enum PasswordCheck: Equatable {
        case unknown
        case checking
        case ok
        case wrong
        case failed(String)
    }

    private(set) var passwordCheck: PasswordCheck = .unknown
    /// The board's settings, loaded with the admin password (nil until it worked).
    private(set) var config: BoardConfig?

    /// Loads /api/config with the saved password; that is also the password test.
    func loadConfig() async {
        guard let client else {
            config = nil
            passwordCheck = .unknown
            return
        }
        guard !adminPassword.isEmpty else {
            config = nil
            passwordCheck = .unknown
            return
        }
        passwordCheck = .checking
        do {
            config = try await client.get("/api/config", as: BoardConfig.self, password: adminPassword)
            passwordCheck = .ok
        } catch BoardError.unauthorized {
            config = nil
            passwordCheck = .wrong
        } catch {
            config = nil
            passwordCheck = .failed(error.localizedDescription)
        }
    }

    /// Pauses polling (e.g. while firmware uploads, so the board only does one thing).
    var paused = false

    private(set) var client: BoardClient?
    private var loop: Task<Void, Never>?
    private var failures = 0
    private var tick = 0

    var isConnected: Bool { client != nil }

    /// Addresses tried in order: manual, mDNS name, the board's own hotspot, last good one.
    private var candidates: [String] {
        var list: [String] = []
        let manual = manualHost.trimmingCharacters(in: .whitespaces)
        if !manual.isEmpty { list.append(manual) }
        if let last = UserDefaults.standard.string(forKey: "lastHost") { list.append(last) }
        // the board's address on its Wi-Fi network: the way in when its own hotspot is off
        if let sta = UserDefaults.standard.string(forKey: "lastStaIp") { list.append(sta) }
        list += ["corollacan.local", "192.168.4.1"]
        var seen = Set<String>()
        return list.filter { seen.insert($0).inserted }
    }

    /// iPhone Personal Hotspot hands out 172.20.10.2-14; the board joins it as a client.
    private let hotspotRange = (2...14).map { "172.20.10.\($0)" }

    func start() {
        guard loop == nil else { return }
        loop = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                await self.step()
                let wait: Duration = self.client == nil ? .seconds(2) : .milliseconds(500)
                try? await Task.sleep(for: wait)
            }
        }
    }

    func stop() {
        loop?.cancel()
        loop = nil
    }

    func reconnect() {
        client = nil
        stats = nil
        car = nil
        config = nil
        failures = 0
        link = .searching
    }

    /// Talk to the board at this address from now on (e.g. its Wi-Fi IP before the hotspot turns off).
    func use(host: String) {
        client = BoardClient(host: host)
        failures = 0
        link = .connected(host)
        UserDefaults.standard.set(host, forKey: "lastHost")
    }

    private func remember(_ s: BoardStats) {
        if let ip = s.wifiClient?.ip, s.wifiClient?.connected == true {
            UserDefaults.standard.set(ip, forKey: "lastStaIp")
        }
    }

    /// Refresh stats right now (after a settings change).
    func refreshStats() async {
        guard let client else { return }
        if let s = try? await client.get("/api/stats", as: BoardStats.self) {
            stats = s
            remember(s)
        }
    }

    private func step() async {
        if paused { return }
        guard let client else {
            await discover()
            return
        }
        do {
            car = try await client.get("/api/state", as: CarState.self, timeout: 3)
            tick += 1
            if stats == nil || tick % 4 == 0 {
                let s = try await client.get("/api/stats", as: BoardStats.self, timeout: 3)
                stats = s
                remember(s)
            }
            failures = 0
            lastSeen = Date()
        } catch {
            failures += 1
            if failures >= 3 {
                self.client = nil
                link = .offline
                car = nil
            }
        }
    }

    private func discover() async {
        var found = await firstAnswering(candidates, timeout: 2.5)
        if found == nil { found = await firstAnswering(hotspotRange, timeout: 1.5) }
        if let found {
            client = BoardClient(host: found.0)
            stats = found.1
            remember(found.1)
            failures = 0
            lastSeen = Date()
            link = .connected(found.0)
            UserDefaults.standard.set(found.0, forKey: "lastHost")
        } else {
            link = .offline
        }
    }

    /// Asks all hosts at once; the first one that answers /api/stats wins (list order breaks ties).
    private func firstAnswering(_ hosts: [String], timeout: TimeInterval) async -> (String, BoardStats)? {
        await withTaskGroup(of: (Int, String, BoardStats)?.self) { group in
            for (i, host) in hosts.enumerated() {
                group.addTask {
                    guard let s = try? await BoardClient(host: host).get("/api/stats", as: BoardStats.self, timeout: timeout) else { return nil }
                    return (i, host, s)
                }
            }
            var best: (Int, String, BoardStats)?
            for await r in group {
                guard let r else { continue }
                if best == nil || r.0 < best!.0 { best = r }
                if r.0 == 0 { group.cancelAll() }
            }
            return best.map { ($0.1, $0.2) }
        }
    }
}
