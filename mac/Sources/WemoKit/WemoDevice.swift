import Foundation

/// What the engine needs from one device. The live implementation is
/// `WemoDevice`; tests use mocks.
public protocol DeviceHandle: Sendable {
    var udn: String { get }
    func snapshot() async throws -> Snapshot
    func readHomeKit() async -> HomeKitRead
    func readState() async throws -> (state: Int, brightness: Int?)
    func setPower(_ on: Bool) async throws
    func setBrightness(_ level: Int) async throws
}

public protocol DeviceBackend: Sendable {
    func discover(timeout: TimeInterval) async -> [any DeviceHandle]
    func probe(host: String) async -> (any DeviceHandle)?
    /// HomeKit Bonjour advertisements currently on the network (listen-only).
    func homeKitAdvertisements(seconds: Double) async -> [HAPAdvertisement]
}

/// A real Wemo on the network.
public struct WemoDevice: DeviceHandle {
    public let host: String
    public let port: Int
    public let description: DeviceDescription
    let http: HTTP

    public var udn: String { description.udn }
    public var baseURL: URL { URL(string: "http://\(host):\(port)")! }

    /// Connect to a device by reading its setup.xml.
    public static func connect(host: String, port: Int, http: HTTP = .shared, timeout: TimeInterval? = nil) async throws -> WemoDevice {
        let url = URL(string: "http://\(host):\(port)/setup.xml")!
        let data = try await http.get(url, timeout: timeout)
        let desc = try DeviceDescription.parse(data)
        return WemoDevice(host: host, port: port, description: desc, http: http)
    }

    /// Call a UPnP action. Arguments are sent in the given order.
    public func call(_ service: String, _ action: String, _ args: [(String, String)] = [],
                     timeout: TimeInterval? = nil) async throws -> [String: String] {
        guard let svc = description.services[service] else { throw WemoError.missingService(service) }
        guard let url = URL(string: svc.controlURL, relativeTo: baseURL)?.absoluteURL else {
            throw WemoError.missingService(service)
        }
        let body = SOAP.envelope(action: action, serviceType: svc.type, args: args)
        let data = try await http.post(url, body: body, headers: [
            "Content-Type": "text/xml",
            "SOAPACTION": "\"\(svc.type)#\(action)\"",
        ], timeout: timeout)
        return try SOAP.parseResponse(data, action: action)
    }

    public var isDimmer: Bool { DeviceKind.classify(udn: udn, modelName: description.modelName) == DeviceKind.dimmer }

    public func readState() async throws -> (state: Int, brightness: Int?) {
        let r = try await call("basicevent", "GetBinaryState")
        // BinaryState is "1" or "1|1492338954|0|..."; the first number is on/off.
        let first = (r["BinaryState"] ?? "0").split(separator: "|").first.map(String.init) ?? "0"
        let state = Int(first) ?? 0
        let brightness = isDimmer ? Int(r["brightness"] ?? "") : nil
        return (state == 0 ? 0 : 1, brightness)
    }

    public func snapshot() async throws -> Snapshot {
        var s = Snapshot(
            reportedName: description.friendlyName, modelName: description.modelName,
            modelDescription: description.modelDescription, udn: description.udn,
            mac: description.mac, serial: description.serial, ip: host, port: port,
            firmware: description.firmware, hwVersion: description.hwVersion)
        if let st = try? await readState() { s.state = st.state; s.brightness = st.brightness }
        return s
    }

    public func setPower(_ on: Bool) async throws {
        _ = try await call("basicevent", "SetBinaryState", [("BinaryState", on ? "1" : "0")])
    }

    /// Same as pywemo Dimmer.set_brightness: 1-100; 0 means off.
    public func setBrightness(_ level: Int) async throws {
        guard isDimmer else { throw WemoError.notADimmer }
        let level = max(0, min(100, level))
        if level == 0 { return try await setPower(false) }
        _ = try await call("basicevent", "SetBinaryState", [("BinaryState", "1"), ("brightness", String(level))])
    }

