import AppKit
import Foundation
import Observation
import WemoKit

enum SidebarItem: Hashable {
    case device(String)
    case backup
    case activity
    case help
}

struct Banner: Identifiable, Equatable {
    enum Style { case success, info, warning, error }
    let id = UUID()
    var text: String
    var style: Style
}

/// Everything the UI shows, and every action the UI can take. All device work
/// goes through the WemoKit `Engine`, which verifies results itself.
@MainActor @Observable
final class AppModel {
    private(set) var engine: Engine?
    private(set) var startupError: String?
    private(set) var records: [DeviceRecord] = []
    var selection: SidebarItem?
    private(set) var isScanning = false
    private(set) var lastScan: Date?
    private(set) var busy: Set<String> = []
    var banner: Banner?
    var searchText = ""
    var showAddDevice = false
    var addToHomeDeviceID: String?
    private var bannerTask: Task<Void, Never>?

    init() {
        do { engine = try Engine.live() } catch { startupError = error.localizedDescription }
    }

    var registryPath: String { Paths.registry.path }

    // MARK: derived data

    var filtered: [DeviceRecord] {
        let q = searchText.trimmingCharacters(in: .whitespaces).lowercased()
        guard !q.isEmpty else { return records }
        return records.filter {
            [$0.label, $0.room, $0.deviceType, $0.modelName, $0.lastIp, formatMAC($0.mac)]
                .contains { $0.lowercased().contains(q) }
        }
    }

    /// Devices grouped by room, rooms sorted, "No room" last.
    var grouped: [(room: String, devices: [DeviceRecord])] {
        let groups = Dictionary(grouping: filtered) { $0.room }
        return groups.keys.sorted { a, b in
            if a.isEmpty != b.isEmpty { return !a.isEmpty }
            return a.localizedCaseInsensitiveCompare(b) == .orderedAscending
        }.map { room in
            (room.isEmpty ? "No room" : room,
             groups[room]!.sorted { $0.label.localizedCaseInsensitiveCompare($1.label) == .orderedAscending })
        }
    }

    var rooms: [String] { Array(Set(records.map(\.room).filter { !$0.isEmpty })).sorted() }

    func record(_ id: String) -> DeviceRecord? { records.first { $0.id == id } }

    // MARK: lifecycle

    func start() async {
        await reload()
        if selection == nil, let first = grouped.first?.devices.first { selection = .device(first.id) }
        await scan(quiet: true)  // discovery is read-only, so it is safe to run on launch
    }

    func reload() async {
        guard let engine else { return }
        records = await engine.records
        autoBackupSettings = AutoBackup.load()
    }

    // MARK: automatic backups

    var autoBackupSettings: AutoBackupSettings? = AutoBackup.load()

    /// The suggested place: iCloud Drive if it's set up (so backups leave this Mac), else Documents.
    static var suggestedBackupFolder: URL {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let icloud = home.appendingPathComponent("Library/Mobile Documents/com~apple~CloudDocs")
        let base = FileManager.default.fileExists(atPath: icloud.path) ? icloud : home.appendingPathComponent("Documents")
        return base.appendingPathComponent("\(Brand.appName) Backups", isDirectory: true)
    }

    /// Turn on, then make the first backup straight away.
    func enableAutoBackup(password: String, folder: URL) async -> Bool {
        guard let engine else { return false }
        do {
            // Deriving the key is deliberately slow; keep it off the main thread.
            let settings = try await Task.detached { try AutoBackup.makeSettings(password: password, folder: folder) }.value
            try AutoBackup.save(settings)
            engine.activity.add("Automatic backups turned on", folder.path)
            let result = await engine.autoBackup(force: true)
            await reload()
            if case .written = result {
                show("Automatic backups are on. First backup saved and verified.", .success)
                return true
            }
            show("Automatic backups are on, but the first backup failed: \(autoBackupSettings?.lastError ?? "unknown error")", .error)
            return true
        } catch {
            show(error.localizedDescription, .error)
            return false
        }
    }

    func backUpNow() async {
        guard let engine else { return }
        let result = await engine.autoBackup(force: true)
        await reload()
        if case .written = result { show("Backup saved and verified.", .success) }
        else { show("Backup failed: \(autoBackupSettings?.lastError ?? "unknown error")", .error) }
    }

    func disableAutoBackup() async {
        guard let engine else { return }
        do {
            try AutoBackup.disable()
            engine.activity.add("Automatic backups turned off", "existing backup files kept")
            await reload()
            show("Automatic backups are off. Existing backup files were kept.", .info)
        } catch { show(error.localizedDescription, .error) }
    }

    // MARK: scanning

