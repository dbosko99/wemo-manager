import CommonCrypto
import CryptoKit
import Foundation

/// Backups: an encrypted, password-protected file and a plain printable sheet.
///
/// Encrypted format (JSON, version 2):
///   {"format": "wemo-manager-backup", "version": 2,
///    "kdf": "pbkdf2-sha256", "iterations": 600000, "salt": <base64>,
///    "cipher": "aes-256-gcm", "box": <base64 nonce+ciphertext+tag>}
/// The key comes from your password via PBKDF2-HMAC-SHA256 (600,000 rounds,
/// current OWASP guidance). AES-GCM detects both a wrong password and a
/// damaged file. If the password is lost the backup cannot be opened, so keep
/// the printed sheet too.
public enum Backup {
    public static let format = "wemo-manager-backup"
    public static let minPassword = 8
    public static let iterations: UInt32 = 600_000

    public enum Failure: LocalizedError, Equatable {
        case shortPassword, notABackup, wrongPassword
        public var errorDescription: String? {
            switch self {
            case .shortPassword: return "Choose a backup password of at least \(Backup.minPassword) characters."
            case .notABackup: return "This is not a Wemo Manager backup file."
            case .wrongPassword: return "Wrong password, or the backup file is damaged."
            }
        }
    }

    struct Wrapper: Codable {
        var format: String
        var version: Int
        var kdf: String
        var iterations: UInt32
        var salt: String
        var cipher: String
        var box: String
    }

    struct Body: Codable {
        var exportedAt: String
        var devices: [DeviceRecord]
    }

