import SwiftUI
import WemoKit

/// Guides the user through adding a device in the Home app on their iPhone,
/// then watches the device's HomeKit advertisement and confirms when it's paired.
///
/// Apps can't add accessories to Apple Home themselves without Apple's HomeKit
/// entitlement, and pairing is done from an iPhone or iPad. So we make that
/// as easy as possible: a big scannable QR code and live confirmation.
struct AddToHomeSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let deviceID: String
    @State private var watching = true

    var body: some View {
        let d = model.record(deviceID)
        VStack(spacing: 0) {
            HStack {
                Text("Add “\(d?.label ?? "Device")” to Apple Home").font(.title2.weight(.semibold))
                Spacer()
            }
            .padding([.horizontal, .top], 28).padding(.bottom, 18)

            HStack(alignment: .top, spacing: 32) {
                VStack(spacing: 14) {
                    if let p = d?.homekitPayload, !p.isEmpty {
                        QRCodeView(payload: p, size: 200)
                            .shadow(color: .black.opacity(0.1), radius: 12, y: 4)
                    }
                    Text(d?.homekitCode ?? "")
                        .font(.system(size: 30, weight: .semibold, design: .monospaced)).tracking(1)
                        .textSelection(.enabled)
                    Text("HomeKit setup code").font(.caption).foregroundStyle(.secondary)
                }
                VStack(alignment: .leading, spacing: 16) {
                    Step(n: 1, title: "Open the Home app on your iPhone or iPad", detail: "It must be on the same Wi-Fi as this device.")
                    Step(n: 2, title: "Tap  +  then Add Accessory", detail: nil)
                    Step(n: 3, title: "Point the camera at this QR code",
                         detail: "Or tap More options…, choose the device, and type the code.")
                    Step(n: 4, title: "Pick a room and finish", detail: d?.deviceType == DeviceKind.dimmer
                         ? "It shows up as a light with brightness." : nil)
                }
                .frame(maxWidth: 320, alignment: .leading)
            }
            .padding(.horizontal, 28)

            statusBar(d).padding(.horizontal, 28).padding(.vertical, 18)

            Divider()
            HStack {
                Text("If the Home app says the accessory is already added, remove it there first, or factory-reset the device.")
                    .font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
            .padding(.horizontal, 28).padding(.vertical, 14)
        }
        .frame(width: 680)
        .task {
            // Re-check the device's HomeKit advertisement every few seconds (listen-only).
            while watching, !Task.isCancelled {
                _ = await model.checkHomeStatus()
                try? await Task.sleep(for: .seconds(4))
            }
        }
        .onDisappear { watching = false }
    }

    @ViewBuilder func statusBar(_ d: DeviceRecord?) -> some View {
        HStack(spacing: 10) {
            switch d?.homeStatus {
            case "paired":
                Image(systemName: "checkmark.circle.fill").foregroundStyle(.green).font(.title2)
                Text("This device is in an Apple Home.").font(.headline)
            case "not paired":
                ProgressView().controlSize(.small)
                Text("Ready to add. Waiting for Apple Home…").foregroundStyle(.secondary)
            default:
                ProgressView().controlSize(.small)
                Text("Checking HomeKit status…").foregroundStyle(.secondary)
            }
            Spacer()
        }
        .padding(14)
        .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .animation(.smooth, value: d?.homeStatus)
    }

    struct Step: View {
        var n: Int, title: String, detail: String?
        var body: some View {
            HStack(alignment: .top, spacing: 12) {
                Text("\(n)").font(.callout.weight(.bold)).foregroundStyle(.white)
                    .frame(width: 24, height: 24).background(Theme.brand, in: Circle())
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.body.weight(.medium))
                    if let detail { Text(detail).font(.callout).foregroundStyle(.secondary) }
                }
            }
        }
    }
}

