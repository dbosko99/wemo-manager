import CryptoKit
import Foundation

/// Automatic encrypted backups, written whenever something important changes
/// (a device is added or removed, a HomeKit code is saved, a name/room/note is
/// edited, or a backup is restored). Turning a light on or off doesn't count.
///
/// The files are ordinary encrypted backups: restore them with the backup
/// password on any Mac. The password is never stored. When the feature is turned
/// on, the key derived from it is saved in ~/WemoManager/auto-backup.json (owner
/// read/write only), next to registry.json, which already holds the codes. So
/// keeping the key there exposes nothing new on this Mac, while the backup
/// files themselves stay locked wherever you keep them (e.g. iCloud Drive).
public struct AutoBackupSettings: Codable, Sendable, Equatable {
    public var folder: String
    public var salt: String
    public var iterations: UInt32
    public var key: String
    public var keep: Int = 10
    public var lastBackupAt: String = ""
    public var lastFingerprint: String = ""
    public var lastError: String = ""
}

public enum AutoBackup {
    public static let filePrefix = "Wemo Auto Backup "
    public static let fileExtension = "wemobackup"

    /// Settings live next to the registry they back up (`dataDir`).
    public static func settingsURL(_ dataDir: URL = Paths.dataDir()) -> URL {
        dataDir.appendingPathComponent("auto-backup.json")
    }

    public static func load(_ dataDir: URL = Paths.dataDir()) -> AutoBackupSettings? {
        guard let data = try? Data(contentsOf: settingsURL(dataDir)) else { return nil }
        return try? JSONDecoder().decode(AutoBackupSettings.self, from: data)
    }

    public static func save(_ s: AutoBackupSettings, _ dataDir: URL = Paths.dataDir()) throws {
        let url = settingsURL(dataDir)
        let e = JSONEncoder(); e.outputFormatting = [.prettyPrinted, .sortedKeys]
        try e.encode(s).write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    /// Turn off. Existing backup files are left where they are.
    public static func disable(_ dataDir: URL = Paths.dataDir()) throws {
        let url = settingsURL(dataDir)
        if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
    }

    /// Derive the key now (slow, about half a second), so later backups are instant.
    public static func makeSettings(password: String, folder: URL) throws -> AutoBackupSettings {
        guard password.count >= Backup.minPassword else { throw Backup.Failure.shortPassword }
        let salt = Backup.randomSalt()
        let key = Backup.deriveKey(password, salt: salt, iterations: Backup.iterations)
        return AutoBackupSettings(folder: folder.path, salt: salt.base64EncodedString(),
                                  iterations: Backup.iterations,
                                  key: key.withUnsafeBytes { Data($0) }.base64EncodedString())
    }

    /// What counts as an important change. Live state (on/off, IP, last seen) is left out.
    public static func fingerprint(_ records: [DeviceRecord]) -> String {
        let parts = records.sorted { $0.id < $1.id }.map {
            [$0.id, $0.name, $0.room, $0.notes, $0.mac, $0.serial, $0.udn,
             $0.homekitCode, $0.homekitPayload, $0.pairedInHome].joined(separator: "\u{1F}")
        }
        let digest = SHA256.hash(data: Data(parts.joined(separator: "\u{1E}").utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    public enum Result: Equatable, Sendable { case disabled, unchanged, written(URL) }

    /// Write a backup if anything important changed since the last one. Keeps
    /// the newest `keep` automatic backups and deletes older ones that this
    /// feature made (only files named "Wemo Auto Backup …"; nothing else is touched).
    public static func run(_ records: [DeviceRecord], dataDir: URL = Paths.dataDir(), force: Bool = false,
                           now: Date = Date()) throws -> Result {
        guard var s = load(dataDir) else { return .disabled }
        let fp = fingerprint(records)
        if !force, fp == s.lastFingerprint { return .unchanged }
        do {
            guard let salt = Data(base64Encoded: s.salt), let keyData = Data(base64Encoded: s.key) else {
                throw Backup.Failure.notABackup
            }
            let folder = URL(fileURLWithPath: s.folder, isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let data = try Backup.exportEncrypted(records, key: SymmetricKey(data: keyData), salt: salt,
                                                  iterations: s.iterations)
            let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = "yyyy-MM-dd HHmmss"
            // Several changes in one second each get their own file: "… 120000", "… 120000-2", …
            let base = "\(filePrefix)\(f.string(from: now))"
            var url = folder.appendingPathComponent("\(base).\(fileExtension)")
            var n = 2
            while FileManager.default.fileExists(atPath: url.path) {
                url = folder.appendingPathComponent("\(base)-\(n).\(fileExtension)"); n += 1
            }
            try data.write(to: url, options: .atomic)
            // Read it back: a backup that can't be opened isn't a backup.
            let check = try Backup.importEncrypted(key: SymmetricKey(data: keyData), Data(contentsOf: url))
            guard check.count == records.count else { throw Backup.Failure.notABackup }
            try prune(folder: folder, keep: s.keep)
            s.lastBackupAt = nowISO(); s.lastFingerprint = fp; s.lastError = ""
            try save(s, dataDir)
            return .written(url)
        } catch {
            s.lastError = error.localizedDescription
            try? save(s, dataDir)
            throw error
        }
    }

    public static func autoBackups(in folder: URL) -> [URL] {
        let items = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        return items.filter { $0.lastPathComponent.hasPrefix(filePrefix) && $0.pathExtension == fileExtension }
            .sorted { a, b in   // newest first: by date in the name, then by -2, -3 suffix
                let (da, na) = sortKey(a), (db, nb) = sortKey(b)
                return da != db ? da > db : na > nb
            }
    }

    static func sortKey(_ url: URL) -> (String, Int) {
        let stem = url.deletingPathExtension().lastPathComponent.dropFirst(filePrefix.count)
        let parts = stem.split(separator: "-")
        // "yyyy-MM-dd HHmmss" has two dashes; a third part is the -2, -3 suffix.
        if parts.count == 4, let n = Int(parts[3]) { return (parts[0...2].joined(separator: "-"), n) }
        return (String(stem), 1)
    }

    static func prune(folder: URL, keep: Int) throws {
        for old in autoBackups(in: folder).dropFirst(max(keep, 1)) {
            try FileManager.default.removeItem(at: old)
        }
    }
}

extension Backup {
    /// Open a backup with an already-derived key (verification of automatic backups).
    static func importEncrypted(key: SymmetricKey, _ data: Data) throws -> [DeviceRecord] {
        guard let w = try? JSONDecoder().decode(Wrapper.self, from: data), w.format == format,
              let combined = Data(base64Encoded: w.box)
        else { throw Failure.notABackup }
        let plain = try AES.GCM.open(AES.GCM.SealedBox(combined: combined), using: key)
        return try Registry.decoder.decode(Body.self, from: plain).devices
    }
}