    static func deriveKey(_ password: String, salt: Data, iterations: UInt32) -> SymmetricKey {
        var key = [UInt8](repeating: 0, count: 32)
        let pw = Array(password.utf8)
        let status = salt.withUnsafeBytes { s in
            CCKeyDerivationPBKDF(CCPBKDFAlgorithm(kCCPBKDF2),
                                 pw.map { CChar(bitPattern: $0) }, pw.count,
                                 s.bindMemory(to: UInt8.self).baseAddress, salt.count,
                                 CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256), iterations,
                                 &key, key.count)
        }
        precondition(status == kCCSuccess, "PBKDF2 failed")
        return SymmetricKey(data: key)
    }

    public static func exportEncrypted(_ records: [DeviceRecord], password: String,
                                       iterations: UInt32 = iterations) throws -> Data {
        guard password.count >= minPassword else { throw Failure.shortPassword }
        let salt = randomSalt()
        return try exportEncrypted(records, key: deriveKey(password, salt: salt, iterations: iterations),
                                   salt: salt, iterations: iterations)
    }

    static func randomSalt() -> Data {
        var salt = Data(count: 16)
        _ = salt.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, 16, $0.baseAddress!) }
        return salt
    }

    /// Same file format, with a key derived earlier from the password (used by
    /// automatic backups, so the password itself never has to be kept).
    static func exportEncrypted(_ records: [DeviceRecord], key: SymmetricKey, salt: Data,
                                iterations: UInt32) throws -> Data {
        let body = try Registry.encoder.encode(Body(exportedAt: nowISO(), devices: records))
        let box = try AES.GCM.seal(body, using: key)
        let w = Wrapper(format: format, version: 2, kdf: "pbkdf2-sha256", iterations: iterations,
                        salt: salt.base64EncodedString(), cipher: "aes-256-gcm",
                        box: box.combined!.base64EncodedString())
        let e = JSONEncoder(); e.outputFormatting = .prettyPrinted
        return try e.encode(w)
    }

    public static func importEncrypted(_ data: Data, password: String) throws -> [DeviceRecord] {
        guard let w = try? JSONDecoder().decode(Wrapper.self, from: data), w.format == format, w.version == 2,
              let salt = Data(base64Encoded: w.salt), let combined = Data(base64Encoded: w.box),
              (1...10_000_000).contains(w.iterations)
        else { throw Failure.notABackup }
        do {
            let box = try AES.GCM.SealedBox(combined: combined)
            let plain = try AES.GCM.open(box, using: deriveKey(password, salt: salt, iterations: w.iterations))
            return try Registry.decoder.decode(Body.self, from: plain).devices
        } catch {
            throw Failure.wrongPassword
        }
    }

    // MARK: import planning

    /// Fields compared on import. Device-reported fields are refreshed by scans.
    nonisolated(unsafe) static let mergeFields: [(String, WritableKeyPath<DeviceRecord, String>)] = [
        ("homekit code", \.homekitCode), ("QR payload", \.homekitPayload), ("Home category", \.homekitCategory),
        ("name", \.name), ("room", \.room), ("notes", \.notes), ("paired in Home", \.pairedInHome),
    ]
    static func isEmpty(_ v: String) -> Bool { v.isEmpty || v == "unknown" }

    public struct Change: Sendable {
        public var existingID: String
        public var incoming: DeviceRecord
        public var fields: [String]       // names of fields that differ
    }

    public struct ImportPlan: Sendable {
        public var new: [DeviceRecord] = []
        public var fills: [Change] = []      // only filling in blanks
        public var conflicts: [Change] = []  // would replace something you have
        public var unchanged = 0
        public var summary: String {
            "\(new.count) new device(s), \(fills.count) with missing details filled in, \(conflicts.count) with values that differ from what is saved, \(unchanged) already identical."
        }
    }

    public static func planImport(into registry: Registry, _ incoming: [DeviceRecord]) -> ImportPlan {
        var plan = ImportPlan()
        for inc in incoming {
            guard let mine = registry.findMatch(mac: inc.mac, serial: inc.serial, udn: inc.udn) else {
                plan.new.append(inc); continue
            }
            var fills: [String] = [], conflicts: [String] = []
            for (name, kp) in mergeFields {
                let a = mine[keyPath: kp], b = inc[keyPath: kp]
                if isEmpty(b) || a == b { continue }
                if isEmpty(a) { fills.append(name) } else { conflicts.append(name) }
            }
            if !conflicts.isEmpty { plan.conflicts.append(Change(existingID: mine.id, incoming: inc, fields: conflicts + fills)) }
            else if !fills.isEmpty { plan.fills.append(Change(existingID: mine.id, incoming: inc, fields: fills)) }
            else { plan.unchanged += 1 }
        }
        return plan
    }

    /// Apply a plan. Values you already have are only replaced when `overwrite` is true.
    public static func applyImport(_ plan: ImportPlan, to registry: Registry, overwrite: Bool) throws {
        for var inc in plan.new where registry.findMatch(mac: inc.mac, serial: inc.serial, udn: inc.udn) == nil {
            inc.online = false
            registry.append(inc)
        }
        for change in plan.fills + plan.conflicts {
            let replace = overwrite || plan.fills.contains { $0.existingID == change.existingID }
            try registry.update(change.existingID) { r in
                for (name, kp) in mergeFields where change.fields.contains(name) {
                    if replace || isEmpty(r[keyPath: kp]) { r[keyPath: kp] = change.incoming[keyPath: kp] }
                }
                if change.fields.contains("homekit code"), r.homekitCode == change.incoming.homekitCode {
                    r.codeStatus = "saved"
                    r.codeRetrievedAt = change.incoming.codeRetrievedAt
                    var src = change.incoming.codeSource
                    src["via"] = "backup (\(src["via"] ?? "?"))"
                    r.codeSource = src
                }
            }
        }
        try registry.save()
    }

    // MARK: printable sheet

    /// A plain page to print and keep with house documents. SENSITIVE.
    public static func printableHTML(_ records: [DeviceRecord]) -> String {
        func esc(_ s: String) -> String {
            s.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
                .replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\"", with: "&quot;")
        }
        let rows = records.sorted { ($0.room.lowercased(), $0.label.lowercased()) < ($1.room.lowercased(), $1.label.lowercased()) }
            .map { r in
                let cells = [r.label, r.room.isEmpty ? "—" : r.room, r.deviceType,
                             HomeKit.normalize(r.homekitCode) ?? "(no code)",
                             r.mac.isEmpty ? "—" : formatMAC(r.mac), r.serial.isEmpty ? "—" : r.serial]
                return "<tr>" + cells.map { "<td>\(esc($0))</td>" }.joined() + "</tr>"
            }.joined()
        return """
        <!DOCTYPE html>
        <html lang="en"><head><meta charset="utf-8"><title>Wemo HomeKit codes</title>
        <style>
         body { font: 14px -apple-system, Helvetica, sans-serif; margin: 2em; color: #000; }
         .warn { border: 3px solid #b00; padding: .8em 1em; font-weight: 600; margin-bottom: 1.5em; }
         table { border-collapse: collapse; width: 100%; }
         th, td { border: 1px solid #444; padding: .5em .6em; text-align: left; }
         td:nth-child(4) { font: 600 18px ui-monospace, Menlo, monospace; letter-spacing: .05em; }
        </style></head><body>
        <div class="warn">SENSITIVE: anyone with these codes who is on your home Wi-Fi can add these
        devices to their own Apple Home. Keep this sheet with your house documents and do not share it.</div>
        <h1>Wemo devices and HomeKit setup codes</h1>
        <p>Printed \(esc(String(nowISO().prefix(10)))). To add a device: Home app → + → Add Accessory →
        More options → choose the device → enter the code.</p>
        <table><thead><tr><th>Device</th><th>Room</th><th>Type</th><th>HomeKit code</th><th>MAC</th><th>Serial</th></tr></thead>
        <tbody>\(rows)</tbody></table>
        </body></html>
        """
    }
}
