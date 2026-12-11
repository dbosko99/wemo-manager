import CoreLocation
import CoreWLAN
import Foundation

/// Switches this Mac's Wi-Fi between the home network and a Wemo's setup
/// network, only when the user clicks to do so in the setup wizard.
///
/// macOS hides Wi-Fi network names from apps without Location permission,
/// so `LocationGate.ensureAuthorized()` must succeed first.
///
/// Passwords: joining the Wemo's network needs none (it's open). Rejoining
/// home first relies on macOS's saved credentials; only if that fails is the
/// password the user typed in the wizard used, in memory, and then dropped.
enum WifiSwitcher {
    enum SwitchError: LocalizedError {
        case noWifi, notFound(String), joinFailed(String)
        var errorDescription: String? {
            switch self {
            case .noWifi: "This Mac's Wi-Fi is off or unavailable."
            case .notFound(let s): "Couldn't see the network “\(s)” from this Mac."
            case .joinFailed(let s): "macOS couldn't join “\(s)”."
            }
        }
    }

    /// The network this Mac is on now (nil without Location permission or when not connected).
    static func currentSSID() async -> String? {
        await Task.detached { CWWiFiClient.shared().interface()?.ssid() }.value
    }

    /// Wemo setup networks in range, strongest first.
    static func wemoSetupNetworks() async throws -> [String] {
        try await Task.detached {
            guard let iface = CWWiFiClient.shared().interface() else { throw SwitchError.noWifi }
            let nets = try iface.scanForNetworks(withName: nil)
            var best: [String: Int] = [:]
            for n in nets {
                guard let s = n.ssid, s.lowercased().hasPrefix("wemo.") else { continue }
                best[s] = max(best[s] ?? -999, n.rssiValue)
            }
            return best.sorted { $0.value > $1.value }.map(\.key)
        }.value
    }

    /// Join a network by name. `password` nil = open network, or let macOS use its saved credentials.
    static func join(_ ssid: String, password: String? = nil) async throws {
        try await Task.detached {
            guard let iface = CWWiFiClient.shared().interface() else { throw SwitchError.noWifi }
            if iface.powerOn() == false { try iface.setPower(true) }
            var nets = try iface.scanForNetworks(withName: ssid)
            if nets.isEmpty {  // scans sometimes miss a network; try once more
                usleep(1_500_000)
                nets = try iface.scanForNetworks(withName: ssid)
            }
            guard let net = nets.max(by: { $0.rssiValue < $1.rssiValue }) else { throw SwitchError.notFound(ssid) }
            do { try iface.associate(to: net, password: password) }
            catch { throw SwitchError.joinFailed(ssid) }
        }.value
    }

    /// Rejoin home: saved credentials first, then (if given) the typed password.
    static func rejoin(_ ssid: String, fallbackPassword: String?) async throws {
        do { try await join(ssid, password: nil) }
        catch {
            guard let pw = fallbackPassword, !pw.isEmpty else { throw error }
            try await join(ssid, password: pw)
        }
    }
}

/// Asks for Location permission (needed by macOS to see Wi-Fi names).
@MainActor
final class LocationGate: NSObject, CLLocationManagerDelegate {
    static let shared = LocationGate()
    private let manager = CLLocationManager()
    private var waiters: [CheckedContinuation<Bool, Never>] = []

    override init() {
        super.init()
        manager.delegate = self
    }

    var isAuthorized: Bool {
        manager.authorizationStatus == .authorizedAlways
    }

    var isDenied: Bool {
        [.denied, .restricted].contains(manager.authorizationStatus)
    }

    func ensureAuthorized() async -> Bool {
        if isAuthorized { return true }
        if isDenied { return false }
        return await withCheckedContinuation { c in
            waiters.append(c)
            manager.requestWhenInUseAuthorization()
        }
    }

    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        let status = manager.authorizationStatus
        Task { @MainActor in
            guard status != .notDetermined else { return }
            let ok = self.isAuthorized
            let w = self.waiters
            self.waiters = []
            w.forEach { $0.resume(returning: ok) }
        }
    }
}
