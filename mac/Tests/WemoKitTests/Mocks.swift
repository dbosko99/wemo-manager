import Foundation
@testable import WemoKit

/// Build an X-HM:// payload, for tests only (the app never builds one).
func encodePayload(_ code: String, category: Int, flags: Int = 0b1010, setupID: String = "AB12") -> String {
    let value = UInt64(code.replacingOccurrences(of: "-", with: ""))! | UInt64(flags) << 27 | UInt64(category) << 31
    let s = String(value, radix: 36, uppercase: true)
    return "X-HM://" + String(repeating: "0", count: 9 - s.count) + s + setupID
}

/// A fake Wemo modelled on the owner's real devices (made-up MACs/serials/codes).
final class MockDevice: DeviceHandle, @unchecked Sendable {
    var name: String, udn: String, mac: String, serial: String, ip: String, port: Int, modelName: String
    var code: String?, category: Int, payload: String?
    var state: Int, brightness: Int?
    var failSnapshot = false, ignoreCommands = false

    init(_ name: String, udn: String, mac: String, serial: String, ip: String, port: Int = 49153,
         modelName: String = "LightSwitch", code: String?, category: Int = 8, state: Int = 0, brightness: Int? = nil) {
        self.name = name; self.udn = udn; self.mac = mac; self.serial = serial; self.ip = ip; self.port = port
        self.modelName = modelName; self.code = code; self.category = category
        self.payload = code.map { encodePayload($0, category: category) }
        self.state = state; self.brightness = brightness
    }

    func snapshot() async throws -> Snapshot {
        if failSnapshot { throw WemoError.http("device stopped responding") }
        return Snapshot(reportedName: name, modelName: modelName, modelDescription: "Belkin Plugin Socket 1.0",
                        udn: udn, mac: mac, serial: serial, ip: ip, port: port,
                        firmware: "WeMo_WW_2.00.11563.PVT-OWRT-LIGHTV2", hwVersion: "v3",
                        state: state, brightness: brightness)
    }
    func readHomeKit() async -> HomeKitRead {
        let c = HomeKit.normalize(code)
        return HomeKitRead(code: c, payload: c == nil ? nil : payload, source: c == nil ? "none" : "GetHKSetupInfo+setup.xml",
                           mac: mac, serial: serial, udn: udn,
                           note: c == nil ? "This device did not report a HomeKit setup code." : "")
    }
    func readState() async throws -> (state: Int, brightness: Int?) { (state, brightness) }
    func setPower(_ on: Bool) async throws { if !ignoreCommands { state = on ? 1 : 0 } }
    func setBrightness(_ level: Int) async throws { if !ignoreCommands { state = 1; brightness = level } }
}

final class MockBackend: DeviceBackend, @unchecked Sendable {
    var devices: [MockDevice]
    var probeOnly: [MockDevice]
    var ads: [HAPAdvertisement] = []
    init(_ devices: [MockDevice], probeOnly: [MockDevice] = []) { self.devices = devices; self.probeOnly = probeOnly }
    func discover(timeout: TimeInterval) async -> [any DeviceHandle] { devices }
    func probe(host: String) async -> (any DeviceHandle)? { (devices + probeOnly).first { $0.ip == host } }
    func homeKitAdvertisements(seconds: Double) async -> [HAPAdvertisement] { ads }
}

func ownerDevices() -> [MockDevice] {
    [
        MockDevice("Wemo Dimmer", udn: "uuid:Dimmer-1_0-231XXXK0100001", mac: "24F5A2000001", serial: "231XXXK0100001",
                   ip: "192.168.50.11", modelName: "Dimmer", code: "111-22-333", category: 5, state: 1, brightness: 60),
        MockDevice("Wemo Light Switch 3-Way", udn: "uuid:Lightswitch-3_0-221XXXS0300002", mac: "24F5A2000002",
                   serial: "221XXXS0300002", ip: "192.168.50.12", code: "222-33-444", state: 1),
        MockDevice("Kitchen Lights", udn: "uuid:Lightswitch-2_0-221XXXS0200003", mac: "24F5A2000003",
                   serial: "221XXXS0200003", ip: "192.168.50.13", port: 49154, code: "333-44-555"),
        MockDevice("Plant Light", udn: "uuid:Socket-1_0-221XXXU0100004", mac: "24F5A2000004", serial: "221XXXU0100004",
                   ip: "192.168.50.14", port: 49152, modelName: "Socket", code: "444-55-666", category: 7),
    ]
}

/// A fresh temp folder with an engine over mock devices.
struct Harness {
    let dir: URL
    let backend: MockBackend
    let engine: Engine
    var registryURL: URL { dir.appendingPathComponent("registry.json") }
    var logURL: URL { dir.appendingPathComponent("activity.log") }

    init(_ devices: [MockDevice] = ownerDevices()) throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("wemo-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        backend = MockBackend(devices)
        engine = Engine(registry: try Registry(url: dir.appendingPathComponent("registry.json")), backend: backend,
                        activity: ActivityLog(url: dir.appendingPathComponent("activity.log")), settleDelay: .zero)
    }

    func id(mac: String) async -> String { await engine.withRegistry { $0.findMatch(mac: mac)!.id } }
    func reload() throws -> Registry { try Registry(url: registryURL) }
}

func fixture(_ name: String) throws -> Data {
    let url = Bundle.module.url(forResource: name, withExtension: nil, subdirectory: "Fixtures")!
    return try Data(contentsOf: url)
}