    /// Read the HomeKit code two ways and cross-check them.
    public func readHomeKit() async -> HomeKitRead {
        let id = (mac: description.mac, serial: description.serial, udn: description.udn)
        var code: String? = nil, payload: String? = nil
        var sources: [String] = []
        // 1) Live read-only action: code + QR payload.
        if let r = try? await call("basicevent", "GetHKSetupInfo") {
            code = HomeKit.normalize(r["HKSetupCode"])
            let p = (r["HKSetupKey"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            payload = p.isEmpty ? nil : p
            if code != nil { sources.append("GetHKSetupInfo") }
        }
        // 2) A fresh copy of setup.xml (what the October rescue script read).
        var xmlCode: String? = nil
        if let data = try? await http.get(baseURL.appendingPathComponent("setup.xml")),
           let desc = try? DeviceDescription.parse(data) {
            xmlCode = HomeKit.normalize(desc.hkSetupCode)
        }
        if let xmlCode {
            sources.append("setup.xml")
            if let code, code != xmlCode {
                return HomeKitRead(code: nil, payload: nil, source: "mismatch", mac: id.mac, serial: id.serial, udn: id.udn,
                                   note: "The device reported two different codes, so neither was saved. Try again; if it repeats, this device needs a closer look.")
            }
            code = code ?? xmlCode
        }
        guard let code else {
            return HomeKitRead(code: nil, payload: nil, source: "none", mac: id.mac, serial: id.serial, udn: id.udn,
                               note: "This device did not report a HomeKit setup code. It may be an older model or firmware without built-in HomeKit. See Help for bridging options (Home Assistant, Homebridge).")
        }
        if HomeKit.verifiedPayload(payload, code: code) == nil { payload = nil }
        return HomeKitRead(code: code, payload: payload, source: sources.joined(separator: "+"),
                           mac: id.mac, serial: id.serial, udn: id.udn)
    }
}

/// Finds devices with SSDP, and by probing a known IP on Wemo's ports.
public struct LiveBackend: DeviceBackend {
    /// Same order as pywemo's PROBE_PORTS. DEVICE QUIRK: the owner's dimmer
    /// listened on 49153 instead of 49152 during setup, so all of these are tried.
    public static let probePorts = [49153, 49152, 49154, 49151, 49155, 49156, 49157, 49158, 49159]

    public init() {}

    public func homeKitAdvertisements(seconds: Double) async -> [HAPAdvertisement] {
        await HAPBrowser.browse(seconds: seconds)
    }

    public func discover(timeout: TimeInterval) async -> [any DeviceHandle] {
        let locations = await SSDP.search(timeout: timeout)
        return await withTaskGroup(of: WemoDevice?.self) { group in
            for loc in locations {
                group.addTask {
                    guard let host = loc.host, let port = loc.port else { return nil }
                    return try? await WemoDevice.connect(host: host, port: port)
                }
            }
            var byUDN: [String: WemoDevice] = [:]
            for await d in group { if let d, byUDN[d.udn] == nil { byUDN[d.udn] = d } }
            return Array(byUDN.values)
        }
    }

    /// Like pywemo's probe_wemo: try each port; stop early if the host is gone.
    public func probe(host: String) async -> (any DeviceHandle)? {
        await Self.probe(host: host, ports: Self.probePorts)
    }

    public static func probe(host: String, ports: [Int], timeout: TimeInterval = 3) async -> WemoDevice? {
        var timeouts = 0
        for port in ports {
            do {
                return try await WemoDevice.connect(host: host, port: port, timeout: timeout)
            } catch let e as URLError where e.code == .timedOut {
                // pywemo keeps going after a read timeout (a wedged device can hold an
                // old port open) but stops when the host is gone. URLSession can't tell
                // those apart, so give up after two timeouts.
                timeouts += 1
                if timeouts >= 2 { return nil }
            } catch {
                continue    // refused / not a Wemo on this port: try the next one
            }
        }
        return nil
    }
}
