import Foundation
import Testing
@testable import WemoKit

@Suite("Saved list: merge, dedupe, codes, control, backups")
struct RegistryTests {
    // MARK: scans and merging

    @Test func firstScanOnEmptyRegistry() async throws {
        let h = try Harness()
        let r = try await h.engine.scan()
        #expect(r.found.count == 4 && r.new.count == 4 && r.offline.isEmpty)
        #expect(try h.reload().records.count == 4)
        let types = Dictionary(uniqueKeysWithValues: try h.reload().records.map { ($0.reportedName, $0.deviceType) })
        #expect(types == ["Wemo Dimmer": "dimmer", "Wemo Light Switch 3-Way": "3-way switch",
                          "Kitchen Lights": "light switch", "Plant Light": "plug"])
    }

    @Test func rescanNeverDuplicatesAndTracksIPChange() async throws {
        let h = try Harness()
        _ = try await h.engine.scan()
        h.backend.devices[0].ip = "192.168.1.200"
        h.backend.devices[0].name = "Renamed On Device"
        let r = try await h.engine.scan()
        #expect(r.new.isEmpty)
        let reg = try h.reload()
        #expect(reg.records.count == 4)
        let d = reg.findMatch(mac: "24F5A2000001")!
        #expect(d.lastIp == "192.168.1.200" && d.reportedName == "Renamed On Device" && d.name == "Wemo Dimmer")
    }

    @Test func matchByMACThenSerialThenUDN() async throws {
        let h = try Harness()
        var snap = try await ownerDevices()[0].snapshot()
        let reg = try h.reload()
        let (first, created) = reg.upsert(snap)
        #expect(created)
        snap.mac = ""
        #expect(reg.upsert(snap).0.id == first.id)
        snap.serial = ""
        #expect(reg.upsert(snap).0.id == first.id)
        #expect(reg.records.count == 1 && reg.records[0].mac == "24F5A2000001")
    }

    @Test func missingDevicesGoOfflineNotDeleted() async throws {
        let h = try Harness()
        _ = try await h.engine.scan()
        let plug = await h.id(mac: "24F5A2000004")
        _ = try await h.engine.fetchCode(plug)
        h.backend.devices.removeLast()
        let r = try await h.engine.scan()
        let rec = try h.reload().get(plug)
        #expect(!rec.online && rec.homekitCode == "444-55-666")
        #expect(r.offline.map(\.id) == [plug])
        await #expect(throws: WemoError.self) { try await h.engine.setPower(plug, on: true) }
    }

    @Test func probeFindsDeviceMissedByDiscovery() async throws {
        let h = try Harness()
        _ = try await h.engine.scan()
        let plug = h.backend.devices.removeLast()
        h.backend.probeOnly = [plug]
        let r = try await h.engine.scan()
        #expect(r.found.count == 4 && r.offline.isEmpty)
    }

    @Test func deviceFailingMidScanIsReportedNotFatal() async throws {
        let devs = ownerDevices()
        devs[1].failSnapshot = true
        let h = try Harness(devs)
        let r = try await h.engine.scan()
        #expect(r.found.count == 3 && !r.errors.isEmpty)
    }

    @Test func duplicateNamesAreSeparateDevices() async throws {
        let devs = ownerDevices()
        devs[1].name = "Wemo Light Switch"; devs[2].name = "Wemo Light Switch"
        let h = try Harness(devs)
        _ = try await h.engine.scan()
        #expect(try h.reload().records.count == 4)
    }

    @Test func dedupeOnLoad() async throws {
        let h = try Harness()
        let snap = try await ownerDevices()[0].snapshot()
        let reg = try h.reload()
        reg.upsert(snap)
        var twin = DeviceRecord(id: "dupe"); twin.mac = snap.mac; twin.room = "Hall"
        reg.append(twin)
        try reg.save()
        let back = try h.reload()
        #expect(back.records.count == 1 && back.records[0].room == "Hall")
    }

    // MARK: codes

    @Test func fetchCodeSavesWithProvenanceAndPayload() async throws {
        let h = try Harness()
        _ = try await h.engine.scan()
        let id = await h.id(mac: "24F5A2000001")
        #expect(try await h.engine.fetchCode(id).status == .saved)
        let rec = try h.reload().get(id)
        #expect(rec.homekitCode == "111-22-333" && rec.homekitCategory == "Lightbulb")
        #expect(rec.codeSource["mac"] == "24F5A2000001" && !rec.codeRetrievedAt.isEmpty)
        #expect(try await h.engine.fetchCode(id).status == .unchanged)
    }

    @Test func emptyCodeNeverOverwritesSavedCode() async throws {
        let h = try Harness()
        _ = try await h.engine.scan()
        let id = await h.id(mac: "24F5A2000002")
        _ = try await h.engine.fetchCode(id)
        h.backend.devices[1].code = nil
        #expect(try await h.engine.fetchCode(id).status == .noCode)
        #expect(try h.reload().get(id).homekitCode == "222-33-444")
    }

    @Test func differentCodeNeedsConfirmation() async throws {
        let h = try Harness()
        _ = try await h.engine.scan()
        let id = await h.id(mac: "24F5A2000002")
        _ = try await h.engine.fetchCode(id)
        h.backend.devices[1].code = "999-88-777"; h.backend.devices[1].payload = nil
        #expect(try await h.engine.fetchCode(id).status == .conflict)
        #expect(try h.reload().get(id).homekitCode == "222-33-444")
        #expect(try await h.engine.fetchCode(id, overwrite: true).status == .saved)
        #expect(try h.reload().get(id).homekitCode == "999-88-777")
    }

    @Test func codeFromAnotherDeviceIsRefused() async throws {
        let h = try Harness()
        _ = try await h.engine.scan()
        let id = await h.id(mac: "24F5A2000001")
        let other = HomeKitRead(code: "555-55-555", payload: nil, source: "x", mac: "24F5A2000009", serial: "OTHER", udn: "uuid:Socket-1_0-OTHER")
        #expect(try await h.engine.withRegistry { try $0.saveCode(id, other) }.status == .identityMismatch)
        #expect(try await h.engine.withRegistry { try $0.get(id) }.homekitCode.isEmpty)
    }

    @Test func deviceWithoutCodeIsKeptAndExplained() async throws {
        let old = MockDevice("Old Plug", udn: "uuid:Socket-1_0-OLD", mac: "24F5A2000010", serial: "OLD",
                             ip: "192.168.1.90", modelName: "Socket", code: nil)
        let h = try Harness([old])
        _ = try await h.engine.scan()
        let id = await h.engine.records[0].id
        #expect(try await h.engine.fetchCode(id).status == .noCode)
        let rec = try h.reload().get(id)
        #expect(rec.codeStatus == "not available" && rec.codeNote.contains("HomeKit"))
    }

    @Test func mismatchedPayloadIsDropped() async throws {
        let devs = ownerDevices()
        devs[0].payload = encodePayload("000-00-001", category: 5)
        let h = try Harness(devs)
        _ = try await h.engine.scan()
        let id = await h.id(mac: "24F5A2000001")
        _ = try await h.engine.fetchCode(id)
        let rec = try h.reload().get(id)
        #expect(rec.homekitCode == "111-22-333" && rec.homekitPayload.isEmpty)
    }

    // MARK: control

    @Test func powerAndBrightnessAreReadBack() async throws {
        let h = try Harness()
        _ = try await h.engine.scan()
        let id = await h.id(mac: "24F5A2000001")
        #expect(try await h.engine.setBrightness(id, level: 35).lastBrightness == 35)
        #expect(try await h.engine.setPower(id, on: false).lastState == 0)
        h.backend.devices[0].ignoreCommands = true  // the device ignores us: don't pretend it worked
        #expect(try await h.engine.setPower(id, on: true).lastState == 0)
        let plug = await h.id(mac: "24F5A2000004")
        await #expect(throws: WemoError.self) { try await h.engine.setBrightness(plug, level: 50) }
    }

    @Test func userFieldsSurviveRescan() async throws {
        let h = try Harness()
        _ = try await h.engine.scan()
        let id = await h.id(mac: "24F5A2000002")
        _ = try await h.engine.setUserFields(id, name: "Hall 3-way", room: "Hallway", notes: "by stairs", paired: "yes")
        _ = try await h.engine.scan()
        let r = try h.reload().get(id)
        #expect([r.name, r.room, r.notes, r.pairedInHome] == ["Hall 3-way", "Hallway", "by stairs", "yes"])
        await #expect(throws: RegistryError.self) { try await h.engine.setUserFields(id, paired: "maybe") }
    }

    // MARK: files

    @Test func corruptRegistryIsPreservedNotWiped() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("wemo-corrupt-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("registry.json")
        try Data("{ this is not json".utf8).write(to: url)
        do {
            _ = try Registry(url: url)
            Issue.record("expected corrupt error")
        } catch RegistryError.corrupt(_, let copy, _) {
            #expect(try String(contentsOf: url, encoding: .utf8) == "{ this is not json")
            #expect(try String(contentsOf: copy, encoding: .utf8) == "{ this is not json")
        }
    }

    @Test func readsThePhase1PythonFile() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("wemo-py-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("registry.json")
        let py = #"{"schema": 1, "app": "wemo-manager", "saved_at": "2026-12-10T23:34:00-08:00", "devices": [{"id": "abc", "name": "Wemo Dimmer", "reported_name": "Wemo Dimmer", "room": "", "device_type": "dimmer", "pywemo_class": "DimmerLongPress", "mac": "24F5A20000B2", "last_ip": "192.168.50.11", "last_port": 49153, "homekit_code": "123-45-678", "code_source": {"mac": "24F5A20000B2", "via": "GetHKSetupInfo+setup.xml"}, "paired_in_home": "unknown", "online": true, "last_state": 1, "last_brightness": 46, "future_field": 7}]}"#
        try Data(py.utf8).write(to: url)
        let reg = try Registry(url: url)
        let r = reg.records[0]
        #expect(r.homekitCode == "123-45-678" && r.lastIp == "192.168.50.11" && r.lastBrightness == 46)
        #expect(r.codeSource["via"] == "GetHKSetupInfo+setup.xml" && r.pywemoClass == "DimmerLongPress")
        try reg.save()
        let text = try String(contentsOf: url, encoding: .utf8)
        #expect(text.contains("\"homekit_code\"") && text.contains("\"last_ip\""))
    }

    @Test func saveKeepsPreviousVersionAndIsPrivate() async throws {
        let h = try Harness()
        _ = try await h.engine.scan()
        _ = try await h.engine.scan()
        #expect(FileManager.default.fileExists(atPath: h.registryURL.path + ".bak"))
        let perms = try FileManager.default.attributesOfItem(atPath: h.registryURL.path)[.posixPermissions] as! Int
        #expect(perms == 0o600)
    }

    // MARK: backups

    func filledHarness() async throws -> Harness {
        let h = try Harness()
        _ = try await h.engine.scan()
        for r in await h.engine.records { _ = try await h.engine.fetchCode(r.id) }
        return h
    }

    @Test func encryptedRoundTripAndWrongPassword() async throws {
        let h = try await filledHarness()
        let records = await h.engine.records
        let blob = try Backup.exportEncrypted(records, password: "correct horse", iterations: 1000)
        let text = String(decoding: blob, as: UTF8.self)
        #expect(!text.contains("111-22-333") && !text.contains("Wemo Dimmer"))
        let back = try Backup.importEncrypted(blob, password: "correct horse")
        #expect(Set(back.map(\.homekitCode)) == ["111-22-333", "222-33-444", "333-44-555", "444-55-666"])
        #expect(throws: Backup.Failure.wrongPassword) { try Backup.importEncrypted(blob, password: "wrong password") }
        #expect(throws: Backup.Failure.notABackup) { try Backup.importEncrypted(Data("nope".utf8), password: "whatever1") }
        #expect(throws: Backup.Failure.shortPassword) { try Backup.exportEncrypted([], password: "short") }
    }

    @Test func fullStrengthKeyDerivationWorks() throws {
        let blob = try Backup.exportEncrypted([DeviceRecord(id: "x")], password: "correct horse")
        #expect(try Backup.importEncrypted(blob, password: "correct horse").map(\.id) == ["x"])
    }

    @Test func importIntoEmptyRegistryRestoresEverything() async throws {
        let h = try await filledHarness()
        let blob = try Backup.exportEncrypted(await h.engine.records, password: "correct horse", iterations: 1000)
        let fresh = try Registry(url: h.dir.appendingPathComponent("other.json"))
        let plan = Backup.planImport(into: fresh, try Backup.importEncrypted(blob, password: "correct horse"))
        #expect(plan.new.count == 4)
        try Backup.applyImport(plan, to: fresh, overwrite: false)
        #expect(try Registry(url: h.dir.appendingPathComponent("other.json")).records.count == 4)
    }

    @Test func importWarnsAndDoesNotOverwriteWithoutConfirmation() async throws {
        let h = try Harness()
        _ = try await h.engine.scan()
        let id = await h.id(mac: "24F5A2000001")
        _ = try await h.engine.setUserFields(id, room: "Living room")
        var backup = await h.engine.records
        let i = backup.firstIndex { $0.id == id }!
        backup[i].room = "Den"; backup[i].homekitCode = "111-22-333"; backup[i].notes = "from backup"
        let reg = try h.reload()
        let plan = Backup.planImport(into: reg, backup)
        #expect(plan.conflicts.count == 1 && plan.new.isEmpty && plan.conflicts[0].fields.contains("room"))
        try Backup.applyImport(plan, to: reg, overwrite: false)
        var r = try reg.get(id)
        #expect(r.room == "Living room")
        #expect(r.homekitCode == "111-22-333" && r.notes == "from backup")
        try Backup.applyImport(Backup.planImport(into: reg, backup), to: reg, overwrite: true)
        r = try reg.get(id)
        #expect(r.room == "Den" && reg.records.count == 4)
    }

    @Test func printableSheetIsLabelledSensitive() async throws {
        let h = try await filledHarness()
        let page = Backup.printableHTML(await h.engine.records)
        #expect(page.contains("SENSITIVE") && page.contains("111-22-333"))
    }

    // MARK: activity log

    @Test func activityLogNeverContainsCodes() async throws {
        let h = try await filledHarness()
        h.engine.activity.add("oops", "code 123-45-678 or 12345678 X-HM://ABCDEFGHI1234")
        let text = try String(contentsOf: h.logURL, encoding: .utf8)
        for s in ["111-22-333", "222-33-444", "123-45-678", "12345678", "X-HM://"] { #expect(!text.contains(s)) }
        #expect(ActivityLog.scrub("192.168.50.11 port 49153") == "192.168.50.11 port 49153")
    }
}
