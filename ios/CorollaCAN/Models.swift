import Foundation

// JSON from the board. Keys arrive in snake_case and are decoded with .convertFromSnakeCase.
// Everything the CAN bus might not have sent yet is optional (the board sends null).

/// GET /api/stats
struct BoardStats: Decodable, Equatable, Sendable {
    struct WifiClient: Decodable, Equatable, Sendable {
        let connected: Bool
        let ssid: String?
        let ip: String?
        let rssi: Int?
    }

    /// The board's own hotspot: "always" on, "auto" (off while the board is on a Wi-Fi network) or "off" (fw 1.5+).
    struct Hotspot: Decodable, Equatable, Sendable {
        let mode: String
        let on: Bool
        /// Seconds left to confirm auto over Wi-Fi before the board goes back to always on.
        let confirmS: Int?
        /// Whether this /api/stats request reached the board over its Wi-Fi link (not the hotspot).
        let viaSta: Bool?

        var isAuto: Bool { mode == "auto" }
    }

    struct OtherSlot: Decodable, Equatable, Sendable {
        let partition: String
        let built: String
    }

    let fw: String
    let uptimeS: Int
    let bitrate: Int
    let mode: String
    let state: String
    let frames: Int
    let fps: Int
    let rxMissed: Int?
    let rxOverrun: Int?
    let busErrors: Int?
    let slcanOpen: Bool?
    let serialDrops: Int?
    let tcpClients: Int?
    let tcpOpen: Int?
    let tcpDrops: Int?
    let apClients: Int?
    let wifiClient: WifiClient?
    let partition: String?
    let led: Bool?
    let build: String?
    let mac: String?
    let apIp: String?
    let adminDefault: Bool?
    let fwOther: OtherSlot?
    let ap: Hotspot?  // firmware 1.4+
    let layout: String?  // firmware 1.6.1+: "big" (1.9 MB slots), "default", "unknown"
    let layoutNote: String?
    let slotKb: Int?
    let obd: String?  // firmware 1.7+: OBD bridge state

    /// Bytes an update may have: the running slot's size (1.25 MB before 1.6.1 reported it).
    var slotBytes: Int { (slotKb ?? 1280) * 1024 }

    /// "tcan485-lo 1.3" -> "1.3"
    var version: String { fw.split(separator: " ").last.map(String.init) ?? fw }
}

/// GET /api/state (the dashboard data, decoded from the CAN bus)
struct CarState: Decodable, Equatable {
    struct Drive: Decodable, Equatable {
        let speed: Double?
        let rpm: Double?
        let coolant: Double?
        let odometer: Double?
        let igOnS: Double?
        let gas: Double?
        let brake: Bool?
        let brakePressure: Double?
        let steer: Double?
    }

    struct Cruise: Decodable, Equatable {
        let main: Bool?
        let engaged: Bool?
        let setSpeed: Double?
        let buttons: [String]?
    }

    struct Esp: Decodable, Equatable {
        let trcOff: Bool?
        let vscOff: Bool?
    }

    struct Gear: Decodable, Equatable {
        let pos: String?
        let step: Int?
    }

    struct Lights: Decodable, Equatable {
        let `switch`: String?
        let stalk: String?
        let tail: Bool?
        let parking: Bool?
        let low: Bool?
        let high: Bool?
        let fogFront: Bool?
        let fogRear: Bool?
        let turn: String?
        let hazard: Bool?
        let dimmed: Bool?
    }

    struct Wipers: Decodable, Equatable {
        let stalk: String?
        let washer: Bool?
        let motor: Int?
        let pump: Bool?
    }

    struct Doors: Decodable, Equatable {
        let fl: Bool?
        let fr: Bool?
        let rl: Bool?
        let rr: Bool?
        let trunk: Bool?

        var anyOpen: Bool { [fl, fr, rl, rr, trunk].contains { $0 == true } }
    }

    struct Locks: Decodable, Equatable {
        let state: String?
        let source: String?
        let ago: Int?
    }

    struct Belts: Decodable, Equatable {
        let driver: Bool?
        let passenger: Bool?
    }

    struct Climate: Decodable, Equatable {
        let outsideTemp: Int?
        let ac: Bool?
        let blower: Bool?
        let rearDemist: Bool?
    }

    let source: String?
    let drive: Drive?
    let cruise: Cruise?
    let esp: Esp?
    let gear: Gear?
    let handbrake: Bool?
    let lights: Lights?
    let wipers: Wipers?
    let doors: Doors?
    let locks: Locks?
    let belts: Belts?
    let climate: Climate?

    /// "P", "R", "N", "D", or "M3" in manual mode
    var gearLabel: String {
        guard let pos = gear?.pos else { return "–" }
        if pos == "M", let step = gear?.step { return "M\(step)" }
        return pos
    }
}

/// GET /api/config (admin)
struct BoardConfig: Decodable, Equatable {
    let ssid1: String
    let ssid2: String
    let led: Bool
    let hostname: String
    let apSsid: String
    let adminDefault: Bool
    let apMode: String?  // firmware 1.4+
}

/// The board's {"ok": .., "message": ..} replies
struct BoardReply: Decodable {
    let ok: Bool
    let message: String
}

/// A GitHub release, read from the repo's public releases feed (releases.atom). Files are fetched
/// from the fixed github.com/<repo>/releases/download/<tag>/<name> links; CI names them predictably.
/// (The REST API is avoided: it allows 60 anonymous requests per hour per IP, and a mobile network's
/// shared IP often has none left, which shows as HTTP 403.)
struct GitHubRelease: Identifiable, Equatable {
    struct Asset {
        let name: String
        let browserDownloadUrl: URL
    }

    let tagName: String
    let name: String?
    let body: String?
    let publishedAt: Date?
    let htmlUrl: URL

    var id: String { tagName }

    func asset(_ name: String) -> Asset {
        Asset(name: name, browserDownloadUrl: URL(string: "https://github.com/\(FirmwareSource.repo)/releases/download/\(tagName)/\(name)")!)
    }
}

/// Dotted version compare: "1.10" > "1.9".
enum Version {
    static func parts(_ s: String) -> [Int] {
        s.split(separator: ".").map { Int($0.filter(\.isNumber)) ?? 0 }
    }

    static func isNewer(_ a: String, than b: String) -> Bool {
        let x = parts(a), y = parts(b)
        for i in 0..<max(x.count, y.count) {
            let l = i < x.count ? x[i] : 0, r = i < y.count ? y[i] : 0
            if l != r { return l > r }
        }
        return false
    }
}
