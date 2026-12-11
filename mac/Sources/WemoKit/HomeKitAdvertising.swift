import CryptoKit
import Foundation
import Network

/// Detects whether each device is paired in Apple Home, read-only, from the
/// HomeKit Bonjour advertisement (`_hap._tcp`) every HomeKit accessory sends.
///
/// From the HomeKit Accessory Protocol spec, TXT record keys:
///   sf  status flags; bit 0 set = "not paired with any controller yet"
///   ci  accessory category (5 Lightbulb, 7 Outlet, 8 Switch)
///   id  the accessory's HomeKit device ID (NOT its MAC address)
///   sh  setup hash = base64(first 4 bytes of SHA-512(setupID + id))
///
/// The setup ID is the last 4 characters of the device's own X-HM:// payload,
/// so `sh` ties an advertisement to exactly one saved device. Verified on the
/// owner's network (Dec 2026): all 4 Wemos matched one advertisement each, and
/// all reported sf=0 (paired).
///
/// We only listen. Nothing is sent to the accessory.
public struct HAPAdvertisement: Sendable, Equatable {
    public var name: String
    public var deviceID: String
    public var setupHash: String
    public var statusFlags: Int
    public var category: Int?

    public init(name: String, deviceID: String, setupHash: String, statusFlags: Int, category: Int?) {
        self.name = name; self.deviceID = deviceID; self.setupHash = setupHash
        self.statusFlags = statusFlags; self.category = category
    }

    public var isPaired: Bool { statusFlags & 1 == 0 }

    public static func setupHash(setupID: String, deviceID: String) -> String {
        Data(SHA512.hash(data: Data((setupID + deviceID).utf8)).prefix(4)).base64EncodedString()
    }

    /// Does this advertisement belong to the device with this X-HM payload?
    public func matches(payload: String) -> Bool {
        guard let p = HomeKit.decodePayload(payload) else { return false }
        return Self.setupHash(setupID: p.setupID, deviceID: deviceID) == setupHash
    }
}

public enum HAPBrowser {
    /// Listen for HomeKit advertisements for `seconds`.
    public static func browse(seconds: Double = 3) async -> [HAPAdvertisement] {
        let box = Box()
        let browser = NWBrowser(for: .bonjourWithTXTRecord(type: "_hap._tcp", domain: "local."), using: .tcp)
        browser.browseResultsChangedHandler = { results, _ in
            var ads: [HAPAdvertisement] = []
            for r in results {
                guard case let .service(name, _, _, _) = r.endpoint,
                      case let .bonjour(txt) = r.metadata,
                      let id = txt["id"], let sh = txt["sh"], let sf = txt["sf"].flatMap({ Int($0) }) else { continue }
                ads.append(HAPAdvertisement(name: name, deviceID: id, setupHash: sh, statusFlags: sf,
                                            category: txt["ci"].flatMap { Int($0) }))
            }
            box.set(ads)
        }
        browser.start(queue: .global(qos: .userInitiated))
        try? await Task.sleep(for: .seconds(seconds))
        browser.cancel()
        return box.get()
    }

    final class Box: @unchecked Sendable {
        private let lock = NSLock()
        private var ads: [HAPAdvertisement] = []
        func set(_ a: [HAPAdvertisement]) { lock.lock(); ads = a; lock.unlock() }
        func get() -> [HAPAdvertisement] { lock.lock(); defer { lock.unlock() }; return ads }
    }
}
