// wemoctl: drive the WemoKit engine from Terminal (for testing and troubleshooting).
//
//   wemoctl scan [--codes] [--timeout N]   find devices; optionally read + save codes
//   wemoctl list                           saved list, codes masked
//   wemoctl reveal ID                      show one saved code
//   wemoctl where                          data locations
import Foundation
import WemoKit

func table(_ records: [DeviceRecord]) {
    guard !records.isEmpty else { print("No devices saved yet. Run: wemoctl scan"); return }
    let cols = ["ID", "Name", "Room", "Type", "Model", "IP", "MAC", "State", "Code", "Home shows as", "Online"]
    let rows: [[String]] = records.map { r in
        var state = r.lastState.map { $0 == 1 ? "on" : "off" } ?? "—"
        if r.deviceType == DeviceKind.dimmer, let b = r.lastBrightness { state += " \(b)%" }
        return [r.id, r.label, r.room.isEmpty ? "—" : r.room, r.deviceType, r.modelName, r.lastIp,
                r.mac.isEmpty ? "—" : formatMAC(r.mac), state,
                r.homekitCode.isEmpty ? r.codeStatus : HomeKit.mask(r.homekitCode),
                r.homekitCategory.isEmpty ? "—" : r.homekitCategory, r.online ? "yes" : "NO"]
    }
    let widths = cols.indices.map { i in ([cols[i]] + rows.map { $0[i] }).map(\.count).max()! }
    func line(_ v: [String]) -> String { zip(v, widths).map { $0.padding(toLength: $1, withPad: " ", startingAt: 0) }.joined(separator: "  ") }
    print(line(cols)); print(line(widths.map { String(repeating: "-", count: $0) }))
    rows.forEach { print(line($0)) }
}

let args = Array(CommandLine.arguments.dropFirst())
let command = args.first ?? "help"
func option(_ name: String) -> String? { args.firstIndex(of: name).flatMap { $0 + 1 < args.count ? args[$0 + 1] : nil } }

do {
    switch command {
    case "scan":
        let engine = try Engine.live()
        let timeout = option("--timeout").flatMap(Double.init) ?? 8
        print("Scanning your network for Wemo devices (up to \(Int(timeout)) seconds)...")
        let r = try await engine.scan(timeout: timeout)
        r.errors.forEach { print("  ! \($0)") }
        print("Found \(r.found.count) device(s); \(r.new.count) new; \(r.offline.count) saved device(s) not found right now.\n")
        if args.contains("--codes") {
            for rec in r.found {
                let res = try await engine.fetchCode(rec.id)
                let extra = [.saved, .unchanged].contains(res.status) ? "" : " — \(res.message)"
                print("  \(rec.label.padding(toLength: 30, withPad: " ", startingAt: 0)) HomeKit code: \(res.status.rawValue)\(extra)")
            }
            print()
        }
        table(await engine.records)
        print("\nSaved list: \(Paths.registry.path)")
    case "list":
        table(try Registry(url: Paths.registry).records)
        print("\nSaved list: \(Paths.registry.path)")
    case "reveal":
        guard args.count > 1 else { print("Usage: wemoctl reveal ID"); exit(1) }
        let r = try Registry(url: Paths.registry).get(args[1])
        guard !r.homekitCode.isEmpty else { print("\(r.label): no code saved (\(r.codeStatus)). \(r.codeNote)"); exit(1) }
        print("\(r.label)  (\(r.deviceType), \(formatMAC(r.mac)))")
        print("HomeKit code: \(r.homekitCode)")
        print("Retrieved \(r.codeRetrievedAt) from MAC \(formatMAC(r.codeSource["mac"] ?? "")) via \(r.codeSource["via"] ?? "?")")
        if !r.homekitCategory.isEmpty { print("Apple Home will show it as: \(r.homekitCategory)") }
    case "probe":
        // Find a Wemo at a known IP without SSDP, trying ports 49151-49159.
        guard args.count > 1 else { print("Usage: wemoctl probe IP"); exit(1) }
        let start = Date()
        if let d = await LiveBackend.probe(host: args[1], ports: LiveBackend.probePorts) {
            print("Found \"\(d.description.friendlyName)\" on port \(d.port) (\(String(format: "%.1f", Date().timeIntervalSince(start)))s)")
        } else {
            print("No Wemo answered at \(args[1]) (\(String(format: "%.1f", Date().timeIntervalSince(start)))s)")
        }
    case "home":
        // Listen-only: which saved devices are paired in Apple Home right now.
        let engine = try Engine.live()
        let matched = try await engine.checkHomeStatus(seconds: 4)
        print("Matched \(matched) HomeKit advertisement(s) to saved devices.")
        for r in await engine.records {
            print("  \(r.label.padding(toLength: 30, withPad: " ", startingAt: 0)) \(r.homeStatus.isEmpty ? "unknown" : r.homeStatus)")
        }
    case "where":
        print("Data folder:  \(Paths.dataDir().path)")
        print("Saved list:   \(Paths.registry.path)")
        print("Activity log: \(Paths.activityLog.path)")
    default:
        print("Usage: wemoctl scan [--codes] [--timeout N] | list | reveal ID | where")
    }
} catch {
    print("\nPROBLEM: \(error.localizedDescription)")
    exit(2)
}
