import SwiftUI
import WemoKit

struct DeviceDetailView: View {
    @Environment(AppModel.self) private var model
    let deviceID: String

    var body: some View {
        if let d = model.record(deviceID) {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    DeviceHeader(device: d)
                    HStack(alignment: .top, spacing: 18) {
                        VStack(spacing: 18) {
                            ControlCard(device: d)
                            HomeKitCard(device: d)
                        }
                        VStack(spacing: 18) {
                            PersonalizeCard(device: d)
                            DetailsCard(device: d)
                        }
                    }
                    RemoveRow(device: d)
                }
                .padding(28)
                .frame(maxWidth: 1040)
                .frame(maxWidth: .infinity)
            }
            .background(Color(nsColor: .windowBackgroundColor))
            .navigationTitle(d.label)
            .navigationSubtitle(d.room.isEmpty ? Theme.typeName(d.deviceType) : "\(Theme.typeName(d.deviceType)) · \(d.room)")
        }
    }
}

// MARK: header

struct DeviceHeader: View {
    var device: DeviceRecord

    var body: some View {
        HStack(alignment: .center, spacing: 18) {
            DeviceTile(type: device.deviceType, isOn: device.isOn, online: device.online, size: 72)
            VStack(alignment: .leading, spacing: 6) {
                Text(device.label)
                    .font(.system(size: 28, weight: .bold, design: .rounded))
                    .lineLimit(1)
                HStack(spacing: 8) {
                    Text(Theme.typeName(device.deviceType))
                    if !device.room.isEmpty { Text("·"); Text(device.room) }
                }
                .foregroundStyle(.secondary)
                HStack(spacing: 6) {
                    Pill(text: device.online ? "Online" : "Not responding",
                         systemImage: device.online ? "wifi" : "wifi.slash",
                         color: device.online ? .green : .secondary)
                    let home = device.homePill
                    Pill(text: home.text, systemImage: home.icon, color: home.color)
                }
            }
            Spacer()
        }
    }
}

// MARK: control

struct ControlCard: View {
    @Environment(AppModel.self) private var model
    var device: DeviceRecord
    @State private var brightness: Double = 50
    @State private var editingBrightness = false
    @State private var confirmIdentify = false

    var busy: Bool { model.busy.contains(device.id) }

    var body: some View {
        Card(title: "Control", systemImage: "switch.2",
             trailing: AnyView(refreshButton)) {
            HStack(spacing: 18) {
                PowerButton(isOn: device.isOn, enabled: device.online && !busy) {
                    Task { await model.setPower(device.id, on: !device.isOn) }
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text(device.stateText).font(.system(.title2, design: .rounded, weight: .semibold))
                    Group {
                        if busy { Text("Waiting for the device to confirm…") }
                        else if !device.online { Text("Scan again when the device is powered and on Wi-Fi.") }
                        else if !device.lastStateAt.isEmpty { Text("Confirmed by the device \(When.relative(device.lastStateAt))") }
                    }
                    .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
            }
            if device.deviceType == DeviceKind.dimmer {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("Brightness").font(.subheadline.weight(.medium))
                        Spacer()
                        Text("\(Int(brightness))%").monospacedDigit().foregroundStyle(.secondary)
                    }
                    HStack(spacing: 10) {
                        Image(systemName: "sun.min").foregroundStyle(.secondary)
                        Slider(value: $brightness, in: 1...100, step: 1) { editing in
                            editingBrightness = editing
                            if !editing { Task { await model.setBrightness(device.id, level: Int(brightness)) } }
                        }
                        .tint(Theme.onColor)
                        Image(systemName: "sun.max.fill").foregroundStyle(Theme.onColor)
                    }
                    .disabled(!device.online || busy)
                }
            }
            Divider()
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Which switch is this?").font(.subheadline.weight(.medium))
                    Text("Blink it twice, then put it back how it was.").font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button("Identify") { confirmIdentify = true }
                    .disabled(!device.online || busy)
            }
        }
        .onAppear { brightness = Double(device.lastBrightness ?? 50) }
        .onChange(of: device.lastBrightness) { _, new in
            if !editingBrightness, let new { brightness = Double(new) }
        }
        .confirmationDialog("Blink “\(device.label)”?", isPresented: $confirmIdentify) {
            Button("Blink Twice") { Task { await model.identify(device.id) } }
        } message: {
            Text("The light will turn \(device.isOn ? "off and on" : "on and off") two times, then return to \(device.isOn ? "on" : "off").")
        }
    }

    var refreshButton: some View {
        Button { Task { await model.refresh(device.id) } } label: { Image(systemName: "arrow.clockwise") }
            .buttonStyle(.borderless).help("Read the current state from the device")
            .disabled(!device.online || busy)
    }
}

struct PowerButton: View {
    var isOn: Bool
    var enabled: Bool
    var action: () -> Void
    @State private var hover = false