    func scan(quiet: Bool = false) async {
        guard let engine, !isScanning else { return }
        isScanning = true
        defer { isScanning = false }
        do {
            let r = try await engine.scan(timeout: 8)
            _ = try? await engine.checkHomeStatus(seconds: 3)
            // Read codes for newly found devices right away (read-only), so nothing is lost.
            for rec in r.new { _ = try? await engine.fetchCode(rec.id) }
            await reload()
            lastScan = Date()
            if selection == nil, let first = grouped.first?.devices.first { selection = .device(first.id) }
            if r.found.isEmpty, !records.isEmpty {
                show("Couldn't reach any devices. If macOS asked about Local Network access, click Allow (or turn on \(Brand.appName) in System Settings › Privacy & Security › Local Network), then scan again.", .warning)
            } else if !r.errors.isEmpty {
                show(r.errors.joined(separator: " "), .warning)
            } else if !r.new.isEmpty {
                show("Found \(r.new.count) new device\(r.new.count == 1 ? "" : "s") and saved \(r.new.count == 1 ? "its" : "their") HomeKit code\(r.new.count == 1 ? "" : "s").", .success)
            } else if !quiet {
                let off = r.offline.count
                show("Found \(r.found.count) device\(r.found.count == 1 ? "" : "s")" + (off > 0 ? ", \(off) not responding." : "."), off > 0 ? .warning : .success)
            }
        } catch {
            show(error.localizedDescription, .error)
        }
    }

    // MARK: per-device actions

    private func perform(_ id: String, _ action: @escaping (Engine) async throws -> Void) async {
        guard let engine, !busy.contains(id) else { return }
        busy.insert(id)
        defer { busy.remove(id) }
        do { try await action(engine) } catch { show(error.localizedDescription, .error) }
        await reload()
    }

    func setPower(_ id: String, on: Bool) async {
        await perform(id) { engine in
            let r = try await engine.setPower(id, on: on)
            if r.lastState != (on ? 1 : 0) {
                await MainActor.run { self.show("\(r.label) didn't confirm the change. It reports \(r.lastState == 1 ? "on" : "off").", .warning) }
            }
        }
    }

    func setBrightness(_ id: String, level: Int) async {
        await perform(id) { engine in
            let r = try await engine.setBrightness(id, level: level)
            if r.lastBrightness != level {
                await MainActor.run { self.show("\(r.label) reports \(r.lastBrightness.map { "\($0)%" } ?? "an unknown level").", .warning) }
            }
        }
    }

    func refresh(_ id: String) async {
        await perform(id) { _ = try await $0.refresh(id) }
    }

    func identify(_ id: String) async {
        await perform(id) { engine in
            let r = try await engine.identify(id)
            await MainActor.run { self.show("Did a light blink? That was \(r.label).", .info) }
        }
    }

    func fetchCode(_ id: String, overwrite: Bool = false) async -> CodeSaveResult? {
        guard let engine else { return nil }
        busy.insert(id)
        defer { busy.remove(id) }
        do {
            let r = try await engine.fetchCode(id, overwrite: overwrite)
            await reload()
            switch r.status {
            case .saved: show("HomeKit code saved.", .success)
            case .unchanged: show("Code checked. It matches the saved code.", .success)
            case .conflict: break  // the view asks for confirmation
            default: show(r.message, .warning)
            }
            return r
        } catch {
            show(error.localizedDescription, .error)
            return nil
        }
    }

    func saveDetails(_ id: String, name: String, room: String, notes: String, paired: String?) async {
        await perform(id) { _ = try await $0.setUserFields(id, name: name, room: room, notes: notes, paired: paired) }
        show("Saved.", .success)
    }

    func remove(_ id: String) async {
        guard let engine else { return }
        do {
            try await engine.remove(id)
            selection = nil
            await reload()
            show("Removed from your saved list. A copy of the previous list is in registry.json.bak.", .info)
        } catch { show(error.localizedDescription, .error) }
    }

    func checkHomeStatus() async -> Bool {
        guard let engine else { return false }
        _ = try? await engine.checkHomeStatus(seconds: 3)
        await reload()
        return true
    }

    // MARK: backups

    func exportEncrypted(password: String, to url: URL) async {
        guard let engine else { return }
        do {
            let data = try await engine.exportEncrypted(password: password)
            try data.write(to: url, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            // Prove the file is readable with this password before saying it worked.
            _ = try Backup.importEncrypted(try Data(contentsOf: url), password: password)
            show("Encrypted backup saved and verified.", .success)
        } catch { show(error.localizedDescription, .error) }
    }

    func planImport(_ data: Data, password: String) async throws -> Backup.ImportPlan {
        guard let engine else { throw RegistryError.invalidValue("The saved list is not available.") }
        return try await engine.planImport(data, password: password)
    }

    func applyImport(_ plan: Backup.ImportPlan, overwrite: Bool) async {
        guard let engine else { return }
        do {
            try await engine.applyImport(plan, overwrite: overwrite)
            await reload()
            show("Backup restored.", .success)
        } catch { show(error.localizedDescription, .error) }
    }

    func activity() -> [ActivityLog.Entry] { engine?.activity.recent(limit: 300) ?? [] }

    // MARK: banners

    func show(_ text: String, _ style: Banner.Style) {
        banner = Banner(text: text, style: style)
        bannerTask?.cancel()
        bannerTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(style == .error ? 8 : 4))
            if !Task.isCancelled { self?.banner = nil }
        }
    }
}

/// Copies a code to the clipboard and clears it again after 90 seconds,
/// unless something else was copied in the meantime.
@MainActor
enum SecureClipboard {
    static func copy(_ text: String) {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(text, forType: .string)
        let stamp = pb.changeCount
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(90))
            if NSPasteboard.general.changeCount == stamp { NSPasteboard.general.clearContents() }
        }
    }
}
