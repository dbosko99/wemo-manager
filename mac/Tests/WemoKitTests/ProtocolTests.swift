import Foundation
import Testing
@testable import WemoKit

@Suite("HomeKit codes and payloads")
struct HomeKitTests {
    @Test func normalizeAndMask() {
        #expect(HomeKit.normalize("12345678") == "123-45-678")
        #expect(HomeKit.normalize("123-45-678") == "123-45-678")
        #expect(HomeKit.normalize(" 123 45 678 ") == "123-45-678")
        for bad in [nil, "", "1234567", "abc-de-fgh", "123456789", "１２３４５６７８"] as [String?] {
            #expect(HomeKit.normalize(bad) == nil)
        }
        #expect(!HomeKit.mask("123-45-678").contains { $0.isNumber })
        #expect(HomeKit.mask("") == "—")
    }

    @Test func payloadDecodesAndMustMatchCode() {
        let uri = encodePayload("123-45-678", category: 5, setupID: "Z9Y8")
        let p = HomeKit.decodePayload(uri)!
        #expect(p.setupCode == "123-45-678" && p.category == 5 && p.categoryName == "Lightbulb")
        #expect(p.setupID == "Z9Y8" && p.flags == 0b1010 && p.version == 0)
        #expect(HomeKit.verifiedPayload(uri, code: "123-45-678") != nil)
        #expect(HomeKit.verifiedPayload(uri, code: "123-45-679") == nil)
        #expect(HomeKit.decodePayload("X-HM://short") == nil)
        #expect(HomeKit.decodePayload("http://example") == nil)
    }

    /// Same algorithm as the Python version, which was checked against all 4
    /// real devices' payloads in December 2026.
    @Test func matchesPythonEncoder() {
        #expect(encodePayload("123-45-678", category: 5, setupID: "AB12") == "X-HM://005JZ89JIAB12")
    }
}

@Suite("Device protocol, parsed from real (redacted) device replies")
struct ProtocolTests {
    @Test func parsesDimmerSetupXML() throws {
        let d = try DeviceDescription.parse(try fixture("dimmer-setup.xml"))
        #expect(d.modelName == "Dimmer")
        #expect(d.udn.hasPrefix("uuid:Dimmer-1_0-"))
        #expect(d.mac.count == 12)
        #expect(d.firmware.hasPrefix("WeMo_WW_2.00"))
        #expect(d.hwVersion == "v1")
        #expect(d.hkSetupCode == "123-45-678")
        #expect(d.services["basicevent"]?.controlURL == "/upnp/control/basicevent1")
        #expect(d.services["basicevent"]?.type == "urn:Belkin:service:basicevent:1")
        #expect(d.services["WiFiSetup"] != nil && d.services["metainfo"] != nil)
        #expect(DeviceKind.classify(udn: d.udn, modelName: d.modelName) == DeviceKind.dimmer)
    }

    @Test func tellsThreeWayFromPlug() throws {
        let tw = try DeviceDescription.parse(try fixture("threeway-setup.xml"))
        #expect(DeviceKind.classify(udn: tw.udn, modelName: tw.modelName) == DeviceKind.threeWay)
        let plug = try DeviceDescription.parse(try fixture("plug-setup.xml"))
        #expect(DeviceKind.classify(udn: plug.udn, modelName: plug.modelName) == DeviceKind.plug)
        #expect(plug.extras["rtos"] == "1")
        #expect(DeviceKind.classify(udn: "uuid:Lightswitch-2_0-X", modelName: "LightSwitch") == DeviceKind.lightSwitch)
    }

    @Test func rejectsNonBelkin() {
        let xml = #"<root xmlns="urn:schemas-upnp-org:device-1-0"><device><manufacturer>Acme</manufacturer><UDN>uuid:x</UDN></device></root>"#
        #expect(throws: DeviceDescription.ParseError.notWemo) { try DeviceDescription.parse(Data(xml.utf8)) }
        #expect(throws: DeviceDescription.ParseError.invalidXML) { try DeviceDescription.parse(Data("nope".utf8)) }
    }

