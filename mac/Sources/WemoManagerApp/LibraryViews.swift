import AppKit
import SwiftUI
import UniformTypeIdentifiers
import WemoKit

// MARK: Backup & Export

struct BackupView: View {
    @Environment(AppModel.self) private var model
    @State private var showExport = false
    @State private var showRestore = false
    @State private var confirmPrint = false
    @State private var showAutoSetup = false
    @State private var confirmAutoOff = false

    var withCodes: Int { model.records.filter { !$0.homekitCode.isEmpty }.count }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Backup & Export").font(.system(size: 28, weight: .bold, design: .rounded))
                    Text("\(model.records.count) saved device\(model.records.count == 1 ? "" : "s"), \(withCodes) with a HomeKit code. Back up after adding devices.")
                        .foregroundStyle(.secondary)
                }
                HStack(alignment: .top, spacing: 18) {
                    option(icon: "lock.doc.fill", tint: Theme.brand, title: "Encrypted Backup",
                           text: "A password-protected file with every device and code. Safe to keep in iCloud Drive or on a USB stick. Without the password it can't be opened.",
                           badge: ("Recommended", .green), button: "Export Backup…") { showExport = true }
                    option(icon: "printer.fill", tint: .orange, title: "Printable Code Sheet",
                           text: "A plain page listing each device, its room and its code, to keep with your house documents. Anyone who sees it can read the codes.",
                           badge: ("Sensitive", .orange), button: "Print…") { confirmPrint = true }
                }
                autoBackupCard
                Card(title: "Restore from a Backup", systemImage: "arrow.counterclockwise") {
                    Text("Bring devices and codes back from an encrypted backup. You'll see exactly what would change before anything is replaced.")
                        .foregroundStyle(.secondary)
                    Button("Choose Backup File…") { showRestore = true }
                }
                Card(title: "Where your data lives", systemImage: "folder") {
                    Text(Paths.dataDir().path).font(.system(.callout, design: .monospaced)).textSelection(.enabled)
                    Text("Only your Mac user account can read this folder. Nothing is sent anywhere else.")
                        .font(.caption).foregroundStyle(.secondary)
                    Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([Paths.registry]) }
                }
            }
            .padding(28).frame(maxWidth: 900).frame(maxWidth: .infinity)
        }
        .navigationTitle("Backup & Export")
        .sheet(isPresented: $showExport) { ExportSheet() }
        .sheet(isPresented: $showRestore) { RestoreSheet() }
        .sheet(isPresented: $showAutoSetup) { AutoBackupSheet() }
        .confirmationDialog("Turn off automatic backups?", isPresented: $confirmAutoOff) {
            Button("Turn Off") { Task { await model.disableAutoBackup() } }
        } message: {
            Text("Backups you already have are kept. New changes won't be backed up until you turn this on again.")
        }
        .confirmationDialog("Print your HomeKit codes?", isPresented: $confirmPrint) {
            Button("Print Code Sheet") { PrintSheet.print(model.records) }
        } message: {
            Text("The sheet shows every code in plain text. Keep the paper somewhere safe.")
        }
    }

    var autoBackupCard: some View {
        Card(title: "Automatic Backups", systemImage: "clock.arrow.trianglehead.2.counterclockwise.rotate.90") {
            if let s = model.autoBackupSettings {
                HStack(spacing: 8) {
                    Image(systemName: s.lastError.isEmpty ? "checkmark.circle.fill" : "exclamationmark.triangle.fill").foregroundStyle(s.lastError.isEmpty ? Color.green : Color.orange)
                    Text(s.lastError.isEmpty ? "On" : "On, but the last backup failed").font(.body.weight(.medium))
                    Spacer()
                    Pill(text: "Encrypted", color: .green)
                }
                Text("An encrypted backup is saved whenever a device is added or removed, a HomeKit code is saved, or you rename a device or change its room. The newest \(s.keep) are kept.")
                    .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                LabeledContent("Folder") {
                    Text(AutoBackupSheet.friendly(s.folder))
                        .font(.callout).lineLimit(1).truncationMode(.middle).textSelection(.enabled)
                }
                LabeledContent("Last backup") {
                    if let d = When.parse(s.lastBackupAt) { Text(d, format: .dateTime.month().day().hour().minute()) }
                    else { Text("Not yet") }
                }
                if !s.lastError.isEmpty {
                    Text(s.lastError).font(.callout).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                }
                HStack {
                    Button("Back Up Now") { Task { await model.backUpNow() } }
                    Button("Show in Finder") {
                        let folder = URL(fileURLWithPath: s.folder, isDirectory: true)
                        if let newest = AutoBackup.autoBackups(in: folder).first {
                            NSWorkspace.shared.activateFileViewerSelecting([newest])
                        } else { NSWorkspace.shared.open(folder) }
                    }
                    Spacer()
                    Button("Turn Off…", role: .destructive) { confirmAutoOff = true }
                }
            } else {
                Text("Save an encrypted backup automatically whenever something important changes: a device added or removed, a HomeKit code saved, or a name or room edited. Turning lights on and off doesn't count.")
                    .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                Button("Turn On Automatic Backups…") { showAutoSetup = true }
                    .buttonStyle(.borderedProminent)
                    .disabled(model.records.isEmpty)
            }
        }
    }

    func option(icon: String, tint: Color, title: String, text: String, badge: (String, Color),
                button: String, action: @escaping () -> Void) -> some View {
        Card {
            HStack {
                Image(systemName: icon).font(.system(size: 26)).foregroundStyle(tint)
                Spacer()
                Pill(text: badge.0, color: badge.1)
            }
            Text(title).font(.title3.weight(.semibold))
            Text(text).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            Button(button, action: action).buttonStyle(.borderedProminent).tint(tint)
                .disabled(model.records.isEmpty)
        }
    }
}