    var body: some View {
        Button(action: action) {
            ZStack {
                Circle().fill(isOn ? AnyShapeStyle(Theme.onGradient) : AnyShapeStyle(Color.secondary.opacity(0.15)))
                Image(systemName: "power").font(.system(size: 26, weight: .bold))
                    .foregroundStyle(isOn ? AnyShapeStyle(.white) : AnyShapeStyle(.secondary))
            }
            .frame(width: 68, height: 68)
            .shadow(color: isOn ? Theme.onColor.opacity(0.45) : .clear, radius: 12, y: 4)
            .scaleEffect(hover && enabled ? 1.04 : 1)
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.5)
        .onHover { hover = $0 }
        .animation(.smooth(duration: 0.2), value: hover)
        .animation(.smooth(duration: 0.3), value: isOn)
        .help(isOn ? "Turn off" : "Turn on")
        .accessibilityLabel(isOn ? "Turn off" : "Turn on")
    }
}

// MARK: HomeKit

struct HomeKitCard: View {
    @Environment(AppModel.self) private var model
    var device: DeviceRecord
    @State private var revealed = false
    @State private var confirmOverwrite = false

    var body: some View {
        let home = device.homePill
        Card(title: "Apple Home", systemImage: "homekit",
             trailing: AnyView(Pill(text: home.text, systemImage: home.icon, color: home.color))) {
            if !device.homekitCode.isEmpty {
                HStack(alignment: .center, spacing: 18) {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("HomeKit setup code").font(.caption).foregroundStyle(.secondary)
                        Text(revealed ? device.homekitCode : HomeKit.mask(device.homekitCode))
                            .font(.system(size: 32, weight: .semibold, design: .monospaced))
                            .tracking(revealed ? 1 : 3)
                            .lineLimit(1)
                            .minimumScaleFactor(0.6)
                            .contentTransition(.numericText())
                            .textSelection(.enabled)
                        HStack(spacing: 8) {
                            Button { withAnimation { revealed.toggle() } } label: {
                                Label(revealed ? "Hide" : "Show", systemImage: revealed ? "eye.slash" : "eye")
                            }
                            Button {
                                SecureClipboard.copy(device.homekitCode)
                                model.show("Code copied. The clipboard clears itself in 90 seconds.", .info)
                            } label: { Label("Copy", systemImage: "doc.on.doc") }
                        }
                        .controlSize(.small)
                    }
                    Spacer(minLength: 0)
                    if !device.homekitPayload.isEmpty {
                        QRCodeView(payload: device.homekitPayload, size: 92)
                            .blur(radius: revealed ? 0 : 7)
                            .overlay {
                                if !revealed {
                                    Image(systemName: "eye.slash.fill").font(.title2).foregroundStyle(.secondary)
                                }
                            }
                            .onTapGesture { withAnimation { revealed = true } }
                            .help("Scan with your iPhone's Home app")
                    }
                }
                Button {
                    model.addToHomeDeviceID = device.id
                } label: {
                    Label(device.homeStatus == "paired" ? "Pairing Instructions" : "Add to Apple Home…",
                          systemImage: "plus.viewfinder")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .tint(device.homeStatus == "paired" ? .secondary : Theme.brand)
                .controlSize(.large)
                HStack(spacing: 6) {
                    Image(systemName: "checkmark.shield").foregroundStyle(.green)
                    Text("Read from this device (MAC \(formatMAC(device.codeSource["mac"] ?? device.mac))) \(When.relative(device.codeRetrievedAt)). Stored only on this Mac.")
                }
                .font(.caption).foregroundStyle(.secondary)
            } else if device.codeStatus == "not available" {
                Label("This device didn't report a HomeKit code.", systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.orange)
                Text(device.codeNote).font(.callout).foregroundStyle(.secondary)
                Button("See options in Help") { model.selection = .help }.buttonStyle(.link)
            } else {
                Text("The code hasn't been read from this device yet.").foregroundStyle(.secondary)
            }
            if device.online {
                Button(device.homekitCode.isEmpty ? "Get HomeKit Code" : "Check Code Again") {
                    Task {
                        if let r = await model.fetchCode(device.id), r.status == .conflict { confirmOverwrite = true }
                    }
                }
                .buttonStyle(.link)
                .disabled(model.busy.contains(device.id))
            }
        }
        .task(id: revealed) {
            guard revealed else { return }
            try? await Task.sleep(for: .seconds(30))  // hide again after 30 seconds
            withAnimation { revealed = false }
        }
        .confirmationDialog("Replace the saved HomeKit code?", isPresented: $confirmOverwrite) {
            Button("Replace Saved Code", role: .destructive) {
                Task { _ = await model.fetchCode(device.id, overwrite: true) }
            }
        } message: {
            Text("The device now reports a different code from the one you saved. This usually means it was factory-reset. Make a backup first if you're unsure.")
        }
    }
}

// MARK: personalize

struct PersonalizeCard: View {
    @Environment(AppModel.self) private var model
    var device: DeviceRecord
    @State private var name = ""
    @State private var room = ""
    @State private var notes = ""
    @State private var paired = "unknown"

