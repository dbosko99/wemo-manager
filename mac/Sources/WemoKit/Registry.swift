import Foundation

/// Where Wemo Manager keeps its data: ~/WemoManager, or $WEMO_MANAGER_HOME.
public enum Paths {
    public static func dataDir() -> URL {
        let env = ProcessInfo.processInfo.environment["WEMO_MANAGER_HOME"]
        let dir = env.map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath) }
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("WemoManager")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
        return dir
    }
    public static var registry: URL { dataDir().appendingPathComponent("registry.json") }
    public static var activityLog: URL { dataDir().appendingPathComponent("activity.log") }
}

public enum RegistryError: LocalizedError {
    case corrupt(path: URL, copy: URL, reason: String)
    case readBackFailed
    case notFound(String)
    case invalidValue(String)

    public var errorDescription: String? {
        switch self {
        case let .corrupt(path, copy, reason):
            return "The saved list \(path.path) could not be read (\(reason)). An untouched copy was saved as \(copy.lastPathComponent). Nothing was deleted. The previous good version, if any, is \(path.lastPathComponent).bak."
        case .readBackFailed: return "The saved list was written but did not read back correctly."
        case .notFound: return "That device is not in the saved list."
        case .invalidValue(let m): return m
        }
    }
}

public struct CodeSaveResult: Sendable, Equatable {
    public enum Status: String, Sendable { case saved, unchanged, conflict, identityMismatch = "identity mismatch", noCode = "no code", error }
    public var status: Status
    public var message: String
}

/// The saved device list: one JSON file, same format as the Phase 1 Python version.
///
/// Rules: re-scans merge (MAC, then serial, then UDN) and never duplicate;
/// devices not found go offline but stay; a saved code is never replaced by an
/// empty one, nor by a different one without `overwrite: true`; a code is only
/// saved to the record whose identity matches the device it came from; saves
/// are atomic, keep a .bak, and are read back; a corrupt file is copied aside,
/// never silently replaced.
public final class Registry {
    public let url: URL
    public private(set) var records: [DeviceRecord] = []


    public init(url: URL) throws {
        self.url = url
        try load()
    }

    static var encoder: JSONEncoder {
        let e = JSONEncoder()
        e.keyEncodingStrategy = .convertToSnakeCase
        e.outputFormatting = [.prettyPrinted, .withoutEscapingSlashes]
        return e
    }
    static var decoder: JSONDecoder {
        let d = JSONDecoder()
        d.keyDecodingStrategy = .convertFromSnakeCase
        return d
    }

    struct FileFormat: Codable {
        var schema: Int = 1
        var app: String = "wemo-manager"
        var savedAt: String = ""
        var devices: [DeviceRecord]
    }

    public func load() throws {
        guard FileManager.default.fileExists(atPath: url.path) else { records = []; return }
        let data = try Data(contentsOf: url)
        do {
            records = try Self.decoder.decode(FileFormat.self, from: data).devices
        } catch {
            let stamp = nowISO().replacingOccurrences(of: ":", with: "")
            let copy = url.deletingLastPathComponent().appendingPathComponent("registry.corrupt-\(stamp).json")
            try? FileManager.default.copyItem(at: url, to: copy)
            throw RegistryError.corrupt(path: url, copy: copy, reason: "\(error)")
        }
        dedupe()
    }

