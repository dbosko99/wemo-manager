import Foundation

/// Hands home Wi-Fi details to a Wemo that is in setup mode.
///
/// Ported step by step from pywemo 2.1.2 `Device._setup` / `Device.setup`:
///   1. WiFiSetup.GetApList: the networks the device can see (10 s timeout)
///   2. choose the AP whose SSID matches; read its channel and "auth/encryption"
///      (encryption must be NONE, AES or TKIPAES; "Unknown" usually means WPA3)
///   3. metainfo.GetMetaInfo, then scramble the password (WifiSetupCrypto)
///   4. WiFiSetup.ConnectHomeNetwork(ssid, auth, password, encrypt, channel),
///      sent twice 0.1 s apart (pywemo: "success rate is much higher")
///   5. poll WiFiSetup.GetNetworkStatus until 1 (connected) or 2 (password too
///      short), up to the timeout; on 3 (handshake) wait a few seconds more
///   6. WiFiSetup.CloseSetup, then basicevent.SetSetupDoneStatus if connected
///
/// DEVICE QUIRK (owner's devices, Oct 2026): pywemo reported "did not accept
/// the setup / lost device" for both the 3-way and the dimmer, yet both had
/// joined the home Wi-Fi. The device's setup network disappears as soon as it
/// joins, so the Mac loses it mid-conversation. Any communication failure
/// after ConnectHomeNetwork was sent is therefore reported as
/// `.probablyWorked`, and the caller must confirm by finding the device on
/// the home network. pywemo's own message for this case says the same:
/// "Setup status is uncertain, re-probing and checking is required."
///
/// The Wi-Fi password is used only in memory for this call. It is never
/// logged or stored.
public protocol SetupTransport: Sendable {
    var description: DeviceDescription { get }
    func call(_ service: String, _ action: String, _ args: [(String, String)], timeout: TimeInterval?) async throws -> [String: String]
}

extension WemoDevice: SetupTransport {}

public struct AccessPoint: Sendable, Hashable, Identifiable {
    public var ssid: String
    public var channel: String
    public var signal: Int?
    public var auth: String        // e.g. WPA2PSK
    public var encryption: String  // e.g. AES

    public var id: String { ssid }
    public var isOpen: Bool { encryption == "NONE" }
    /// pywemo supports NONE, AES and TKIPAES; "Unknown" auth is usually WPA3.
    public var isSupported: Bool { auth != "Unknown" && ["NONE", "AES", "TKIPAES"].contains(encryption) }
    public var unsupportedReason: String? {
        if auth == "Unknown" { return "Uses a security type Wemo can't join (often WPA3). Switch the router to WPA2 or WPA2/WPA3 mixed mode." }
        if !isSupported { return "Uses \(encryption) security, which Wemo doesn't support." }
        return nil
    }
}

public enum WifiSetup {
    public enum Outcome: Sendable, Equatable {
        /// The device reported it joined and closed setup.
        case connected
        /// It reported joining, but closing setup wasn't confirmed.
        case likelyConnected
        /// The device went quiet mid-setup, which is what success usually looks like.
        case probablyWorked(String)
    }

    public enum Failure: LocalizedError, Equatable {
        case networkNotSeen(String)
        case unsupportedNetwork(String)
        case shortPassword
        case rejected
        case noPassword
        case notReachable(String)

        public var errorDescription: String? {
            switch self {
            case .networkNotSeen(let s):
                return "The Wemo can't see the network “\(s)”. Wemo only uses 2.4 GHz Wi-Fi. Check the name, move closer to the router, and try again."
            case .unsupportedNetwork(let why): return why
            case .shortPassword: return "Wemo requires a Wi-Fi password of at least 8 characters."
            case .rejected:
                return "The Wemo couldn't join that network. The most common cause is a mistyped password. Please try again."
            case .noPassword: return "Enter your Wi-Fi password."
            case .notReachable(let m): return "Lost contact with the Wemo before setup started (\(m)). Make sure this Mac is still on the Wemo's setup network."
            }
        }
    }

    /// Parse GetApList: a header line, then "SSID|channel|signal|AUTH/ENC," per network.
    public static func parseApList(_ raw: String) -> [AccessPoint] {
        var best: [String: AccessPoint] = [:]
        for line in raw.components(separatedBy: "\n").dropFirst() {
            var l = line.trimmingCharacters(in: .whitespaces)
            if l.hasSuffix(",") { l.removeLast() }
            let cols = l.components(separatedBy: "|")
            guard cols.count >= 4 else { continue }
            // An SSID may itself contain "|": the last three columns are fixed.
            let ssid = cols[0..<(cols.count - 3)].joined(separator: "|")
            guard !ssid.isEmpty else { continue }
            let authEnc = cols[cols.count - 1].trimmingCharacters(in: .whitespaces)
            let parts = authEnc.split(separator: "/", maxSplits: 1).map(String.init)
            let ap = AccessPoint(ssid: ssid, channel: cols[cols.count - 3].trimmingCharacters(in: .whitespaces),
                                 signal: Int(cols[cols.count - 2].trimmingCharacters(in: .whitespaces)),
                                 auth: parts.first ?? authEnc, encryption: parts.count > 1 ? parts[1] : (authEnc == "Unknown" ? "Unknown" : ""))
            if let old = best[ssid], (old.signal ?? 0) >= (ap.signal ?? 0) { continue }
            best[ssid] = ap
        }
        return best.values.sorted { ($0.signal ?? 0) > ($1.signal ?? 0) }
    }

