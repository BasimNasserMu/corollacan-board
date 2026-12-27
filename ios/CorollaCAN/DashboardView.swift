import SwiftUI

struct DashboardView: View {
    @Environment(BoardStore.self) private var store

    var body: some View {
        NavigationStack {
            Group {
                if store.isConnected {
                    ScrollView {
                        VStack(spacing: 14) {
                            if let car = store.car, car.drive?.speed != nil || car.doors != nil {
                                DriveCard(car: car)
                                LazyVGrid(columns: [GridItem(.flexible(), spacing: 14), GridItem(.flexible(), spacing: 14)], spacing: 14) {
                                    DoorsTile(car: car)
                                    LocksTile(car: car)
                                    LightsTile(car: car)
                                    CruiseTile(car: car)
                                    BeltsTile(car: car)
                                    ClimateTile(car: car)
                                }
                            } else {
                                NoCanCard()
                            }
                            if let stats = store.stats { BoardCard(stats: stats) }
                        }
                        .padding()
                    }
                } else {
                    NotConnectedView()
                }
            }
            .navigationTitle("CorollaCAN")
            .toolbar { ToolbarItem(placement: .topBarTrailing) { LinkBadge() } }
        }
    }
}

// MARK: - cards

private struct Card<Content: View>: View {
    var title: String?
    var systemImage: String?
    var tint: Color = .secondary
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let title {
                Label(title, systemImage: systemImage ?? "circle")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(tint)
                    .textCase(.uppercase)
            }
            content
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .background(Color(white: 0.11), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
    }
}

private struct DriveCard: View {
    let car: CarState

    var body: some View {
        Card {
            HStack(alignment: .firstTextBaseline) {
                Text(car.drive?.speed.map { String(format: "%.0f", $0) } ?? "–")
                    .font(.system(size: 84, weight: .heavy, design: .rounded))
                    .monospacedDigit()
                Text("km/h").font(.title3).foregroundStyle(.secondary)
                Spacer()
                Text(car.gearLabel)
                    .font(.system(size: 40, weight: .heavy, design: .rounded))
                    .frame(minWidth: 64, minHeight: 64)
                    .background(Color.orange.opacity(0.9), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .foregroundStyle(.black)
            }
            let rpm = car.drive?.rpm ?? 0
            ProgressView(value: min(rpm, 7000), total: 7000)
                .tint(rpm > 5500 ? .red : .orange)
            HStack {
                Text(car.drive?.rpm.map { "\(Int($0)) rpm" } ?? "– rpm")
                Spacer()
                if let c = car.drive?.coolant { Text("Coolant \(Int(c)) °C") }
                if let odo = car.drive?.odometer { Text("· \(Int(odo).formatted()) km") }
            }
            .font(.footnote)
            .foregroundStyle(.secondary)
            HStack(spacing: 8) {
                if car.drive?.brake == true { Chip("Brake", .red) }
                if car.handbrake == true { Chip("Parking brake", .red) }
                if car.esp?.trcOff == true { Chip("TRC off", .yellow) }
                if car.esp?.vscOff == true { Chip("VSC off", .yellow) }
                if let gas = car.drive?.gas, gas > 0 { Chip("Gas \(Int(gas))%", .green) }
            }
        }
    }
}

private struct Chip: View {
    let text: String
    let color: Color

    init(_ text: String, _ color: Color) {
        self.text = text
        self.color = color
    }

    var body: some View {
        Text(text)
            .font(.caption.weight(.semibold))
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(color.opacity(0.18), in: Capsule())
            .foregroundStyle(color)
    }
}

private struct DoorsTile: View {
    let car: CarState

    var body: some View {
        let d = car.doors
        let open = [("Driver", d?.fl), ("Passenger", d?.fr), ("Rear left", d?.rl), ("Rear right", d?.rr), ("Trunk", d?.trunk)]
            .filter { $0.1 == true }.map(\.0)
        Card(title: "Doors", systemImage: "car.side", tint: open.isEmpty ? .secondary : .red) {
            if d == nil {
                Text("–").font(.title3.weight(.semibold))
            } else if open.isEmpty {
                Text("All closed").font(.title3.weight(.semibold)).foregroundStyle(.green)
            } else {
                Text(open.joined(separator: ", ")).font(.headline).foregroundStyle(.red)
            }
        }
    }
}

private struct LocksTile: View {
    let car: CarState