    @Test func parsesSOAPReplies() throws {
        let st = try SOAP.parseResponse(try fixture("dimmer-getbinarystate.xml"), action: "GetBinaryState")
        #expect(st["BinaryState"] == "1" && st["brightness"] == "46")
        let hk = try SOAP.parseResponse(try fixture("dimmer-gethksetupinfo.xml"), action: "GetHKSetupInfo")
        #expect(HomeKit.verifiedPayload(hk["HKSetupKey"], code: hk["HKSetupCode"])?.categoryName == "Lightbulb")
        let fault = #"<s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/"><s:Body><s:Fault><faultcode>s:Client</faultcode></s:Fault></s:Body></s:Envelope>"#
        #expect(throws: WemoError.self) { try SOAP.parseResponse(Data(fault.utf8), action: "X") }
    }

    @Test func envelopeMatchesPywemoTemplate() {
        let e = SOAP.envelope(action: "SetBinaryState", serviceType: "urn:Belkin:service:basicevent:1",
                              args: [("BinaryState", "1"), ("brightness", "40")])
        #expect(e.hasPrefix(#"<?xml version="1.0" encoding="utf-8"?>"#))
        #expect(e.contains(#"<u:SetBinaryState xmlns:u="urn:Belkin:service:basicevent:1">"#))
        #expect(e.contains("<BinaryState>1</BinaryState>\n<brightness>40</brightness>"))
        #expect(SOAP.envelope(action: "A", serviceType: "t", args: [("ssid", "a<b&c")]).contains("<ssid>a&lt;b&amp;c</ssid>"))
    }

    @Test func ssdpRequestAndReply() {
        #expect(SSDP.request() == "M-SEARCH * HTTP/1.1\r\nST: urn:Belkin:service:basicevent:1\r\nMX: 1\r\nMAN: \"ssdp:discover\"\r\nHOST: 239.255.255.250:1900\r\n\r\n")
        let reply = "HTTP/1.1 200 OK\r\nCACHE-CONTROL: max-age=86400\r\nLOCATION: http://192.168.50.11:49153/setup.xml\r\nST: urn:Belkin:service:basicevent:1\r\nUSN: uuid:Dimmer-1_0-X::urn:Belkin:service:basicevent:1\r\n\r\n"
        #expect(SSDP.location(fromReply: reply)?.absoluteString == "http://192.168.50.11:49153/setup.xml")
        #expect(SSDP.location(fromReply: "HTTP/1.1 200 OK\r\nST: x\r\n\r\n") == nil)
    }

    @Test func probePortsIncludeTheDimmerQuirk() {
        #expect(LiveBackend.probePorts.first == 49153)
        #expect(Set(49151...49159).isSubset(of: Set(LiveBackend.probePorts)))
    }
}

@Suite("Wi-Fi password encryption matches pywemo exactly")
struct WifiCryptoTests {
    struct Vector: Decodable { var meta: String; var password: String; var method: Int; var addLengths: Bool; var expected: String }

    @Test func allPywemoVectors() throws {
        let vectors = try JSONDecoder().decode([Vector].self, from: try fixture("encryption-vectors.json"))
        #expect(vectors.count == 60)
        for v in vectors {
            let got = try WifiSetupCrypto.encrypt(password: v.password, metaInfo: v.meta, method: v.method, addLengths: v.addLengths)
            #expect(got == v.expected, "method \(v.method) lengths \(v.addLengths) pw length \(v.password.count)")
        }
    }

    @Test func detectionMatchesPywemo() {
        #expect(WifiSetupCrypto.detectMethod(extras: ["rtos": "1"]) == (2, false))
        #expect(WifiSetupCrypto.detectMethod(extras: ["rtos": "1", "iot": "1"]) == (1, true))
        #expect(WifiSetupCrypto.detectMethod(extras: ["binaryOption": "1"]) == (1, true))
    }

    @Test func rejectsBadInput() {
        #expect(throws: WifiSetupCrypto.Failure.emptyPassword) {
            try WifiSetupCrypto.encrypt(password: "", metaInfo: "a|b|c|d|e|f", method: 1, addLengths: true)
        }
        #expect(throws: WifiSetupCrypto.Failure.badMetaInfo) {
            try WifiSetupCrypto.encrypt(password: "password1", metaInfo: "only|three|parts", method: 1, addLengths: true)
        }
    }
}
