import AppKit
import SwiftUI
import WemoKit

/// The guided setup for a factory-reset Wemo:
///   intro → join its setup Wi-Fi → (code saved) → choose home Wi-Fi + password
///   → send → rejoin home Wi-Fi → found on home network → done / add to Apple Home.
/// Every waiting step has a time limit, a plain explanation, and a way to retry.
@MainActor @Observable
final class SetupWizardModel {
    enum Step: Equatable {
        case intro
        case joinSetupNetwork
        case chooseNetwork
        case sending
        case rejoinHome(note: String)
        case failed(message: String)
        case done
    }

    var step: Step = .intro
    var device: WemoDevice?
    var recordID: String?
    var codeSaved = false
    var codeConflict = false
    var networks: [AccessPoint] = []
    var loadingNetworks = false
    var networkError: String?
    var selectedSSID = ""
    var manualSSID = ""
    var useManualSSID = false
    var searchStarted = Date()
    var waitingTooLong = false

    // Automatic Wi-Fi switching (only when the user clicks for it)
    var homeSSID: String?
    var switchedAutomatically = false
    var backOnHome = false
    var autoBusy = false
    var autoMessage: String?
    var locationDenied = false
    var wemoNetworks: [String] = []
    /// Kept in memory only, so the Mac can rejoin home if macOS has no saved
    /// password for it. Cleared as soon as the Mac is back home or the wizard closes.
    private var rejoinPassword: String?

    var ssid: String { useManualSSID ? manualSSID.trimmingCharacters(in: .whitespaces) : selectedSSID }
    var selectedNetwork: AccessPoint? { networks.first { $0.ssid == ssid } }

    // MARK: step 2: find the device on its setup network

    func searchForSetupDevice(app: AppModel) async {
        searchStarted = Date(); waitingTooLong = false
        while step == .joinSetupNetwork, !Task.isCancelled {
            if let d = await SetupFinder.find() {
                device = d
                await adopt(app: app, overwrite: false)
                step = .chooseNetwork
                await loadNetworks()
                return
            }
            waitingTooLong = Date().timeIntervalSince(searchStarted) > 90
            try? await Task.sleep(for: .seconds(3))
        }
    }

    /// Save the device and its HomeKit code before touching Wi-Fi settings.
    func adopt(app: AppModel, overwrite: Bool) async {
        guard let device, let engine = app.engine else { return }
        if let (rec, code) = try? await engine.adoptSetupDevice(device, overwriteCode: overwrite) {
            recordID = rec.id
            codeSaved = [.saved, .unchanged].contains(code.status)
            codeConflict = code.status == .conflict
        }
        await app.reload()
    }

    func loadNetworks() async {
        guard let device else { return }
        loadingNetworks = true; networkError = nil
        defer { loadingNetworks = false }
        do {
            networks = try await WifiSetup.scanNetworks(device)
            if selectedSSID.isEmpty, let first = networks.first(where: \.isSupported) { selectedSSID = first.ssid }
            if networks.isEmpty { useManualSSID = true }
        } catch {
            networkError = "The Wemo couldn't list nearby networks. You can type your network's name instead."
            useManualSSID = true
        }
    }

    // MARK: automatic Wi-Fi switching

    /// Look for Wemo setup networks; join it if there's exactly one.
    func switchToWemoNetwork() async {
        autoBusy = true; autoMessage = "Checking Wi-Fi permission…"; locationDenied = false
        defer { autoBusy = false }
        guard await LocationGate.shared.ensureAuthorized() else {
            locationDenied = true
            autoMessage = "macOS only lets apps see Wi-Fi network names with Location permission. Turn on \(Brand.appName) in System Settings › Privacy & Security › Location Services, or switch networks yourself."
            return
        }
        if homeSSID == nil, let now = await WifiSwitcher.currentSSID(), !now.lowercased().hasPrefix("wemo.") { homeSSID = now }
        autoMessage = "Looking for Wemo networks nearby…"
        do {
            wemoNetworks = try await WifiSwitcher.wemoSetupNetworks()
        } catch {
            autoMessage = error.localizedDescription; return
        }
        switch wemoNetworks.count {
        case 0: autoMessage = "No Wemo setup network is in range. Check the Wemo is in setup mode (blinking), wait a minute, then try again."
        case 1: await join(wemoNetworks[0])
        default: autoMessage = "Several Wemos are in setup mode. Choose one:"
        }
    }