    var body: some View {
        let state = car.locks?.state
        Card(title: "Locks", systemImage: state == "unlocked" ? "lock.open" : "lock") {
            Text(state?.capitalized ?? "–").font(.title3.weight(.semibold))
                .foregroundStyle(state == "locked" ? .green : state == "unlocked" ? .orange : .primary)
            if let source = car.locks?.source {
                Text(car.locks?.ago.map { "\(source), \(formatUptime($0)) ago" } ?? source)
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}

private struct LightsTile: View {
    let car: CarState

    var body: some View {
        let l = car.lights
        let on = [("Low", l?.low), ("High", l?.high), ("Parking", l?.parking), ("Front fog", l?.fogFront), ("Rear fog", l?.fogRear), ("Hazard", l?.hazard)]
            .filter { $0.1 == true }.map(\.0)
        Card(title: "Lights", systemImage: "lightbulb") {
            Text(on.isEmpty ? (l?.`switch`?.capitalized ?? "–") : on.joined(separator: ", "))
                .font(.headline)
            if let turn = l?.turn, turn != "none" {
                Text("Signal \(turn)").font(.caption).foregroundStyle(.green)
            }
        }
    }
}

private struct CruiseTile: View {
    let car: CarState

    var body: some View {
        let c = car.cruise
        Card(title: "Cruise", systemImage: "speedometer", tint: c?.engaged == true ? .green : .secondary) {
            if c?.main != true {
                Text("Off").font(.title3.weight(.semibold)).foregroundStyle(.secondary)
            } else if c?.engaged == true {
                Text(c?.setSpeed.map { "Set \(Int($0)) km/h" } ?? "On").font(.title3.weight(.semibold)).foregroundStyle(.green)
            } else {
                Text(c?.setSpeed.map { "Paused, \(Int($0))" } ?? "Ready").font(.title3.weight(.semibold))
            }
        }
    }
}

private struct BeltsTile: View {
    let car: CarState

    var body: some View {
        let b = car.belts
        Card(title: "Seat belts", systemImage: "figure.seated.seatbelt") {
            HStack(spacing: 12) {
                belt("Driver", b?.driver)
                belt("Passenger", b?.passenger)
            }
        }
    }

    private func belt(_ name: String, _ on: Bool?) -> some View {
        VStack(alignment: .leading) {
            Text(name).font(.caption).foregroundStyle(.secondary)
            Text(on == nil ? "–" : on! ? "On" : "Off")
                .font(.headline)
                .foregroundStyle(on == false ? .red : .primary)
        }
    }
}

private struct ClimateTile: View {
    let car: CarState

    var body: some View {
        let c = car.climate
        Card(title: "Climate", systemImage: "thermometer.medium") {
            Text(c?.outsideTemp.map { "\($0) °C outside" } ?? "–").font(.headline)
            HStack(spacing: 8) {
                if c?.ac == true { Text("A/C").foregroundStyle(.cyan) }
                if c?.rearDemist == true { Text("Rear demist").foregroundStyle(.orange) }
            }
            .font(.caption.weight(.semibold))
        }
    }
}

private struct NoCanCard: View {
    @Environment(BoardStore.self) private var store

    var body: some View {
        Card(title: "Car", systemImage: "car") {
            Text("No CAN data").font(.title3.weight(.semibold))
            Text(store.stats?.state == "running"
                 ? "The board is connected but hears nothing on the bus. Is the car on and the tap wired (CAN-H/CAN-L)?"
                 : "The CAN controller isn't running.")
                .font(.callout)
                .foregroundStyle(.secondary)
        }
    }
}

private struct BoardCard: View {
    let stats: BoardStats

    var body: some View {
        Card(title: "Board", systemImage: "cpu") {
            Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 6) {
                row("Firmware", stats.version)
                row("CAN", "\(stats.state), \(stats.bitrate / 1000)k \(stats.mode)")
                row("Traffic", "\(stats.fps) frames/s, \(stats.frames.formatted()) total")
                if let missed = stats.rxMissed, let errors = stats.busErrors {
                    row("Missed / errors", "\(missed) / \(errors)")
                }
                if let w = stats.wifiClient, w.connected {
                    row("Wi-Fi", "\(w.ssid ?? "?") (\(w.rssi.map { "\($0) dBm" } ?? "?"))")
                } else {
                    row("Wi-Fi", "own hotspot only")
                }
                row("Uptime", formatUptime(stats.uptimeS))
            }
            .font(.callout)
        }
    }

    private func row(_ k: String, _ v: String) -> some View {
        GridRow {
            Text(k).foregroundStyle(.secondary)
            Text(v)
        }
    }
}
