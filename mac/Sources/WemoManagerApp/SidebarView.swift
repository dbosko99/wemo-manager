import SwiftUI
import WemoKit

struct SidebarView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        List(selection: $model.selection) {
            if model.records.isEmpty && !model.isScanning {
                Text("No devices yet").foregroundStyle(.secondary)
            }
            ForEach(model.grouped, id: \.room) { group in
                Section(group.room) {
                    ForEach(group.devices) { device in
                        DeviceRow(device: device).tag(SidebarItem.device(device.id))
                    }
                }
            }
            Section("Library") {
                Label("Backup & Export", systemImage: "lock.doc").tag(SidebarItem.backup)
                Label("Activity", systemImage: "clock.arrow.circlepath").tag(SidebarItem.activity)
                Label("Help", systemImage: "questionmark.circle").tag(SidebarItem.help)
            }
        }
        .listStyle(.sidebar)
        .safeAreaInset(edge: .bottom) { SidebarFooter() }
    }
}

struct DeviceRow: View {
    var device: DeviceRecord

    var body: some View {
        HStack(spacing: 10) {
            DeviceTile(type: device.deviceType, isOn: device.isOn, online: device.online, size: 30)
            VStack(alignment: .leading, spacing: 1) {
                Text(device.label).lineLimit(1)
                Text(device.online ? "\(Theme.typeName(device.deviceType)) · \(device.stateText)" : "Not responding")
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 4)
            if device.homeStatus == "not paired" {
                Image(systemName: "plus.circle.fill").foregroundStyle(.orange).help("Not in Apple Home yet")
            }
            StatusDot(online: device.online)
        }
        .padding(.vertical, 3)
    }
}

struct SidebarFooter: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        HStack(spacing: 6) {
            if model.isScanning {
                ProgressView().controlSize(.mini)
                Text("Scanning…")
            } else if let last = model.lastScan {
                let online = model.records.filter(\.online).count
                Text("\(online) of \(model.records.count) online · scanned \(last, format: .relative(presentation: .named))")
            } else {
                Text("\(model.records.count) saved device\(model.records.count == 1 ? "" : "s")")
            }
            Spacer()
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .padding(.horizontal, 16).padding(.vertical, 10)
    }
}

struct WelcomeView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(spacing: 22) {
            ZStack {
                Circle().fill(Theme.onGradient).frame(width: 108, height: 108)
                    .shadow(color: Theme.onColor.opacity(0.4), radius: 24, y: 10)
                Image(systemName: "lightswitch.on").font(.system(size: 48, weight: .semibold)).foregroundStyle(.white)
            }
            VStack(spacing: 8) {
                Text("Let's find your Wemo devices").font(.system(.largeTitle, design: .rounded, weight: .bold))
                Text("\(Brand.appName) looks for Wemo switches, dimmers and plugs on your Wi-Fi and saves their Apple Home codes on this Mac. Scanning never changes anything on your devices.")
                    .multilineTextAlignment(.center).foregroundStyle(.secondary).frame(maxWidth: 460)
            }
            Button {
                Task { await model.scan() }
            } label: {
                HStack {
                    if model.isScanning { ProgressView().controlSize(.small) }
                    Text(model.isScanning ? "Scanning…" : "Scan My Network")
                }
                .frame(minWidth: 180)
            }
            .buttonStyle(.borderedProminent).controlSize(.extraLarge)
            .disabled(model.isScanning)
            Button("Set up a factory-reset Wemo instead") { model.showAddDevice = true }
                .buttonStyle(.link)
        }
        .padding(48)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
