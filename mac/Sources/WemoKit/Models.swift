import Foundation

public enum DeviceKind {
    public static let dimmer = "dimmer"
    public static let threeWay = "3-way switch"
    public static let lightSwitch = "light switch"
    public static let plug = "plug"
    public static let other = "other"

    /// What kind of device this is, from what the device itself reports.
    ///
    /// The UDN prefix is what pywemo also uses to pick a device class
    /// (pywemo/discovery.py). DEVICE QUIRK: the regular light switch and the
    /// 3-way share modelName "LightSwitch"; on the owner's network the 3-way
    /// (LS3W) reports UDN family "Lightswitch-3_0" / hwVersion v3 and the
    /// regular switch "Lightswitch-2_0". The HomeKit category inside the
    /// setup payload is a second signal (dimmer = Lightbulb, switches = Switch).
    public static func classify(udn: String, modelName: String) -> String {
        let family = udnFamily(udn)
        if family.hasPrefix("Dimmer") || modelName.hasPrefix("Dimmer") { return dimmer }
        if family.hasPrefix("Lightswitch-3_0") { return threeWay }
        if family.hasPrefix("Lightswitch") || modelName == "LightSwitch" { return lightSwitch }
        if ["Socket", "Insight", "OutdoorPlug"].contains(where: family.hasPrefix) { return plug }
        return other
    }
}

/// "uuid:Lightswitch-3_0-2239A..." -> "Lightswitch-3_0"
public func udnFamily(_ udn: String) -> String {
    guard udn.hasPrefix("uuid:") else { return "" }
    let parts = udn.dropFirst(5).split(separator: "-", omittingEmptySubsequences: false)
    return parts.prefix(2).joined(separator: "-")
}

/// Upper-case hex without separators, or "" if missing/malformed.
public func normalizeMAC(_ mac: String?) -> String {
    let hex = (mac ?? "").uppercased().filter { $0.isHexDigit }
    return hex.count == 12 ? hex : ""
}

public func formatMAC(_ mac: String) -> String {
    guard mac.count == 12 else { return mac }
    return stride(from: 0, to: 12, by: 2).map { i -> String in
        let s = mac.index(mac.startIndex, offsetBy: i)
        return String(mac[s..<mac.index(s, offsetBy: 2)])
    }.joined(separator: ":")
}

/// What one device told us during a scan or refresh. No secrets.
public struct Snapshot: Sendable, Equatable {
    public var reportedName: String
    public var modelName: String
    public var modelDescription: String
    public var udn: String
    public var mac: String
    public var serial: String
    public var ip: String
    public var port: Int
    public var firmware: String = ""
    public var hwVersion: String = ""
    public var state: Int? = nil
    public var brightness: Int? = nil

    public init(reportedName: String, modelName: String, modelDescription: String, udn: String,
                mac: String, serial: String, ip: String, port: Int, firmware: String = "",
                hwVersion: String = "", state: Int? = nil, brightness: Int? = nil) {
        self.reportedName = reportedName; self.modelName = modelName
        self.modelDescription = modelDescription; self.udn = udn; self.mac = mac
        self.serial = serial; self.ip = ip; self.port = port; self.firmware = firmware
        self.hwVersion = hwVersion; self.state = state; self.brightness = brightness
    }

    public var deviceType: String { DeviceKind.classify(udn: udn, modelName: modelName) }
}

/// The result of reading a device's HomeKit code. Contains secrets.
public struct HomeKitRead: Sendable {
    public var code: String?      // XXX-XX-XXX, nil if the device has none
    public var payload: String?   // X-HM://..., only if verified against code
    public var source: String
    public var mac: String
    public var serial: String
    public var udn: String
    public var note: String = ""

    public init(code: String?, payload: String?, source: String, mac: String, serial: String,
                udn: String, note: String = "") {
        self.code = code; self.payload = payload; self.source = source
        self.mac = mac; self.serial = serial; self.udn = udn; self.note = note
    }
}

/// One saved device. The JSON keys match the Phase 1 Python registry
/// (snake_case), so the same ~/WemoManager/registry.json works for both.
public struct DeviceRecord: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var name = ""                 // your label
    public var reportedName = ""         // the device's own name
    public var room = ""
    public var deviceType = DeviceKind.other
    public var modelName = ""
    public var modelDescription = ""
    public var pywemoClass = ""          // kept for compatibility with Phase 1 files
    public var udn = ""
    public var mac = ""
    public var serial = ""
    public var lastIp = ""
    public var lastPort = 0
    public var firmware = ""
    public var hwVersion = ""
    public var homekitCode = ""          // secret
    public var homekitPayload = ""       // secret (encodes the code)
    public var homekitCategory = ""      // how Apple Home shows it, e.g. "Lightbulb"
    public var codeStatus = "not read"   // "saved" | "not available" | "not read"
    public var codeRetrievedAt = ""
    public var codeSource: [String: String] = [:]  // mac, serial, udn, via
    public var codeNote = ""
    public var pairedInHome = "unknown"  // yes | no | unknown
    /// Detected from the HomeKit advertisement: "paired", "not paired",
    /// "not advertising", or "" if never checked.
    public var homeStatus = ""
    public var homeStatusCheckedAt = ""
    public var notes = ""
    public var firstSeen = ""
    public var lastSeen = ""
    public var online = false
    public var lastState: Int? = nil
    public var lastBrightness: Int? = nil
    public var lastStateAt = ""

    public init(id: String) { self.id = id }

    public var label: String { !name.isEmpty ? name : (!reportedName.isEmpty ? reportedName : id) }

    // Tolerant decoding: any missing key keeps its default.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        func get<T: Decodable>(_ k: CodingKeys, _ d: T) -> T { (try? c.decodeIfPresent(T.self, forKey: k)) ?? d }
        id = try c.decode(String.self, forKey: .id)
        name = get(.name, ""); reportedName = get(.reportedName, ""); room = get(.room, "")
        deviceType = get(.deviceType, DeviceKind.other); modelName = get(.modelName, "")
        modelDescription = get(.modelDescription, ""); pywemoClass = get(.pywemoClass, "")
        udn = get(.udn, ""); mac = get(.mac, ""); serial = get(.serial, "")
        lastIp = get(.lastIp, ""); lastPort = get(.lastPort, 0); firmware = get(.firmware, "")
        hwVersion = get(.hwVersion, ""); homekitCode = get(.homekitCode, "")
        homekitPayload = get(.homekitPayload, ""); homekitCategory = get(.homekitCategory, "")
        codeStatus = get(.codeStatus, "not read"); codeRetrievedAt = get(.codeRetrievedAt, "")
        codeSource = get(.codeSource, [:]); codeNote = get(.codeNote, "")
        pairedInHome = get(.pairedInHome, "unknown"); notes = get(.notes, "")
        homeStatus = get(.homeStatus, ""); homeStatusCheckedAt = get(.homeStatusCheckedAt, "")
        firstSeen = get(.firstSeen, ""); lastSeen = get(.lastSeen, ""); online = get(.online, false)
        lastState = get(.lastState, nil as Int?); lastBrightness = get(.lastBrightness, nil as Int?)
        lastStateAt = get(.lastStateAt, "")
    }
}

public func nowISO() -> String {
    let f = ISO8601DateFormatter()
    f.formatOptions = [.withInternetDateTime]
    f.timeZone = .current
    return f.string(from: Date())
}
