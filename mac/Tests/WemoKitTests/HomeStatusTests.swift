import Foundation
import Testing
@testable import WemoKit

@Suite("Apple Home pairing status from HomeKit advertisements")
struct HomeStatusTests {
    /// Vectors computed independently with Python's hashlib (SHA-512, first 4 bytes, base64).
    @Test func setupHashMatchesSpecVectors() {
        #expect(HAPAdvertisement.setupHash(setupID: "AB12", deviceID: "1A:2B:3C:4D:5E:6F") == "UzhdHQ==")
        #expect(HAPAdvertisement.setupHash(setupID: "Z9Y8", deviceID: "AA:BB:CC:DD:EE:01") == "2U1hyQ==")
    }

    func ad(for payloadSetupID: String, id: String, sf: Int) -> HAPAdvertisement {
        HAPAdvertisement(name: "x", deviceID: id, setupHash: HAPAdvertisement.setupHash(setupID: payloadSetupID, deviceID: id),
                         statusFlags: sf, category: 8)
    }

    @Test func detectsPairedAndUnpairedAndSilent() async throws {
        let h = try Harness()
        _ = try await h.engine.scan()
        for r in await h.engine.records { _ = try await h.engine.fetchCode(r.id) }
        // All mocks use setup ID "AB12"; give each a distinct device ID via its own payload.
        let devs = h.backend.devices
        h.backend.ads = [
            ad(for: "AB12", id: "11:11:11:11:11:11", sf: 0),
        ]
        // Make only the dimmer's payload match by giving others a different setup ID.
        for (i, d) in devs.enumerated() where i > 0 { d.payload = encodePayload(d.code!, category: d.category, setupID: "ZZ0\(i)") }
        for r in await h.engine.records { _ = try await h.engine.fetchCode(r.id, overwrite: true) }
        h.backend.ads.append(ad(for: "ZZ01", id: "22:22:22:22:22:22", sf: 1))  // 3-way: not paired
        let matched = try await h.engine.checkHomeStatus()
        #expect(matched == 2)
        let reg = try h.reload()
        #expect(reg.findMatch(mac: "24F5A2000001")!.homeStatus == "paired")
        #expect(reg.findMatch(mac: "24F5A2000001")!.pairedInHome == "yes")
        #expect(reg.findMatch(mac: "24F5A2000002")!.homeStatus == "not paired")
        #expect(reg.findMatch(mac: "24F5A2000002")!.pairedInHome == "no")
        #expect(reg.findMatch(mac: "24F5A2000003")!.homeStatus == "not advertising")
    }

    @Test func identifyRestoresOriginalState() async throws {
        let h = try Harness()
        _ = try await h.engine.scan()
        let id = await h.id(mac: "24F5A2000001")  // dimmer, on at 60%
        let r = try await h.engine.identify(id, blinks: 1)
        #expect(r.lastState == 1 && r.lastBrightness == 60)
        let plug = await h.id(mac: "24F5A2000004")  // off
        #expect(try await h.engine.identify(plug, blinks: 1).lastState == 0)
    }
}
