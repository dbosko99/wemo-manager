import Foundation

/// HomeKit setup code helpers: normalising, masking and checking the QR payload.
///
/// Where the code comes from (verified against the owner's devices, Dec 2026):
/// each later-model Wemo answers the read-only UPnP action
/// `basicevent.GetHKSetupInfo` with
///   - `HKSetupCode`: the 8-digit setup code, e.g. `123-45-678`
///   - `HKSetupKey`:  the full HomeKit setup payload, `X-HM://` + 9 base-36
///     characters + a 4-character setup ID (what an accessory's QR code encodes).
/// The same code is also in the device's `setup.xml` as `<hkSetupCode>`.
///
/// Setup payload layout (HomeKit Accessory Protocol setup payload, as in
/// Apple's open-source HomeKit ADK, HAPAccessorySetup.c). The 9 base-36 digits
/// encode a 45-bit integer:
///     bits 43-45 version, 39-42 reserved, 31-38 category,
///     27-30 flags, 0-26 the setup code as an integer.
///
/// We never build a payload. We only show a QR code for the payload the device
/// supplied, and only when the code inside it equals the device's code.
public enum HomeKit {
    public static let categoryNames: [Int: String] = [
        1: "Other", 2: "Bridge", 5: "Lightbulb", 7: "Outlet", 8: "Switch",
    ]

    /// `XXX-XX-XXX`, or nil if `raw` is not an 8-digit code.
    public static func normalize(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let digits = raw.filter { !$0.isWhitespace && $0 != "-" }
        guard digits.count == 8, digits.allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }
        let a = digits.prefix(3), b = digits.dropFirst(3).prefix(2), c = digits.suffix(3)
        return "\(a)-\(b)-\(c)"
    }

    /// What the UI shows before "reveal". Never reveals a digit.
    public static func mask(_ code: String?) -> String {
        (code?.isEmpty == false) ? "••• •• •••" : "—"
    }

    public struct SetupPayload: Equatable, Sendable {
        public let setupCode: String
        public let category: Int
        public let flags: Int
        public let version: Int
        public let setupID: String
        public var categoryName: String { HomeKit.categoryNames[category] ?? "Category \(category)" }
    }

    public static func decodePayload(_ uri: String?) -> SetupPayload? {
        guard let uri = uri?.trimmingCharacters(in: .whitespaces), uri.hasPrefix("X-HM://") else { return nil }
        let body = uri.dropFirst(7)
        guard body.count == 13,
              body.allSatisfy({ ("0"..."9").contains($0) || ("A"..."Z").contains($0) }),
              let value = UInt64(body.prefix(9), radix: 36) else { return nil }
        guard value >> 46 == 0 else { return nil }
        let codeInt = value & ((1 << 27) - 1)
        guard codeInt <= 99_999_999 else { return nil }
        return SetupPayload(
            setupCode: normalize(String(format: "%08llu", codeInt))!,
            category: Int((value >> 31) & 0xFF),
            flags: Int((value >> 27) & 0xF),
            version: Int((value >> 43) & 0x7),
            setupID: String(body.suffix(4))
        )
    }

    /// The decoded payload, only if it embeds exactly `code`.
    public static func verifiedPayload(_ uri: String?, code: String?) -> SetupPayload? {
        guard let p = decodePayload(uri), let c = normalize(code), p.setupCode == c else { return nil }
        return p
    }
}
