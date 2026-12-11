import AppKit
import CoreImage.CIFilterBuiltins
import SwiftUI
import WemoKit

/// Shared look: calm neutrals, one warm "light is on" colour, rounded cards.
enum Theme {
    static let onGradient = LinearGradient(colors: [Color(red: 1.0, green: 0.80, blue: 0.30),
                                                    Color(red: 0.98, green: 0.58, blue: 0.16)],
                                           startPoint: .topLeading, endPoint: .bottomTrailing)
    static let onColor = Color(red: 0.98, green: 0.66, blue: 0.20)
    static let brand = Color(red: 0.24, green: 0.42, blue: 0.95)
    static let cardRadius: CGFloat = 16

    static func symbol(for type: String) -> String {
        switch type {
        case DeviceKind.dimmer: return "lightbulb.fill"
        case DeviceKind.threeWay, DeviceKind.lightSwitch: return "lightswitch.on"
        case DeviceKind.plug: return "poweroutlet.type.b.fill"
        default: return "questionmark.app.dashed"
        }
    }

    static func typeName(_ type: String) -> String {
        switch type {
        case DeviceKind.dimmer: return "Dimmer"
        case DeviceKind.threeWay: return "3-Way Switch"
        case DeviceKind.lightSwitch: return "Light Switch"
        case DeviceKind.plug: return "Smart Plug"
        default: return "Wemo Device"
        }
    }
}

/// A rounded surface that groups related content.
struct Card<Content: View>: View {
    var title: String? = nil
    var systemImage: String? = nil
    var trailing: AnyView? = nil
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if let title {
                HStack(spacing: 8) {
                    if let systemImage {
                        Image(systemName: systemImage).foregroundStyle(.secondary).imageScale(.medium)
                    }
                    Text(title).font(.headline)
                    Spacer()
                    trailing
                }
            }
            content
        }
        .padding(20)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background {
            RoundedRectangle(cornerRadius: Theme.cardRadius, style: .continuous)
                .fill(Color(nsColor: .controlBackgroundColor))
                .shadow(color: .black.opacity(0.06), radius: 10, y: 3)
        }
        .overlay {
            RoundedRectangle(cornerRadius: Theme.cardRadius, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.07))
        }
    }
}

/// The device's icon on a rounded tile; glows warm when the device is on.
struct DeviceTile: View {
    var type: String
    var isOn: Bool
    var online: Bool
    var size: CGFloat = 44

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: size * 0.28, style: .continuous)
                .fill(isOn && online ? AnyShapeStyle(Theme.onGradient) : AnyShapeStyle(Color.secondary.opacity(0.14)))
            Image(systemName: Theme.symbol(for: type))
                .font(.system(size: size * 0.46, weight: .semibold))
                .foregroundStyle(isOn && online ? AnyShapeStyle(.white) : AnyShapeStyle(.secondary))
                .symbolRenderingMode(.hierarchical)
        }
        .frame(width: size, height: size)
        .shadow(color: isOn && online ? Theme.onColor.opacity(0.35) : .clear, radius: size * 0.2, y: size * 0.06)
        .opacity(online ? 1 : 0.55)
        .animation(.smooth(duration: 0.3), value: isOn)
    }
}

/// A small coloured capsule like "Online" or "In Apple Home".
struct Pill: View {
    var text: String
    var systemImage: String? = nil
    var color: Color

    var body: some View {
        HStack(spacing: 4) {
            if let systemImage { Image(systemName: systemImage).imageScale(.small) }
            Text(text)
        }
        .font(.caption.weight(.semibold))
        .padding(.horizontal, 9).padding(.vertical, 4)
        .foregroundStyle(color)
        .background(color.opacity(0.13), in: Capsule())
    }
}

struct StatusDot: View {
    var online: Bool
    var body: some View {
        Circle().fill(online ? Color.green : Color.secondary.opacity(0.5)).frame(width: 7, height: 7)
    }
}

extension DeviceRecord {
    var isOn: Bool { lastState == 1 }

    var homePill: (text: String, icon: String, color: Color) {
        switch homeStatus {
        case "paired": return ("In Apple Home", "checkmark.circle.fill", .green)
        case "not paired": return ("Not in Apple Home", "plus.circle.fill", .orange)
        case "not advertising": return ("HomeKit not active", "exclamationmark.circle.fill", .secondary)
        default:
            switch pairedInHome {
            case "yes": return ("In Apple Home", "checkmark.circle", .green)
            case "no": return ("Not in Apple Home", "plus.circle", .orange)
            default: return ("Home status unknown", "questionmark.circle", .secondary)
            }
        }
    }

    var stateText: String {
        guard online else { return "Not responding" }
        guard let s = lastState else { return "Unknown" }
        if s == 1, deviceType == DeviceKind.dimmer, let b = lastBrightness { return "On · \(b)%" }
        return s == 1 ? "On" : "Off"
    }
}

/// Renders the device's own HomeKit setup payload as a QR code.
enum QRCode {
    static func image(for text: String, size: CGFloat) -> NSImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(text.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage else { return nil }
        let scale = (size * 2) / output.extent.width  // @2x for crisp edges
        let scaled = output.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        let rep = NSCIImageRep(ciImage: scaled)
        let image = NSImage(size: NSSize(width: size, height: size))
        image.addRepresentation(rep)
        return image
    }
}

struct QRCodeView: View {
    var payload: String
    var size: CGFloat
    var body: some View {
        Group {
            if let img = QRCode.image(for: payload, size: size) {
                Image(nsImage: img).interpolation(.none).resizable()
            } else {
                Image(systemName: "qrcode").resizable().foregroundStyle(.secondary)
            }
        }
        .frame(width: size, height: size)
        .padding(10)
        .background(.white, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }
}

/// Formats ISO timestamps from the registry for people.
enum When {
    static func parse(_ iso: String) -> Date? {
        let f = ISO8601DateFormatter()
        return f.date(from: iso)
    }
    static func relative(_ iso: String) -> String {
        guard let d = parse(iso) else { return "—" }
        return d.formatted(.relative(presentation: .named))
    }
    static func full(_ iso: String) -> String {
        guard let d = parse(iso) else { return "—" }
        return d.formatted(date: .abbreviated, time: .shortened)
    }
}
