import Foundation
import Testing
@testable import WemoKit

/// A Wemo in setup mode, scripted for each scenario. Records every call.
final class MockSetupDevice: SetupTransport, @unchecked Sendable {
    let description: DeviceDescription
    var apList = "Page:1/1/3$\nHomeNet|6|80|WPA2PSK/AES,\nNeighbour|11|40|WPA2PSK/TKIPAES,\nNewRouter|1|90|Unknown,\n"
    var statuses: [String] = ["0", "3", "1"]   // GetNetworkStatus answers, last one repeats
    var closeStatus = "success"
    var dropAfterConnect = false               // device leaves its setup network
    var calls: [(String, [(String, String)])] = []
    private var statusIndex = 0

    init(extras: [String: String] = ["binaryOption": "1", "new_algo": "1"]) {
        description = DeviceDescription(friendlyName: "Wemo Dimmer", modelName: "Dimmer", modelDescription: "",
                                        udn: "uuid:Dimmer-1_0-231XXXK0199999", mac: "149182A1B2C3",
                                        serial: "231XXXK0199999", firmware: "", extras: extras, services: [:])
    }

    func call(_ service: String, _ action: String, _ args: [(String, String)], timeout: TimeInterval?) async throws -> [String: String] {
        calls.append((action, args))
        if dropAfterConnect, calls.contains(where: { $0.0 == "ConnectHomeNetwork" }), action != "ConnectHomeNetwork" {
            throw URLError(.cannotConnectToHost)
        }
        switch action {
        case "GetApList": return ["ApList": apList]
        case "GetMetaInfo": return ["MetaInfo": "149182A1B2C3|231XXXK0199999|Plugin Device|WeMo_WW_2.00.11573.PVT-OWRT-Dimmer|Wemo.Dimmer.999|DimmerV1"]
        case "ConnectHomeNetwork": return ["PairingStatus": "Connecting"]
        case "GetNetworkStatus":
            let s = statuses[min(statusIndex, statuses.count - 1)]; statusIndex += 1
            return ["NetworkStatus": s]
        case "CloseSetup": return ["status": closeStatus]
        default: return [:]
        }
    }
}

@Suite("Wi-Fi setup flow (ported from pywemo)")
struct WifiSetupTests {
    let noSleep: WifiSetup.Sleeper = { _ in }

    @Test func parsesApList() {
        let aps = WifiSetup.parseApList("Page:1/1/4$\nHome|6|80|WPA2PSK/AES,\nA|B|11|40|WPA2PSK/AES,\nHome|1|50|WPA2PSK/AES,\nNew|1|90|Unknown,\nCafe|3|20|OPEN/NONE,\n")
        #expect(aps.map(\.ssid) == ["New", "Home", "A|B", "Cafe"])  // strongest first, duplicates merged
        #expect(aps.first { $0.ssid == "Home" }?.channel == "6")
        #expect(aps.first { $0.ssid == "New" }?.isSupported == false)
        #expect(aps.first { $0.ssid == "Cafe" }?.isOpen == true)
    }

    @Test func successfulSetupSendsWhatPywemoSends() async throws {
        let dev = MockSetupDevice()
        let outcome = try await WifiSetup.connect(dev, ssid: "HomeNet", password: "password1", sleep: noSleep)
        #expect(outcome == .connected)
        let connects = dev.calls.filter { $0.0 == "ConnectHomeNetwork" }
        #expect(connects.count == 2)  // pywemo sends it twice
        let args = Dictionary(uniqueKeysWithValues: connects[0].1)
        #expect(connects[0].1.map(\.0) == ["ssid", "auth", "password", "encrypt", "channel"])
        #expect(args["ssid"] == "HomeNet" && args["auth"] == "WPA2PSK" && args["encrypt"] == "AES" && args["channel"] == "6")
        // The password is scrambled exactly as pywemo would (method 1 for this device), never sent in clear.
        let expected = try WifiSetupCrypto.encrypt(password: "password1", metaInfo: "149182A1B2C3|231XXXK0199999|Plugin Device|WeMo_WW_2.00.11573.PVT-OWRT-Dimmer|Wemo.Dimmer.999|DimmerV1", method: 1, addLengths: true)
        #expect(args["password"] == expected && args["password"] != "password1")
        #expect(dev.calls.contains { $0.0 == "SetSetupDoneStatus" })
    }