    public func save() throws {
        let file = FileFormat(savedAt: nowISO(), devices: records)
        let data = try Self.encoder.encode(file)
        let fm = FileManager.default
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if fm.fileExists(atPath: url.path) {
            let bak = url.appendingPathExtension("bak")
            try? fm.removeItem(at: bak)
            try fm.copyItem(at: url, to: bak)
            try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: bak.path)
        }
        try data.write(to: url, options: [.atomic])  // temp file + rename
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        // Read back: the save only counts if the file says what we wrote.
        let check = try Self.decoder.decode(FileFormat.self, from: Data(contentsOf: url))
        guard check.devices == records else { throw RegistryError.readBackFailed }
    }

    // MARK: lookups

    public func get(_ id: String) throws -> DeviceRecord {
        guard let r = records.first(where: { $0.id == id }) else { throw RegistryError.notFound(id) }
        return r
    }

    func index(_ id: String) throws -> Int {
        guard let i = records.firstIndex(where: { $0.id == id }) else { throw RegistryError.notFound(id) }
        return i
    }

    /// MAC first, then serial, then UDN.
    public func findMatch(mac: String = "", serial: String = "", udn: String = "") -> DeviceRecord? {
        let mac = normalizeMAC(mac)
        if !mac.isEmpty, let r = records.first(where: { $0.mac == mac }) { return r }
        if !serial.isEmpty, let r = records.first(where: { $0.serial == serial }) { return r }
        if !udn.isEmpty, let r = records.first(where: { $0.udn == udn }) { return r }
        return nil
    }

    // MARK: scans

    /// Merge a scanned device in. Returns the record and whether it is new.
    @discardableResult
    public func upsert(_ snap: Snapshot, seenAt: String = nowISO()) -> (DeviceRecord, Bool) {
        let mac = normalizeMAC(snap.mac)
        var created = false
        let i: Int
        if let existing = findMatch(mac: mac, serial: snap.serial, udn: snap.udn),
           let idx = records.firstIndex(where: { $0.id == existing.id }) {
            i = idx
        } else {
            var r = DeviceRecord(id: String(UUID().uuidString.lowercased().replacingOccurrences(of: "-", with: "").prefix(10)))
            r.firstSeen = seenAt
            records.append(r)
            i = records.count - 1
            created = true
        }
        var r = records[i]
        // Device-reported fields: refresh, but never blank out a known value.
        func fill(_ kp: WritableKeyPath<DeviceRecord, String>, _ v: String) { if !v.isEmpty { r[keyPath: kp] = v } }
        fill(\.reportedName, snap.reportedName); fill(\.modelName, snap.modelName)
        fill(\.modelDescription, snap.modelDescription); fill(\.firmware, snap.firmware)
        fill(\.hwVersion, snap.hwVersion)
        // Identifiers: fill if missing; never silently replace a different one.
        if r.mac.isEmpty { r.mac = mac }
        if r.serial.isEmpty { r.serial = snap.serial }
        if r.udn.isEmpty { r.udn = snap.udn }
        r.deviceType = snap.deviceType
        if r.name.isEmpty { r.name = snap.reportedName }
        if !snap.ip.isEmpty { r.lastIp = snap.ip }
        if snap.port != 0 { r.lastPort = snap.port }
        r.lastSeen = seenAt
        r.online = true
        if let st = snap.state {
            r.lastState = st; r.lastBrightness = snap.brightness; r.lastStateAt = seenAt
        }
        records[i] = r
        return (r, created)
    }

    /// Mark every record not in `found` offline. Nothing is deleted.
    @discardableResult
    public func markOffline(except found: Set<String>) -> [DeviceRecord] {
        for i in records.indices where !found.contains(records[i].id) { records[i].online = false }
        return records.filter { !found.contains($0.id) }
    }

    public func update(_ id: String, _ change: (inout DeviceRecord) -> Void) throws {
        let i = try index(id)
        change(&records[i])
    }

    // MARK: codes

    static func sameIdentity(_ r: DeviceRecord, mac: String, serial: String, udn: String) -> Bool {
        let pairs = [(r.mac, normalizeMAC(mac)), (r.serial, serial), (r.udn, udn)]
            .filter { !$0.0.isEmpty && !$0.1.isEmpty }
        return !pairs.isEmpty && pairs.allSatisfy { $0.0 == $0.1 }
    }

    public func saveCode(_ id: String, _ read: HomeKitRead, overwrite: Bool = false) throws -> CodeSaveResult {
        let i = try index(id)
        var r = records[i]
        guard Self.sameIdentity(r, mac: read.mac, serial: read.serial, udn: read.udn) else {
            return .init(status: .identityMismatch, message: "The device that answered is not the device saved under this entry (MAC/serial/UDN differ). Nothing was saved. Scan again and retry.")
        }
        guard let code = HomeKit.normalize(read.code) else {
            if !r.homekitCode.isEmpty {
                return .init(status: .noCode, message: "The device did not return a code this time. Your saved code was kept.")
            }
            r.codeStatus = "not available"; r.codeNote = read.note
            records[i] = r
            return .init(status: .noCode, message: read.note.isEmpty ? "The device did not return a HomeKit code." : read.note)
        }
        if !r.homekitCode.isEmpty, r.homekitCode != code, !overwrite {
            return .init(status: .conflict, message: "The device returned a different code from the one already saved. Nothing was changed. Confirm to replace the saved code.")
        }
        let unchanged = r.homekitCode == code
        r.homekitCode = code
        if let p = HomeKit.verifiedPayload(read.payload, code: code) {
            r.homekitPayload = read.payload ?? ""; r.homekitCategory = p.categoryName
        } else if !unchanged {
            r.homekitPayload = ""; r.homekitCategory = ""
        }
        r.codeStatus = "saved"; r.codeNote = ""
        r.codeRetrievedAt = nowISO()
        r.codeSource = ["mac": normalizeMAC(read.mac), "serial": read.serial, "udn": read.udn, "via": read.source]
        records[i] = r
        return .init(status: unchanged ? .unchanged : .saved, message: "Code saved.")
    }

    // MARK: user edits

    public func setUserFields(_ id: String, name: String? = nil, room: String? = nil,
                              notes: String? = nil, paired: String? = nil) throws {
        if let paired, !["yes", "no", "unknown"].contains(paired) {
            throw RegistryError.invalidValue("Paired in Apple Home must be yes, no or unknown.")
        }
        try update(id) { r in
            if let name { r.name = name.trimmingCharacters(in: .whitespacesAndNewlines) }
            if let room { r.room = room.trimmingCharacters(in: .whitespacesAndNewlines) }
            if let notes { r.notes = notes.trimmingCharacters(in: .whitespacesAndNewlines) }
            if let paired { r.pairedInHome = paired }
        }
    }

    /// Callers must have asked the user to confirm first.
    @discardableResult
    public func remove(_ id: String) throws -> DeviceRecord {
        let i = try index(id)
        return records.remove(at: i)
    }

    public func append(_ r: DeviceRecord) { records.append(r) }

    // MARK: dedupe

    @discardableResult
    func dedupe() -> Int {
        var kept: [DeviceRecord] = []
        var merged = 0
        for r in records {
            guard let k = kept.firstIndex(where: {
                (!$0.mac.isEmpty && $0.mac == r.mac) || (!$0.serial.isEmpty && $0.serial == r.serial)
                    || (!$0.udn.isEmpty && $0.udn == r.udn)
            }) else { kept.append(r); continue }
            merged += 1
            var t = kept[k]
            for kp in [\DeviceRecord.name, \.reportedName, \.room, \.modelName, \.modelDescription, \.udn,
                       \.mac, \.serial, \.lastIp, \.firmware, \.hwVersion, \.homekitCode, \.homekitPayload,
                       \.homekitCategory, \.codeRetrievedAt, \.notes, \.firstSeen, \.lastSeen] as [WritableKeyPath<DeviceRecord, String>]
            where t[keyPath: kp].isEmpty { t[keyPath: kp] = r[keyPath: kp] }
            if t.pairedInHome == "unknown" { t.pairedInHome = r.pairedInHome }
            if t.codeStatus == "not read" { t.codeStatus = r.codeStatus; t.codeSource = r.codeSource }
            kept[k] = t
        }
        records = kept
        return merged
    }
}

extension Registry {
    /// Update each device's detected Apple Home status from HomeKit advertisements.
    /// Returns the number of devices matched to an advertisement.
    @discardableResult
    public func applyHomeStatus(_ ads: [HAPAdvertisement], checkedAt: String = nowISO()) -> Int {
        var matched = 0
        for i in records.indices {
            let payload = records[i].homekitPayload
            if !payload.isEmpty, let ad = ads.first(where: { $0.matches(payload: payload) }) {
                records[i].homeStatus = ad.isPaired ? "paired" : "not paired"
                records[i].pairedInHome = ad.isPaired ? "yes" : "no"  // detection is the source of truth
                records[i].homeStatusCheckedAt = checkedAt
                matched += 1
            } else if records[i].online, !payload.isEmpty {
                // Online and we know its setup ID, but it isn't advertising HomeKit.
                records[i].homeStatus = "not advertising"
                records[i].homeStatusCheckedAt = checkedAt
            }
        }
        return matched
    }
}