struct ExportSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var password = ""
    @State private var confirm = ""

    var problem: String? {
        if password.count < Backup.minPassword { return "Use at least \(Backup.minPassword) characters." }
        if password != confirm { return "The passwords don't match." }
        return nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Label("Encrypted Backup", systemImage: "lock.doc.fill").font(.title2.weight(.semibold))
            Text("Choose a password for this backup. You'll need it to restore. If you forget it, the backup can't be opened, so keep the printed sheet too.")
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            SecureField("Password", text: $password).textFieldStyle(.roundedBorder)
            SecureField("Confirm password", text: $confirm).textFieldStyle(.roundedBorder)
            Text(problem ?? "Looks good.").font(.caption).foregroundStyle(problem == nil ? .green : .secondary)
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Save Backup…") { save() }.buttonStyle(.borderedProminent)
                    .disabled(problem != nil).keyboardShortcut(.defaultAction)
            }
        }
        .padding(28).frame(width: 460)
    }

    func save() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "Wemo Backup \(Date().formatted(.iso8601.year().month().day())).wemobackup"
        panel.canCreateDirectories = true
        let pw = password
        guard panel.runModal() == .OK, let url = panel.url else { return }
        password = ""; confirm = ""
        dismiss()
        Task { await model.exportEncrypted(password: pw, to: url) }
    }
}

