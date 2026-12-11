import Foundation
import Testing
@testable import WemoKit

@Suite("Automatic backups")
struct AutoBackupTests {
    func enable(_ h: Harness, keep: Int = 10) throws -> URL {
        let folder = h.dir.appendingPathComponent("Backups")
        var s = try AutoBackup.makeSettings(password: "backup-pass-1", folder: folder)
        s.keep = keep
        try AutoBackup.save(s, h.dir)
        return folder
    }

    @Test func offByDefault() async throws {
        let h = try Harness()
        _ = try await h.engine.scan()
        #expect(AutoBackup.load(h.dir) == nil)
        #expect(!FileManager.default.fileExists(atPath: h.dir.appendingPathComponent("Backups").path))
    }

    @Test func backsUpOnImportantChangesOnly() async throws {
        let h = try Harness()
        let folder = try enable(h)
        _ = try await h.engine.scan(timeout: 0)  // new devices: backup #1
        #expect(AutoBackup.autoBackups(in: folder).count == 1)

        _ = try await h.engine.scan(timeout: 0)  // nothing important changed
        #expect(AutoBackup.autoBackups(in: folder).count == 1)

        let id = try h.reload().records[0].id
        _ = try await h.engine.setPower(id, on: true)  // switching isn't "important"
        #expect(AutoBackup.autoBackups(in: folder).count == 1)

        _ = try await h.engine.setUserFields(id, name: "Guest Room Lights", room: "Guest Room")
        let files = AutoBackup.autoBackups(in: folder)
        #expect(files.count >= 2)

        // The newest backup opens with the PASSWORD (as on another Mac) and has the rename.
        let restored = try Backup.importEncrypted(Data(contentsOf: files[0]), password: "backup-pass-1")
        #expect(restored.first { $0.id == id }?.name == "Guest Room Lights")
        #expect(throws: Backup.Failure.wrongPassword) {
            try Backup.importEncrypted(Data(contentsOf: files[0]), password: "wrong-pass-1")
        }
    }

    @Test func passwordIsNeverStoredAndFilesAreEncrypted() async throws {
        let h = try Harness()
        let folder = try enable(h)
        _ = try await h.engine.scan(timeout: 0)
        let id = try h.reload().records[0].id
        _ = try await h.engine.fetchCode(id)
        let settings = try String(contentsOf: AutoBackup.settingsURL(h.dir), encoding: .utf8)
        #expect(!settings.contains("backup-pass-1"))
        let perms = try FileManager.default.attributesOfItem(atPath: AutoBackup.settingsURL(h.dir).path)[.posixPermissions] as? Int
        #expect(perms == 0o600)
        for f in AutoBackup.autoBackups(in: folder) {
            let text = try String(contentsOf: f, encoding: .utf8)
            #expect(!text.contains("111-22-333") && !text.contains("X-HM://"))
        }
        let log = try String(contentsOf: h.logURL, encoding: .utf8)
        #expect(log.contains("Automatic backup saved") && !log.contains("111-22-333"))
    }

    @Test func keepsOnlyNewestAndLeavesOtherFilesAlone() throws {
        let h = try Harness()
        let folder = try enable(h, keep: 3)
        let manual = folder.appendingPathComponent("Wemo Backup 2026-01-01.wemobackup")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("mine".utf8).write(to: manual)
        var records = [DeviceRecord]()
        for i in 0..<6 {
            var r = DeviceRecord(id: "d\(i)"); r.name = "Device \(i)"
            records.append(r)
            _ = try AutoBackup.run(records, dataDir: h.dir, now: Date(timeIntervalSince1970: 1_800_000_000 + Double(i * 60)))
        }
        let kept = AutoBackup.autoBackups(in: folder)
        #expect(kept.count == 3)
        #expect(try Backup.importEncrypted(Data(contentsOf: kept[0]), password: "backup-pass-1").count == 6)
        #expect(FileManager.default.fileExists(atPath: manual.path))  // never touched
    }

    @Test func failureIsReportedNotFatal() async throws {
        let h = try Harness()
        // A "folder" that is actually a file can't hold backups.
        let blocker = h.dir.appendingPathComponent("NotAFolder")
        try Data().write(to: blocker)
        try AutoBackup.save(AutoBackup.makeSettings(password: "backup-pass-1", folder: blocker), h.dir)
        let result = try await h.engine.scan(timeout: 0)  // the scan itself still succeeds
        #expect(result.found.count == 4)
        let lastError = AutoBackup.load(h.dir)?.lastError ?? ""
        #expect(!lastError.isEmpty)
        #expect(try String(contentsOf: h.logURL, encoding: .utf8).contains("Automatic backup failed"))
    }
}