    func join(_ wemoSSID: String) async {
        autoBusy = true; autoMessage = "Joining \(wemoSSID)… This Mac will be offline for a moment."
        defer { autoBusy = false }
        do {
            try await WifiSwitcher.join(wemoSSID)
            switchedAutomatically = true; backOnHome = false; wemoNetworks = []
            autoMessage = "Connected to \(wemoSSID). Looking for the Wemo…"
        } catch {
            autoMessage = error.localizedDescription + " You can choose it from the Wi-Fi menu instead."
        }
    }

    /// Put the Mac back on the network it started on.
    func rejoinHome() async {
        guard switchedAutomatically, !backOnHome else { return }
        let target = homeSSID ?? (ssid.isEmpty ? nil : ssid)
        guard let target else {
            autoMessage = "Reconnect this Mac to your Wi-Fi from the menu bar."
            return
        }
        autoBusy = true; autoMessage = "Switching this Mac back to \(target)…"
        defer { autoBusy = false }
        // macOS often rejoins by itself once the Wemo's network disappears.
        if await WifiSwitcher.currentSSID() == target {
            backOnHome = true; forgetPassword(); autoMessage = "This Mac is back on \(target)."; return
        }
        do {
            try await WifiSwitcher.rejoin(target, fallbackPassword: target == ssid ? rejoinPassword : nil)
            backOnHome = true
            autoMessage = "This Mac is back on \(target)."
        } catch {
            autoMessage = "Couldn't switch back automatically. Please choose \(target) from the Wi-Fi menu."
        }
        forgetPassword()
    }

    func forgetPassword() { rejoinPassword = nil }

    // MARK: step 4: send Wi-Fi details

    func send(password: String) async {
        guard let device else { return }
        if switchedAutomatically { rejoinPassword = password }
        step = .sending
        do {
            let outcome = try await WifiSetup.connect(device, ssid: ssid, password: password)
            switch outcome {
            case .connected, .likelyConnected:
                step = .rejoinHome(note: "The Wemo accepted your Wi-Fi details.")
            case .probablyWorked(let why):
                step = .rejoinHome(note: why + " Let's confirm it.")
            }
        } catch {
            step = .failed(message: error.localizedDescription)
        }
    }

    // MARK: step 5: find it again on the home network

    func waitForDeviceAtHome(app: AppModel) async {
        guard let id = recordID, let engine = app.engine else { return }
        await rejoinHome()
        searchStarted = Date(); waitingTooLong = false
        while case .rejoinHome = step, !Task.isCancelled {
            if (try? await engine.rediscover(id)) == true {
                // Re-read the code from the device on the home network and confirm it matches.
                let r = try? await engine.fetchCode(id)
                codeSaved = r.map { [.saved, .unchanged].contains($0.status) } ?? codeSaved
                codeConflict = r?.status == .conflict
                _ = try? await engine.checkHomeStatus(seconds: 3)
                await app.reload()
                app.selection = .device(id)
                step = .done
                return
            }
            waitingTooLong = Date().timeIntervalSince(searchStarted) > 180
            try? await Task.sleep(for: .seconds(3))
        }
    }
}