struct RestoreSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var fileData: Data?
    @State private var fileName = ""
    @State private var password = ""
    @State private var plan: Backup.ImportPlan?
    @State private var error: String?
    @State private var overwrite = false

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Label("Restore from a Backup", systemImage: "arrow.counterclockwise").font(.title2.weight(.semibold))
            if fileData == nil {
                Text("Choose a .wemobackup file.").foregroundStyle(.secondary)
                Button("Choose File…") { choose() }
            } else if let plan {
                Text(fileName).font(.callout.monospaced()).foregroundStyle(.secondary)
                Text(plan.summary)
                if !plan.conflicts.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("These saved devices have different values in the backup:").font(.callout.weight(.medium))
                        ForEach(plan.conflicts, id: \.existingID) { c in
                            Text("• \(model.record(c.existingID)?.label ?? c.incoming.label): \(c.fields.joined(separator: ", "))")
                                .font(.callout).foregroundStyle(.secondary)
                        }
                        Toggle("Replace my saved values with the backup's", isOn: $overwrite)
                    }
                    .padding(12)
                    .background(Color.orange.opacity(0.1), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                }
            } else {
                Text(fileName).font(.callout.monospaced()).foregroundStyle(.secondary)
                SecureField("Backup password", text: $password).textFieldStyle(.roundedBorder).onSubmit(unlock)
            }
            if let error { Text(error).foregroundStyle(.red).font(.callout) }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                if let plan {
                    Button(overwrite ? "Restore and Replace" : "Restore") {
                        Task { await model.applyImport(plan, overwrite: overwrite); dismiss() }
                    }
                    .buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
                    .disabled(plan.new.isEmpty && plan.fills.isEmpty && (plan.conflicts.isEmpty || !overwrite))
                } else if fileData != nil {
                    Button("Unlock", action: unlock).buttonStyle(.borderedProminent)
                        .disabled(password.isEmpty).keyboardShortcut(.defaultAction)
                }
            }
        }
        .padding(28).frame(width: 500)
    }

    func choose() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        fileData = try? Data(contentsOf: url)
        fileName = url.lastPathComponent
        if fileData == nil { error = "That file couldn't be read." }
    }

    func unlock() {
        guard let data = fileData else { return }
        Task {
            do { plan = try await model.planImport(data, password: password); error = nil; password = "" }
            catch { self.error = error.localizedDescription }
        }
    }
}

/// Prints the code sheet with the standard macOS print panel (which also offers "Save as PDF").
@MainActor
enum PrintSheet {
    static func print(_ records: [DeviceRecord]) {
        let info = NSPrintInfo.shared.copy() as! NSPrintInfo
        info.topMargin = 36; info.bottomMargin = 36; info.leftMargin = 36; info.rightMargin = 36
        let width = info.paperSize.width - 72
        let host = NSHostingView(rootView: PrintableSheet(records: records).frame(width: width))
        host.frame = NSRect(origin: .zero, size: host.fittingSize)
        let op = NSPrintOperation(view: host, printInfo: info)
        op.jobTitle = "Wemo HomeKit Codes"
        op.showsPrintPanel = true
        op.run()
    }
}

struct PrintableSheet: View {
    var records: [DeviceRecord]

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("SENSITIVE: anyone with these codes who is on your home Wi-Fi can add these devices to their own Apple Home. Keep this sheet with your house documents and don't share it.")
                .font(.system(size: 11, weight: .semibold))
                .padding(10).frame(maxWidth: .infinity, alignment: .leading)
                .overlay(Rectangle().strokeBorder(Color.red, lineWidth: 2))
            Text("Wemo devices and HomeKit setup codes").font(.system(size: 20, weight: .bold))
            Text("Printed \(Date().formatted(date: .long, time: .omitted)). To add a device: Home app → + → Add Accessory → More options → choose the device → enter the code.")
                .font(.system(size: 10))
            Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 8) {
                GridRow {
                    ForEach(["Device", "Room", "Type", "HomeKit code", "MAC", "Serial"], id: \.self) {
                        Text($0).font(.system(size: 10, weight: .bold))
                    }
                }
                Divider().gridCellColumns(6)
                ForEach(records.sorted { ($0.room, $0.label) < ($1.room, $1.label) }) { r in
                    GridRow {
                        Text(r.label); Text(r.room.isEmpty ? "—" : r.room); Text(Theme.typeName(r.deviceType))
                        Text(r.homekitCode.isEmpty ? "(none)" : r.homekitCode).font(.system(size: 14, weight: .bold, design: .monospaced))
                        Text(formatMAC(r.mac)); Text(r.serial)
                    }
                    .font(.system(size: 10))
                }
            }
        }
        .padding(4)
        .foregroundStyle(.black)
        .background(.white)
        .environment(\.colorScheme, .light)
    }
}

// MARK: Activity

struct ActivityView: View {
    @Environment(AppModel.self) private var model
    @State private var entries: [ActivityLog.Entry] = []