    @Test func rtosDevicesUseMethodTwo() async throws {
        let dev = MockSetupDevice(extras: ["rtos": "1"])
        _ = try await WifiSetup.connect(dev, ssid: "HomeNet", password: "password1", sleep: noSleep)
        let pw = Dictionary(uniqueKeysWithValues: dev.calls.first { $0.0 == "ConnectHomeNetwork" }!.1)["password"]
        let m2 = try WifiSetupCrypto.encrypt(password: "password1", metaInfo: "149182A1B2C3|231XXXK0199999|Plugin Device|WeMo_WW_2.00.11573.PVT-OWRT-Dimmer|Wemo.Dimmer.999|DimmerV1", method: 2, addLengths: false)
        #expect(pw == m2)
    }

    @Test func lostDeviceAfterSendingIsProbablyWorked() async throws {
        // The October quirk: the device vanishes because it joined the home Wi-Fi.
        let dev = MockSetupDevice()
        dev.dropAfterConnect = true
        let outcome = try await WifiSetup.connect(dev, ssid: "HomeNet", password: "password1", sleep: noSleep)
        guard case .probablyWorked = outcome else { Issue.record("expected probablyWorked, got \(outcome)"); return }
    }

    @Test func statusThreeIsProbablyWorked() async throws {
        let dev = MockSetupDevice()
        dev.statuses = ["3"]
        guard case .probablyWorked = try await WifiSetup.connect(dev, ssid: "HomeNet", password: "password1", timeout: 2, sleep: noSleep) else {
            Issue.record("expected probablyWorked"); return
        }
    }

    @Test func closeNotConfirmedIsLikely() async throws {
        let dev = MockSetupDevice()
        dev.closeStatus = "failure"
        #expect(try await WifiSetup.connect(dev, ssid: "HomeNet", password: "password1", sleep: noSleep) == .likelyConnected)
    }

    @Test func realFailuresAreReportedPlainly() async throws {
        let wrong = MockSetupDevice(); wrong.statuses = ["0"]
        await #expect(throws: WifiSetup.Failure.rejected) {
            try await WifiSetup.connect(wrong, ssid: "HomeNet", password: "wrongpass1", timeout: 3, sleep: noSleep)
        }
        let short = MockSetupDevice(); short.statuses = ["2"]
        await #expect(throws: WifiSetup.Failure.shortPassword) {
            try await WifiSetup.connect(short, ssid: "HomeNet", password: "password1", sleep: noSleep)
        }
        await #expect(throws: WifiSetup.Failure.shortPassword) {
            try await WifiSetup.connect(MockSetupDevice(), ssid: "HomeNet", password: "short", sleep: noSleep)
        }
        await #expect(throws: WifiSetup.Failure.networkNotSeen("Home5G")) {
            try await WifiSetup.connect(MockSetupDevice(), ssid: "Home5G", password: "password1", sleep: noSleep)
        }
        let wpa3 = MockSetupDevice()
        await #expect(throws: WifiSetup.Failure.self) {
            try await WifiSetup.connect(wpa3, ssid: "NewRouter", password: "password1", sleep: noSleep)
        }
        #expect(!wpa3.calls.contains { $0.0 == "ConnectHomeNetwork" })  // nothing sent for unsupported networks
    }

    @Test func adoptSavesCodeBeforeSetupAndRediscoverFindsIt() async throws {
        let h = try Harness([])
        let dimmer = ownerDevices()[0]
        dimmer.ip = "10.22.22.1"
        let (rec, code) = try await h.engine.adoptSetupDevice(dimmer)
        #expect(code.status == .saved)
        #expect(try h.reload().get(rec.id).homekitCode == "111-22-333")  // saved before any Wi-Fi change
        #expect(try await h.engine.rediscover(rec.id) == false)      // not on home network yet
        dimmer.ip = "192.168.50.11"
        h.backend.devices = [dimmer]
        #expect(try await h.engine.rediscover(rec.id) == true)
        #expect(try h.reload().get(rec.id).lastIp == "192.168.50.11")
        let log = try String(contentsOf: h.logURL, encoding: .utf8)
        #expect(!log.contains("111-22-333"))
    }
}