struct AddDeviceSheet: View {
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    @State private var wizard = SetupWizardModel()
    @State private var password = ""
    @State private var showPassword = false

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            Group {
                switch wizard.step {
                case .intro: intro
                case .joinSetupNetwork: joinSetup
                case .chooseNetwork: chooseNetwork
                case .sending: sending
                case .rejoinHome(let note): rejoinHome(note)
                case .failed(let message): failed(message)
                case .done: done
                }
            }
            .padding(28)
            .frame(maxWidth: .infinity, minHeight: 330, alignment: .topLeading)
            .transition(.opacity)
        }
        .frame(width: 600)
        .animation(.smooth(duration: 0.25), value: wizard.step)
        .onDisappear {
            password = ""
            let w = wizard
            // Never leave the Mac stranded on a Wemo network the app joined.
            Task { @MainActor in
                if w.switchedAutomatically, !w.backOnHome { await w.rejoinHome() }
                w.forgetPassword()
            }
        }
    }

    // MARK: header with progress

    var stepIndex: Int {
        switch wizard.step {
        case .intro: 0
        case .joinSetupNetwork: 1
        case .chooseNetwork, .sending, .failed: 2
        case .rejoinHome: 3
        case .done: 4
        }
    }

    var header: some View {
        HStack(spacing: 14) {
            Image(systemName: "plus.circle.fill").font(.system(size: 30)).foregroundStyle(Theme.brand)
            VStack(alignment: .leading, spacing: 2) {
                Text("Set Up a New Wemo").font(.title3.weight(.semibold))
                Text(["Get ready", "Connect to the Wemo", "Your Wi-Fi", "Back to your Wi-Fi", "All set"][stepIndex])
                    .font(.callout).foregroundStyle(.secondary)
            }
            Spacer()
            HStack(spacing: 6) {
                ForEach(0..<5) { i in
                    Capsule().fill(i <= stepIndex ? Theme.brand : Color.secondary.opacity(0.25))
                        .frame(width: i == stepIndex ? 22 : 8, height: 8)
                }
            }
        }
        .padding(.horizontal, 28).padding(.vertical, 18)
    }

    // MARK: steps

    var intro: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text("This connects a factory-reset Wemo to your Wi-Fi and saves its HomeKit code. It takes about two minutes.")
            VStack(alignment: .leading, spacing: 12) {
                bullet("light.beacon.max", "The Wemo is in setup mode", "Its light blinks and it creates its own Wi-Fi network, such as Wemo.Dimmer.328. If it doesn't, factory-reset it using the steps in its manual.")
                bullet("wifi", "Your Wi-Fi name and password are handy", "Wemo only joins 2.4 GHz networks using WPA2 security.")
                bullet("lock.shield", "Your password stays private", "It goes straight to the Wemo and is never saved or logged.")
            }
            Spacer(minLength: 0)
            footer {
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Start") { wizard.step = .joinSetupNetwork }
                    .buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
            }
        }
    }

    var joinSetup: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(alignment: .top, spacing: 16) {
                Image(systemName: "wifi").font(.system(size: 34)).foregroundStyle(Theme.brand).frame(width: 44)
                VStack(alignment: .leading, spacing: 6) {
                    Text("Join the Wemo's Wi-Fi network").font(.headline)
                    Text("Use the button below to let \(Brand.appName) switch for you, or do it yourself:").foregroundStyle(.secondary)
                    Text("Click the Wi-Fi icon in the menu bar and choose the network whose name starts with **Wemo.** (for example Wemo.Dimmer.328 or Wemo.Mini.123). This Mac will be briefly offline. That's expected.")
                        .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    Button("Open Wi-Fi Settings") {
                        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.wifi-settings-extension")!)
                    }
                    .buttonStyle(.link)
                }
            }
            autoSwitchBox
            statusBox(spinner: true, text: "Looking for a Wemo in setup mode…")
            if wizard.waitingTooLong {
                tip("Still nothing? Make sure the Mac shows it's connected to the Wemo… network. If no Wemo network appears, the device isn't in setup mode: factory-reset it and wait about a minute.")
            }
            Spacer(minLength: 0)
            footer {
                Button("Back") { wizard.step = .intro }
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
            }
        }
        .task { await wizard.searchForSetupDevice(app: app) }
    }

    var chooseNetwork: some View {
        VStack(alignment: .leading, spacing: 16) {
            if let d = wizard.device {
                HStack(spacing: 14) {
                    DeviceTile(type: DeviceKind.classify(udn: d.udn, modelName: d.description.modelName), isOn: true, online: true, size: 44)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Found \(d.description.friendlyName)").font(.headline)
                        if wizard.codeSaved {
                            Label("HomeKit code saved", systemImage: "checkmark.circle.fill").font(.callout).foregroundStyle(.green)
                        } else if wizard.codeConflict {
                            Label("This device now has a different HomeKit code", systemImage: "exclamationmark.triangle.fill")
                                .font(.callout).foregroundStyle(.orange)
                        } else {
                            Text("Its HomeKit code will be read once it's on your Wi-Fi.").font(.callout).foregroundStyle(.secondary)
                        }
                    }
                    Spacer()
                    if wizard.codeConflict {
                        Button("Save New Code") { Task { await wizard.adopt(app: app, overwrite: true) } }
                            .help("Factory-resetting a Wemo can give it a new code. Replace the saved one.")
                    }
                }
            }
            Divider()
            Text("Which Wi-Fi should it join?").font(.headline)
            if wizard.loadingNetworks {
                statusBox(spinner: true, text: "The Wemo is looking for nearby networks…")
            } else {
                if !wizard.useManualSSID {
                    Picker("Network", selection: $wizard.selectedSSID) {
                        ForEach(wizard.networks) { ap in
                            Text(ap.ssid + (ap.isSupported ? "" : "  (not supported)")).tag(ap.ssid)
                        }
                    }
                    if let why = wizard.selectedNetwork?.unsupportedReason { tip(why) }
                } else {
                    TextField("Network name", text: $wizard.manualSSID).textFieldStyle(.roundedBorder)
                }
                if let e = wizard.networkError { Text(e).font(.caption).foregroundStyle(.secondary) }
                Button(wizard.useManualSSID ? "Choose from the list" : "My network isn't listed") {
                    wizard.useManualSSID.toggle()
                    if !wizard.useManualSSID, wizard.networks.isEmpty { Task { await wizard.loadNetworks() } }
                }
                .buttonStyle(.link)
                if wizard.selectedNetwork?.isOpen != true {
                    HStack {
                        Group {
                            if showPassword { TextField("Wi-Fi password", text: $password) }
                            else { SecureField("Wi-Fi password", text: $password) }
                        }
                        .textFieldStyle(.roundedBorder)
                        Toggle("Show", isOn: $showPassword).toggleStyle(.checkbox)
                    }
                    Text("Sent only to the Wemo. Never saved or logged.").font(.caption).foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 0)
            footer {
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Connect") {
                    let pw = password
                    password = ""  // forget it in the UI right away
                    Task { await wizard.send(password: pw) }
                }
                .buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
                .disabled(wizard.ssid.isEmpty || wizard.loadingNetworks
                          || (wizard.selectedNetwork?.isOpen != true && password.count < 8)
                          || wizard.selectedNetwork?.isSupported == false)
            }
        }
    }

    var sending: some View {
        VStack(spacing: 18) {
            Spacer()
            ProgressView().controlSize(.large)
            Text("Sending your Wi-Fi details to the Wemo…").font(.headline)
            Text("This takes up to 30 seconds. The Wemo will then restart onto your Wi-Fi.")
                .foregroundStyle(.secondary).multilineTextAlignment(.center)
            Spacer()
        }
        .frame(maxWidth: .infinity)
    }

    func rejoinHome(_ note: String) -> some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(alignment: .top, spacing: 16) {
                Image(systemName: "arrow.uturn.backward.circle.fill").font(.system(size: 34)).foregroundStyle(.green).frame(width: 44)
                VStack(alignment: .leading, spacing: 6) {
                    Text(note).font(.headline)
                    if wizard.switchedAutomatically {
                        HStack(spacing: 8) {
                            if wizard.autoBusy { ProgressView().controlSize(.small) }
                            else if wizard.backOnHome { Image(systemName: "checkmark.circle.fill").foregroundStyle(.green) }
                            Text(wizard.autoMessage ?? "").foregroundStyle(.secondary)
                        }
                        Text("The Wemo usually appears within a minute.").foregroundStyle(.secondary)
                    } else {
                        Text("Now reconnect this Mac to **\(wizard.ssid.isEmpty ? "your home Wi-Fi" : wizard.ssid)** from the Wi-Fi icon in the menu bar. The Wemo usually appears within a minute.")
                            .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            statusBox(spinner: true, text: "Looking for the Wemo on your Wi-Fi…")
            if wizard.waitingTooLong {
                tip("It's taking longer than usual. Check this Mac is back on \(wizard.ssid.isEmpty ? "your Wi-Fi" : wizard.ssid). If the Wemo's light keeps blinking, it couldn't join: go back and try the password again.")
            }
            Spacer(minLength: 0)
            footer {
                Button("Try Wi-Fi Details Again") { wizard.step = .joinSetupNetwork }
                Button("Close") { dismiss() }.keyboardShortcut(.cancelAction)
            }
        }
        .task(id: wizard.step) { await wizard.waitForDeviceAtHome(app: app) }
    }

    func failed(_ message: String) -> some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(alignment: .top, spacing: 16) {
                Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 30)).foregroundStyle(.orange).frame(width: 44)
                VStack(alignment: .leading, spacing: 6) {
                    Text("That didn't work").font(.headline)
                    Text(message).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
            tip("Your Mac should still be on the Wemo's setup network, so you can try again straight away.")
            Spacer(minLength: 0)
            footer {
                Button("It May Have Worked: Look for It") { wizard.step = .rejoinHome(note: "Let's check whether it joined.") }
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Try Again") { wizard.step = .chooseNetwork }
                    .buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
            }
        }
    }

    var done: some View {
        let rec = wizard.recordID.flatMap { app.record($0) }
        return VStack(spacing: 16) {
            Image(systemName: "checkmark.circle.fill").font(.system(size: 56)).foregroundStyle(.green)
            Text("\(rec?.label ?? "Your Wemo") is on your Wi-Fi").font(.title2.weight(.semibold))
            if let rec, !rec.homekitCode.isEmpty {
                Text("Its HomeKit code is saved\(rec.homeStatus == "paired" ? ", and it's already in an Apple Home." : ". Add it to Apple Home next.")")
                    .foregroundStyle(.secondary)
            } else {
                Text("It didn't report a HomeKit code. See Help for other ways to use it with Apple Home.")
                    .foregroundStyle(.secondary).multilineTextAlignment(.center)
            }
            Spacer(minLength: 0)
            footer {
                Button("Done") { dismiss() }
                if let rec, !rec.homekitCode.isEmpty, rec.homeStatus != "paired" {
                    Button("Add to Apple Home…") {
                        dismiss()
                        Task { @MainActor in
                            try? await Task.sleep(for: .milliseconds(350))
                            app.addToHomeDeviceID = rec.id
                        }
                    }
                    .buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
                }
            }
        }
        .frame(maxWidth: .infinity)
    }

    var autoSwitchBox: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Button {
                    Task { await wizard.switchToWemoNetwork() }
                } label: {
                    Label("Switch to the Wemo Network for Me", systemImage: "wand.and.stars")
                }
                .buttonStyle(.borderedProminent)
                .disabled(wizard.autoBusy || wizard.device != nil)
                if wizard.autoBusy { ProgressView().controlSize(.small) }
            }
            if let m = wizard.autoMessage {
                Text(m).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            if wizard.locationDenied {
                Button("Open Location Settings") {
                    NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_LocationServices")!)
                }
                .buttonStyle(.link)
            }
            if wizard.wemoNetworks.count > 1 {
                HStack {
                    ForEach(wizard.wemoNetworks, id: \.self) { n in
                        Button(n) { Task { await wizard.join(n) } }.disabled(wizard.autoBusy)
                    }
                }
            }
        }
    }

    // MARK: pieces

    func bullet(_ icon: String, _ title: String, _ text: LocalizedStringKey) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: icon).font(.title3).foregroundStyle(Theme.brand).frame(width: 26)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.body.weight(.medium))
                Text(text).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    func statusBox(spinner: Bool, text: String) -> some View {
        HStack(spacing: 10) {
            if spinner { ProgressView().controlSize(.small) }
            Text(text).foregroundStyle(.secondary)
            Spacer()
        }
        .padding(14)
        .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    func tip(_ text: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "lightbulb").foregroundStyle(.orange)
            Text(text).font(.callout).fixedSize(horizontal: false, vertical: true)
        }
        .padding(12).frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.orange.opacity(0.1), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    func footer<C: View>(@ViewBuilder _ content: () -> C) -> some View {
        HStack { Spacer(); content() }
    }
}