    var body: some View {
        Group {
            if entries.isEmpty {
                ContentUnavailableView("No activity yet", systemImage: "clock",
                                       description: Text("Scans, saved codes and changes you make appear here."))
            } else {
                List(entries) { e in
                    HStack(alignment: .firstTextBaseline, spacing: 12) {
                        Image(systemName: icon(e.event)).foregroundStyle(.secondary).frame(width: 18)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(e.event).font(.body.weight(.medium))
                            if !e.detail.isEmpty { Text(e.detail).font(.callout).foregroundStyle(.secondary) }
                        }
                        Spacer()
                        Text(When.full(e.time)).font(.caption).foregroundStyle(.secondary).monospacedDigit()
                    }
                    .padding(.vertical, 2)
                }
            }
        }
        .navigationTitle("Activity")
        .navigationSubtitle("HomeKit codes and passwords are never written here")
        .task(id: model.records.map(\.lastSeen)) { entries = model.activity() }
    }

    func icon(_ e: String) -> String {
        if e.hasPrefix("Scan") { return "dot.radiowaves.left.and.right" }
        if e.contains("code") { return "number" }
        if e.hasPrefix("Turned") || e.hasPrefix("Brightness") || e.hasPrefix("Power") { return "power" }
        if e.contains("Apple Home") { return "homekit" }
        if e.contains("backup") || e.contains("Backup") { return "lock.doc" }
        if e.hasPrefix("Identify") { return "light.beacon.max" }
        return "circle.fill"
    }
}

// MARK: Help

