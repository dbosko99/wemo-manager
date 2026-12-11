import Foundation

/// The Wemo network protocol: setup.xml description and UPnP SOAP actions.
///
/// Ported from pywemo 2.1.2 and checked against the owner's devices:
/// * Description: GET http://<ip>:<port>/setup.xml. pywemo rejects any device
///   whose manufacturer is not "Belkin International Inc."; so do we.
/// * Actions: POST to the service's controlURL with
///   `SOAPACTION: "urn:Belkin:service:<service>:1#<Action>"` and an envelope
///   identical to pywemo's REQUEST_TEMPLATE (pywemo/.../api/service.py).
/// * WeMo devices don't support HTTP keep-alive, so every request closes its
///   connection (pywemo does the same by recreating its pool per request).
///
/// Read-only actions used: GetBinaryState, GetHKSetupInfo, GetMetaInfo,
/// GetApList, GetNetworkStatus. Actions that change state are used only on a
/// user's click: SetBinaryState, and during Wi-Fi setup ConnectHomeNetwork,
/// CloseSetup, SetSetupDoneStatus. Reset/unpair actions are never used.

public struct DeviceDescription: Sendable, Equatable {
    public var friendlyName: String
    public var modelName: String
    public var modelDescription: String
    public var udn: String
    public var mac: String
    public var serial: String
    public var firmware: String
    /// Non-standard extra elements (hwVersion, hkSetupCode, rtos, iot ...).
    public var extras: [String: String]
    /// service short name (e.g. "basicevent") -> (serviceType, controlURL)
    public var services: [String: Service]

    public struct Service: Sendable, Equatable {
        public var type: String
        public var controlURL: String
    }

    public var hkSetupCode: String? { extras["hkSetupCode"] }
    public var hwVersion: String { extras["hwVersion"] ?? "" }

    public enum ParseError: Error { case invalidXML, notWemo, missingDevice }

    public static func parse(_ data: Data) throws -> DeviceDescription {
        guard let doc = try? XMLDocument(data: data, options: [.nodeLoadExternalEntitiesNever]),
              let root = doc.rootElement() else { throw ParseError.invalidXML }
        guard let device = root.elements(forLocalName: "device", uri: root.uri ?? "").first
                ?? root.children?.compactMap({ $0 as? XMLElement }).first(where: { $0.localName == "device" })
        else { throw ParseError.missingDevice }

        var fields: [String: String] = [:]
        var services: [String: Service] = [:]
        for case let el as XMLElement in device.children ?? [] {
            let name = el.localName ?? ""
            if name == "serviceList" {
                for case let svc as XMLElement in el.children ?? [] {
                    var f: [String: String] = [:]
                    for case let s as XMLElement in svc.children ?? [] {
                        f[s.localName ?? ""] = s.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
                    }
                    if let type = f["serviceType"], let url = f["controlURL"] {
                        let parts = type.split(separator: ":")
                        let short = parts.count >= 2 ? String(parts[parts.count - 2]) : type
                        services[short] = Service(type: type, controlURL: url)
                    }
                }
            } else if (el.children ?? []).allSatisfy({ $0.kind == .text }) {
                let text = (el.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                if !text.isEmpty { fields[name] = text }
            }
        }
        guard fields["manufacturer"] == "Belkin International Inc." else { throw ParseError.notWemo }
        let standard: Set = ["deviceType", "friendlyName", "manufacturer", "manufacturerURL",
                             "modelDescription", "modelName", "modelNumber", "modelURL",
                             "serialNumber", "UDN", "UPC", "macAddress", "presentationURL"]
        return DeviceDescription(
            friendlyName: fields["friendlyName"] ?? "",
            modelName: fields["modelName"] ?? "",
            modelDescription: fields["modelDescription"] ?? "",
            udn: fields["UDN"] ?? "",
            mac: normalizeMAC(fields["macAddress"]),
            serial: fields["serialNumber"] ?? "",
            firmware: fields["firmwareVersion"] ?? "",
            extras: fields.filter { !standard.contains($0.key) },
            services: services
        )
    }
}

public enum WemoError: LocalizedError, Sendable {
    case http(String)
    case soapFault(String)
    case missingService(String)
    case notADimmer
    case offline(String)

    public var errorDescription: String? {
        switch self {
        case .http(let m): return "Could not talk to the device (\(m))."
        case .soapFault(let a): return "The device refused the request \(a)."
        case .missingService(let s): return "This device does not offer the \(s) feature."
        case .notADimmer: return "Brightness is only available on dimmers."
        case .offline(let m): return m
        }
    }
}

/// Builds and parses SOAP messages. Pure functions, easy to test.
public enum SOAP {
    public static func envelope(action: String, serviceType: String, args: [(String, String)]) -> String {
        let arglist = args.map { "<\($0.0)>\(xmlEscape($0.1))</\($0.0)>" }.joined(separator: "\n")
        return """
        <?xml version="1.0" encoding="utf-8"?>
        <s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/" s:encodingStyle="http://schemas.xmlsoap.org/soap/encoding/">
        <s:Body>
        <u:\(action) xmlns:u="\(serviceType)">
        \(arglist)
        </u:\(action)>
        </s:Body>
        </s:Envelope>
        """
    }

    /// Returns the response element's children as [name: text]; throws on a SOAP Fault.
    public static func parseResponse(_ data: Data, action: String) throws -> [String: String] {
        guard let doc = try? XMLDocument(data: data, options: [.nodeLoadExternalEntitiesNever]),
              let envelope = doc.rootElement(),
              let body = envelope.children?.compactMap({ $0 as? XMLElement }).first,
              let response = body.children?.compactMap({ $0 as? XMLElement }).first
        else { throw WemoError.http("unreadable reply to \(action)") }
        if response.localName == "Fault" { throw WemoError.soapFault(action) }
        var out: [String: String] = [:]
        for case let el as XMLElement in response.children ?? [] {
            out[el.localName ?? ""] = el.stringValue ?? ""
        }
        return out
    }

    static func xmlEscape(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "'", with: "&apos;")
    }
}

/// HTTP to devices. One request per connection, short timeouts.
public struct HTTP: Sendable {
    public static let shared = HTTP()
    let session: URLSession

    public init(timeout: TimeInterval = 6) {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = timeout
        cfg.timeoutIntervalForResource = timeout * 2
        cfg.httpMaximumConnectionsPerHost = 1
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        cfg.connectionProxyDictionary = [:]  // never route LAN traffic via a proxy
        session = URLSession(configuration: cfg)
    }

    public func get(_ url: URL, timeout: TimeInterval? = nil) async throws -> Data {
        var req = URLRequest(url: url)
        req.setValue("close", forHTTPHeaderField: "Connection")
        if let timeout { req.timeoutInterval = timeout }
        return try await send(req)
    }

    public func post(_ url: URL, body: String, headers: [String: String], timeout: TimeInterval? = nil) async throws -> Data {
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.httpBody = Data(body.utf8)
        req.setValue("close", forHTTPHeaderField: "Connection")
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
        if let timeout { req.timeoutInterval = timeout }
        return try await send(req)
    }

    private func send(_ req: URLRequest) async throws -> Data {
        let (data, resp) = try await session.data(for: req)
        guard let http = resp as? HTTPURLResponse else { throw WemoError.http("no HTTP response") }
        // SOAP faults come back as HTTP 500 with a Fault body; let the parser report them.
        if http.statusCode == 500, req.httpMethod == "POST" { return data }
        guard http.statusCode == 200 else { throw WemoError.http("HTTP \(http.statusCode)") }
        return data
    }
}