    /// Networks the Wemo can see (it scans; this takes a few seconds).
    public static func scanNetworks(_ device: some SetupTransport) async throws -> [AccessPoint] {
        do {
            let r = try await device.call("WiFiSetup", "GetApList", [], timeout: 12)
            return parseApList(r["ApList"] ?? "")
        } catch let e as WemoError {
            throw e
        } catch {
            throw Failure.notReachable(error.localizedDescription)
        }
    }

    public typealias Sleeper = @Sendable (Duration) async throws -> Void

    public static func connect(_ device: some SetupTransport, ssid: String, password: String,
                               timeout: TimeInterval = 20, statusDelay: Double = 1,
                               sleep: Sleeper = { try await Task.sleep(for: $0) }) async throws -> Outcome {
        // --- Before anything is sent: errors here are real failures. ---
        let aps: [AccessPoint]
        do { aps = try await scanNetworks(device) } catch { throw Failure.notReachable(error.localizedDescription) }
        guard let ap = aps.first(where: { $0.ssid == ssid }) else { throw Failure.networkNotSeen(ssid) }
        if let why = ap.unsupportedReason { throw Failure.unsupportedNetwork(why) }

        let auth: String, encrypted: String
        if ap.isOpen {
            auth = "OPEN"; encrypted = ""
        } else {
            guard !password.isEmpty else { throw Failure.noPassword }
            guard password.count >= 8 else { throw Failure.shortPassword }
            let meta: String
            do { meta = try await device.call("metainfo", "GetMetaInfo", [], timeout: nil)["MetaInfo"] ?? "" }
            catch { throw Failure.notReachable(error.localizedDescription) }
            let m = WifiSetupCrypto.detectMethod(extras: device.description.extras)
            encrypted = try WifiSetupCrypto.encrypt(password: password, metaInfo: meta, method: m.method, addLengths: m.addLengths)
            auth = ap.auth
        }

        // --- From here on the device may leave its setup network at any moment. ---
        do {
            for attempt in 0..<2 {
                _ = try await device.call("WiFiSetup", "ConnectHomeNetwork", [
                    ("ssid", ssid), ("auth", auth), ("password", encrypted),
                    ("encrypt", ap.encryption), ("channel", ap.channel),
                ], timeout: nil)
                if attempt == 0 { try await sleep(.milliseconds(100)) }
            }
            let done: Set<String> = ["1", "2"]
            try await sleep(.milliseconds(Int(min(500, statusDelay * 1000 / 3))))
            var status = try await device.call("WiFiSetup", "GetNetworkStatus", [], timeout: nil)["NetworkStatus"] ?? ""
            var waited = 0.0
            while waited < timeout, !done.contains(status) {
                try await sleep(.milliseconds(Int(statusDelay * 1000)))
                waited += statusDelay
                status = try await device.call("WiFiSetup", "GetNetworkStatus", [], timeout: nil)["NetworkStatus"] ?? ""
            }
            if status == "3" {  // handshake: usually turns into 1 within a few seconds
                for _ in 0..<3 where !done.contains(status) {
                    try await sleep(.milliseconds(Int(statusDelay * 1000)))
                    status = try await device.call("WiFiSetup", "GetNetworkStatus", [], timeout: nil)["NetworkStatus"] ?? ""
                }
            }
            let close = (try? await device.call("WiFiSetup", "CloseSetup", [], timeout: nil))?["status"] ?? "CloseSetup unavailable"
            switch status {
            case "2": throw Failure.shortPassword
            case "1":
                if close == "success" {
                    _ = try? await device.call("basicevent", "SetSetupDoneStatus", [], timeout: nil)
                    return .connected
                }
                return .likelyConnected
            case "3": return .probablyWorked("The Wemo was still finishing its connection.")
            default: throw Failure.rejected
            }
        } catch let f as Failure {
            throw f
        } catch {
            // Lost the device after sending the details: usually means it joined.
            return .probablyWorked("The Wemo left its setup network, which usually means it joined yours.")
        }
    }
}

/// Finds a Wemo in setup mode once the Mac has joined its setup Wi-Fi.
public enum SetupFinder {
    /// The owner's October 2026 rescue script reached devices in setup mode at
    /// 10.22.22.1. We also try the current network's router address in case a
    /// model uses a different one.
    public static let knownSetupAddress = "10.22.22.1"

    public static func find() async -> WemoDevice? {
        var hosts = [knownSetupAddress]
        if let gw = defaultGateway(), gw != knownSetupAddress { hosts.append(gw) }
        for host in hosts {
            if let d = await LiveBackend.probe(host: host, ports: LiveBackend.probePorts, timeout: 2) { return d }
        }
        return nil
    }

    /// The Mac's current default gateway, from `route -n get default`.
    public static func defaultGateway() -> String? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/sbin/route")
        p.arguments = ["-n", "get", "default"]
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return nil }
        p.waitUntilExit()
        let out = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        for line in out.split(separator: "\n") {
            let t = line.trimmingCharacters(in: .whitespaces)
            if t.hasPrefix("gateway:") { return t.dropFirst(8).trimmingCharacters(in: .whitespaces) }
        }
        return nil
    }
}