struct HelpView: View {
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                Text("Help").font(.system(size: 28, weight: .bold, design: .rounded))
                topic("plus.circle", "Set up a factory-reset Wemo",
                      "Click **+** (or press ⌘N) and follow the steps. Put the Wemo in setup mode first: its light blinks and it creates a Wi-Fi network named like **Wemo.Mini.123**. \(Brand.appName) can switch this Mac to that network and back for you (macOS asks for Location access once, only so the app can see Wi-Fi names), or you can switch yourself from the Wi-Fi menu. The HomeKit code is saved before anything else happens. Wemo only joins **2.4 GHz** networks with WPA2 security. If setup says it lost the device, don't worry: that usually means it worked, and the app checks for it on your Wi-Fi.")
                topic("plus.viewfinder", "Add a device to Apple Home",
                      "Select the device, then click **Add to Apple Home…**. On your iPhone or iPad, open the Home app, tap **+** then **Add Accessory**, and scan the QR code on your Mac's screen. If scanning doesn't work, tap **More options…**, pick the device, and type the 8-digit code. \(Brand.appName) confirms automatically once it's added.")
                topic("questionmark.circle", "Why there's no code on the device",
                      "Later Wemo models support HomeKit by themselves, but Belkin delivered the setup code through the Wemo app, not on a sticker. That app and Belkin's cloud shut down on January 31, 2026. The device still stores its own code, and \(Brand.appName) reads it directly over your Wi-Fi. No account or internet is needed.")
                topic("lightbulb.max", "Dimmer vs. 3-way switch",
                      "A 3-way switch is on/off only, so Apple Home shows it as a plain switch. A dimmer shows as a light with brightness. If a dimmer seems to have no brightness, press and hold its tile in the Home app to open the full controls. Each device page shows what the device really is, and **Identify** blinks it so you can check which switch is which.")
                topic("wifi.exclamationmark", "A device isn't found",
                      "Check that the device has power and its light shows it's on Wi-Fi, and that this Mac is on the same network (not a guest network). Some routers block devices from seeing each other (\"AP isolation\" or \"client isolation\"), so turn that off. \(Brand.appName) also checks a saved device's last address on every port Wemo uses. As a last resort, factory-reset the device and use **Set Up a New Wemo**.")
                topic("exclamationmark.triangle", "A device has no HomeKit code",
                      "Older Wemo models and firmware don't have built-in HomeKit. They can still join Apple Home through a bridge such as **Home Assistant** or **Homebridge** (with a Wemo plugin), running on a computer or Raspberry Pi at home.")
                topic("lock.doc", "Keep your codes safe",
                      "After adding devices, make an **encrypted backup** (Backup & Export) and print the **code sheet** for your house documents. Treat both like a house key: anyone with the codes on your Wi-Fi could add your devices to their own Home.")
                topic("hand.raised", "What \(Brand.appName) never does",
                      "It never resets, unpairs, or changes a device on its own. It only switches devices when you click. It doesn't use the internet, accounts, or analytics, and it never stores your Wi-Fi password.")
            }
            .padding(28).frame(maxWidth: 760, alignment: .leading).frame(maxWidth: .infinity)
        }
        .navigationTitle("Help")
    }

    func topic(_ icon: String, _ title: String, _ text: LocalizedStringKey) -> some View {
        Card {
            HStack(alignment: .top, spacing: 14) {
                Image(systemName: icon).font(.title2).foregroundStyle(Theme.brand).frame(width: 30)
                VStack(alignment: .leading, spacing: 6) {
                    Text(title).font(.headline)
                    Text(text).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }
}

// MARK: turning on automatic backups

struct AutoBackupSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var password = ""
    @State private var confirm = ""
    @State private var folder = AppModel.suggestedBackupFolder
    @State private var working = false

    var inICloud: Bool { folder.path.contains("Mobile Documents/com~apple~CloudDocs") }
    var problem: String? {
        if password.count < Backup.minPassword { return "Use at least \(Backup.minPassword) characters." }
        if confirm != password { return "The passwords don't match." }
        return nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Label("Turn On Automatic Backups", systemImage: "clock.arrow.trianglehead.2.counterclockwise.rotate.90")
                .font(.title3.weight(.semibold))
            Text("Choose a backup password. You'll need it to restore, on this Mac or another one. Write it down somewhere safe: without it the backups can't be opened.")
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            SecureField("Backup password", text: $password).textFieldStyle(.roundedBorder)
            SecureField("Type it again", text: $confirm).textFieldStyle(.roundedBorder)
            if let p = problem, !password.isEmpty { Text(p).font(.caption).foregroundStyle(.orange) }

            Divider()
            Text("Save backups to").font(.headline)
            HStack {
                Image(systemName: inICloud ? "icloud" : "folder").foregroundStyle(Theme.brand)
                Text(Self.friendly(folder.path))
                    .font(.callout).lineLimit(1).truncationMode(.middle)
                Spacer()
                Button("Change…") { chooseFolder() }
            }
            Text(inICloud ? "iCloud Drive keeps a copy off this Mac, so the backups survive if the Mac is lost. They're encrypted, so iCloud can't read the codes."
                          : "Tip: a folder in iCloud Drive or on another disk protects you if this Mac is lost.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Text("The password itself is never saved. \(Brand.appName) keeps only a key made from it, in its own private data folder, so it can back up without asking you each time.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)

            HStack {
                if working { ProgressView().controlSize(.small); Text("Saving the first backup…").foregroundStyle(.secondary) }
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Turn On") {
                    working = true
                    let pw = password
                    password = ""; confirm = ""
                    Task {
                        let ok = await model.enableAutoBackup(password: pw, folder: folder)
                        working = false
                        if ok { dismiss() }
                    }
                }
                .buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
                .disabled(problem != nil || working)
            }
        }
        .padding(24)
        .frame(width: 520)
    }

    /// "~/Library/Mobile Documents/com~apple~CloudDocs/X" → "iCloud Drive › X"; home → "~".
    static func friendly(_ path: String) -> String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let icloud = home + "/Library/Mobile Documents/com~apple~CloudDocs"
        if path.hasPrefix(icloud) {
            let rest = path.dropFirst(icloud.count).split(separator: "/").joined(separator: " › ")
            return rest.isEmpty ? "iCloud Drive" : "iCloud Drive › " + rest
        }
        return path.hasPrefix(home) ? "~" + path.dropFirst(home.count) : path
    }

    func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.prompt = "Use This Folder"
        panel.directoryURL = folder.deletingLastPathComponent()
        if panel.runModal() == .OK, let url = panel.url { folder = url }
    }
}
