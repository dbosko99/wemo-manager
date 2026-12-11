import Foundation

/// The core actions, shared by the command line and the app.
///
/// Every action checks its end result instead of trusting a success reply:
/// scans save and re-read the registry, codes are re-read from disk, and
/// on/off/brightness are read back from the device.
public actor Engine {
    let registry: Registry
    public nonisolated let activity: ActivityLog
    let backend: any DeviceBackend
    /// record id -> device handle from the last scan
    var live: [String: any DeviceHandle] = [:]
    /// How long to wait before reading state back after a change.
    var settleDelay: Duration

    public struct ScanResult: Sendable {
        public var found: [DeviceRecord] = []
        public var new: [DeviceRecord] = []
        public var offline: [DeviceRecord] = []
        public var errors: [String] = []
    }

    public init(registry: Registry, backend: any DeviceBackend, activity: ActivityLog,
                settleDelay: Duration = .milliseconds(600)) {
        self.registry = registry
        self.backend = backend
        self.activity = activity
        self.settleDelay = settleDelay
    }

    public static func live() throws -> Engine {
        Engine(registry: try Registry(url: Paths.registry), backend: LiveBackend(),
               activity: ActivityLog(url: Paths.activityLog))
    }

    public var records: [DeviceRecord] { registry.records }

    /// Run a closure against the saved list inside the engine (thread-safe).
    public func withRegistry<T: Sendable>(_ body: (Registry) throws -> T) rethrows -> T { try body(registry) }
    public func isLive(_ id: String) -> Bool { live[id] != nil }

    // MARK: scan

    public func scan(timeout: TimeInterval = 8) async throws -> ScanResult {
        var result = ScanResult()
        activity.add("Scan started", "timeout \(Int(timeout))s")
        var snaps: [(any DeviceHandle, Snapshot)] = []
        for h in await backend.discover(timeout: timeout) {
            do { snaps.append((h, try await h.snapshot())) }
            catch { result.errors.append("A device answered discovery but then stopped responding.") }
        }

        // Saved devices that discovery missed: probe their last IP on ports 49151-49159.
        var seen = Set(snaps.map { $0.1.udn })
        let missing = registry.records.filter { !$0.lastIp.isEmpty && !seen.contains($0.udn) }
        let backend = self.backend
        let probed = await withTaskGroup(of: (any DeviceHandle, Snapshot)?.self) { group in
            for r in missing {
                let ip = r.lastIp
                group.addTask {
                    guard let h = await backend.probe(host: ip), let s = try? await h.snapshot() else { return nil }
                    return (h, s)
                }
            }
            var out: [(any DeviceHandle, Snapshot)] = []
            for await p in group { if let p { out.append(p) } }
            return out
        }
        for p in probed where !seen.contains(p.1.udn) { snaps.append(p); seen.insert(p.1.udn) }

        var foundIDs = Set<String>()
        for (handle, snap) in snaps {
            let (record, created) = registry.upsert(snap)
            foundIDs.insert(record.id)
            live[record.id] = handle
            result.found.append(record)
            if created {
                result.new.append(record)
                activity.add("New device found", "\(record.label) (\(record.deviceType)) at \(snap.ip)")
            }
        }
        result.offline = registry.markOffline(except: foundIDs)
        for r in result.offline { live[r.id] = nil }
        try registry.save()
        autoBackup()
        try registry.load()  // verify what is on disk
        activity.add("Scan finished", "\(result.found.count) found, \(result.new.count) new, \(result.offline.count) saved but not found")
        return result
    }

    func handle(_ id: String) throws -> any DeviceHandle {
        guard let h = live[id] else {
            throw WemoError.offline("This device was not found in the last scan. Scan again first.")
        }
        return h
    }

    // MARK: codes

    public func fetchCode(_ id: String, overwrite: Bool = false) async throws -> CodeSaveResult {
        let label = try registry.get(id).label
        let read = try await handle(id).readHomeKit()
        var result = try registry.saveCode(id, read, overwrite: overwrite)
        if [.saved, .unchanged, .noCode].contains(result.status) {
            try registry.save()
            autoBackup()
            try registry.load()
            if let code = read.code, result.status != .noCode, try registry.get(id).homekitCode != code {
                result = .init(status: .error, message: "The code did not read back from the saved list correctly.")
            }
        }
        activity.add("HomeKit code \(result.status.rawValue)", label)
        return result
    }

    // MARK: onboarding a factory-reset device (setup wizard)

    /// Save a device found on its own setup network, and read its HomeKit code
    /// right away, so the code is safe even if the rest of setup goes wrong.
    public func adoptSetupDevice(_ device: any DeviceHandle, overwriteCode: Bool = false) async throws -> (DeviceRecord, CodeSaveResult) {
        let snap = try await device.snapshot()
        let (record, created) = registry.upsert(snap)
        live[record.id] = device
        try registry.save()
        autoBackup()
        activity.add(created ? "Setup: new device found" : "Setup: known device found", "\(record.label) (\(record.deviceType))")
        let code = try await fetchCode(record.id, overwrite: overwriteCode)
        return (try registry.get(record.id), code)
    }

    /// Look for one saved device on the network (after it joined home Wi-Fi).
    /// Read-only. Returns true once it answers; also re-checks its code.
    public func rediscover(_ id: String, timeout: TimeInterval = 5) async throws -> Bool {
        let target = try registry.get(id)
        var found: (any DeviceHandle, Snapshot)?
        for h in await backend.discover(timeout: timeout) where h.udn == target.udn {
            if let s = try? await h.snapshot() { found = (h, s); break }
        }
        guard let (handle, snap) = found else { return false }
        registry.upsert(snap)
        live[id] = handle
        try registry.save()
        activity.add("Setup: device is on the home network", "\(target.label) at \(snap.ip)")
        return true
    }

    // MARK: Apple Home status (listen-only)

    /// Listen for HomeKit advertisements and update each device's detected status.
    @discardableResult
    public func checkHomeStatus(seconds: Double = 3) async throws -> Int {
        let ads = await backend.homeKitAdvertisements(seconds: seconds)
        let before = registry.records.map(\.homeStatus)
        let matched = registry.applyHomeStatus(ads)
        try registry.save()
        for (old, r) in zip(before, registry.records) where old != r.homeStatus && !r.homeStatus.isEmpty {
            activity.add("Apple Home status: \(r.homeStatus)", r.label)
        }
        return matched
    }

    // MARK: control (only ever called from an explicit user action)

    /// Blink a device so you can see which one it is: toggles it twice and puts
    /// it back the way it was. Only call after the user confirmed.
    public func identify(_ id: String, blinks: Int = 2) async throws -> DeviceRecord {
        let h = try handle(id)
        let original = try await h.readState()
        activity.add("Identify started", try registry.get(id).label)
        for _ in 0..<blinks {
            try await h.setPower(original.state == 0)
            try await Task.sleep(for: .milliseconds(900))
            try await h.setPower(original.state == 1)
            try await Task.sleep(for: .milliseconds(900))
        }
        if let b = original.brightness, original.state == 1 { try? await h.setBrightness(b) }
        try await Task.sleep(for: settleDelay)
        let st = try await h.readState()
        try registry.update(id) { $0.lastState = st.state; $0.lastBrightness = st.brightness; $0.lastStateAt = nowISO() }
        try registry.save()
        let r = try registry.get(id)
        activity.add(st.state == original.state ? "Identify finished" : "Identify finished, state differs",
                     "\(r.label): device now reports \(st.state == 1 ? "on" : "off")")
        return r
    }

    public func refresh(_ id: String) async throws -> DeviceRecord {
        let st = try await handle(id).readState()
        try registry.update(id) {
            $0.lastState = st.state; $0.lastBrightness = st.brightness; $0.lastStateAt = nowISO(); $0.online = true
        }
        try registry.save()
        return try registry.get(id)
    }

    public func setPower(_ id: String, on: Bool) async throws -> DeviceRecord {
        let h = try handle(id)
        try await h.setPower(on)
        try await Task.sleep(for: settleDelay)
        let st = try await h.readState()  // read back, do not assume
        try registry.update(id) { $0.lastState = st.state; $0.lastBrightness = st.brightness; $0.lastStateAt = nowISO() }
        try registry.save()
        let r = try registry.get(id)
        let ok = st.state == (on ? 1 : 0)
        activity.add(ok ? "Turned \(on ? "on" : "off")" : "Power change not confirmed",
                     "\(r.label): device now reports \(st.state == 1 ? "on" : "off")")
        return r
    }

    public func setBrightness(_ id: String, level: Int) async throws -> DeviceRecord {
        guard try registry.get(id).deviceType == DeviceKind.dimmer else { throw WemoError.notADimmer }
        let h = try handle(id)
        try await h.setBrightness(level)
        try await Task.sleep(for: settleDelay)
        let st = try await h.readState()
        try registry.update(id) { $0.lastState = st.state; $0.lastBrightness = st.brightness; $0.lastStateAt = nowISO() }
        try registry.save()
        let r = try registry.get(id)
        activity.add("Brightness set", "\(r.label): device now reports \(st.brightness.map { "\($0)%" } ?? "unknown")")
        return r
    }

    // MARK: user edits and backups

    public func setUserFields(_ id: String, name: String? = nil, room: String? = nil,
                              notes: String? = nil, paired: String? = nil) throws -> DeviceRecord {
        try registry.setUserFields(id, name: name, room: room, notes: notes, paired: paired)
        try registry.save()
        autoBackup()
        let r = try registry.get(id)
        activity.add("Details edited", r.label)
        return r
    }

    /// The caller must have confirmed with the user.
    public func remove(_ id: String) throws {
        let r = try registry.remove(id)
        live[id] = nil
        try registry.save()
        autoBackup()
        activity.add("Device removed from saved list", r.label)
    }

    // MARK: automatic backups

    /// The folder holding this engine's registry (and its auto-backup settings).
    public var dataDir: URL { registry.url.deletingLastPathComponent() }

    /// Back up if something important changed. Never lets a backup problem
    /// break the action that triggered it; failures are logged and shown.
    @discardableResult
    public func autoBackup(force: Bool = false) -> AutoBackup.Result? {
        do {
            let r = try AutoBackup.run(registry.records, dataDir: dataDir, force: force)
            if case .written = r { activity.add("Automatic backup saved", "\(registry.records.count) devices") }
            return r
        } catch {
            activity.add("Automatic backup failed", error.localizedDescription)
            return nil
        }
    }

    public func exportEncrypted(password: String) throws -> Data {
        let data = try Backup.exportEncrypted(registry.records, password: password)
        activity.add("Encrypted backup exported", "\(registry.records.count) devices")
        return data
    }

    public func planImport(_ data: Data, password: String) throws -> Backup.ImportPlan {
        Backup.planImport(into: registry, try Backup.importEncrypted(data, password: password))
    }

    public func applyImport(_ plan: Backup.ImportPlan, overwrite: Bool) throws {
        try Backup.applyImport(plan, to: registry, overwrite: overwrite)
        autoBackup()
        activity.add("Backup restored", plan.summary)
    }
}