    var changed: Bool {
        name != device.name || room != device.room || notes != device.notes
            || (!detected && paired != device.pairedInHome)
    }
    var detected: Bool { device.homeStatus == "paired" || device.homeStatus == "not paired" }

    var body: some View {
        Card(title: "Name & Room", systemImage: "pencil") {
            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 10) {
                GridRow {
                    Text("Name").foregroundStyle(.secondary).gridColumnAlignment(.trailing)
                    TextField("Name", text: $name, prompt: Text(device.reportedName))
                }
                GridRow {
                    Text("Room").foregroundStyle(.secondary)
                    HStack(spacing: 6) {
                        TextField("Room", text: $room, prompt: Text("e.g. Kitchen"))
                        if !model.rooms.isEmpty {
                            Menu {
                                ForEach(model.rooms, id: \.self) { r in Button(r) { room = r } }
                            } label: { Image(systemName: "chevron.down") }
                            .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                        }
                    }
                }
                if !detected {
                    GridRow {
                        Text("In Home").foregroundStyle(.secondary)
                        Picker("In Apple Home", selection: $paired) {
                            Text("Unknown").tag("unknown"); Text("Yes").tag("yes"); Text("No").tag("no")
                        }
                        .labelsHidden().pickerStyle(.segmented).fixedSize()
                    }
                }
                GridRow(alignment: .top) {
                    Text("Notes").foregroundStyle(.secondary).padding(.top, 4)
                    TextField("Notes", text: $notes, prompt: Text("Anything worth remembering"), axis: .vertical)
                        .lineLimit(2...5)
                }
            }
            .textFieldStyle(.roundedBorder)
            if device.reportedName != device.name, !device.reportedName.isEmpty {
                Text("The device calls itself “\(device.reportedName)”.").font(.caption).foregroundStyle(.secondary)
            }
            HStack {
                Spacer()
                Button("Revert") { load() }.disabled(!changed)
                Button("Save") {
                    Task { await model.saveDetails(device.id, name: name, room: room, notes: notes, paired: detected ? nil : paired) }
                }
                .buttonStyle(.borderedProminent).disabled(!changed)
                .keyboardShortcut("s")
            }
        }
        .onAppear(perform: load)
    }

    func load() {
        name = device.name; room = device.room; notes = device.notes; paired = device.pairedInHome
    }
}

// MARK: details

struct DetailsCard: View {
    var device: DeviceRecord

    var body: some View {
        Card(title: "Device Details", systemImage: "info.circle") {
            if let note = typeNote {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "lightbulb.max").foregroundStyle(Theme.onColor)
                    Text(note).font(.callout)
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Theme.onColor.opacity(0.10), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            }
            Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 7) {
                row("Type", Theme.typeName(device.deviceType))
                row("Apple Home shows it as", device.homekitCategory.isEmpty ? "—" : device.homekitCategory)
                row("Model", device.modelName)
                row("Firmware", device.firmware)
                row("Hardware", device.hwVersion)
                Divider().gridCellColumns(2)
                row("IP address", device.lastIp.isEmpty ? "—" : "\(device.lastIp):\(device.lastPort)")
                row("MAC address", formatMAC(device.mac))
                row("Serial number", device.serial)
                row("Device family", udnFamily(device.udn))
                Divider().gridCellColumns(2)
                row("First seen", When.full(device.firstSeen))
                row("Last seen", When.full(device.lastSeen))
            }
            .font(.callout)
        }
    }

    var typeNote: String? {
        switch device.deviceType {
        case DeviceKind.dimmer:
            return "Dimmers appear in Apple Home as a light with brightness. If you only see on/off, press and hold the tile in the Home app to open the full controls."
        case DeviceKind.threeWay:
            return "3-way switches are on/off only, so Apple Home shows them as a plain switch. That's normal."
        default: return nil
        }
    }

    @ViewBuilder func row(_ label: String, _ value: String) -> some View {
        GridRow {
            Text(label).foregroundStyle(.secondary).gridColumnAlignment(.leading)
            Text(value.isEmpty ? "—" : value).textSelection(.enabled).lineLimit(1).truncationMode(.middle)
        }
    }
}

// MARK: remove

struct RemoveRow: View {
    @Environment(AppModel.self) private var model
    var device: DeviceRecord
    @State private var confirm = false

    var body: some View {
        HStack {
            Spacer()
            Button("Remove from Saved List…", role: .destructive) { confirm = true }
                .buttonStyle(.borderless).foregroundStyle(.red)
        }
        .confirmationDialog("Remove “\(device.label)” from your saved list?", isPresented: $confirm) {
            Button("Remove", role: .destructive) { Task { await model.remove(device.id) } }
        } message: {
            Text(device.homekitCode.isEmpty
                 ? "Nothing on the device changes. It will reappear the next time you scan."
                 : "Its saved HomeKit code will be removed from this list. Nothing on the device changes, and it will reappear (with its code) the next time you scan while it's online.")
        }
    }
}
