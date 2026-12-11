import Darwin
import Foundation

/// SSDP (UPnP) discovery, ported from pywemo/ssdp.py.
///
/// Sends an M-SEARCH for `urn:Belkin:service:basicevent:1` from every active
/// IPv4 interface to 239.255.255.250:1900, re-sends once a second while
/// nobody answers, and collects the LOCATION header of each reply.
/// Uses plain BSD sockets, which need no special entitlement on macOS; the
/// app still has to be allowed "Local Network" access the first time.
public enum SSDP {
    public static let searchTarget = "urn:Belkin:service:basicevent:1"

    public static func request(st: String = searchTarget, mx: Int = 1) -> String {
        ["M-SEARCH * HTTP/1.1", "ST: \(st)", "MX: \(mx)", "MAN: \"ssdp:discover\"",
         "HOST: 239.255.255.250:1900", "", ""].joined(separator: "\r\n")
    }

    /// Parse one reply; returns the LOCATION URL if it is for our search target.
    public static func location(fromReply reply: String) -> URL? {
        var headers: [String: String] = [:]
        for line in reply.components(separatedBy: "\r\n").dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            headers[line[..<colon].trimmingCharacters(in: .whitespaces).uppercased()] =
                line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        guard let loc = headers["LOCATION"], let url = URL(string: loc),
              url.scheme == "http", url.host != nil else { return nil }
        if let usn = headers["USN"], usn.contains("PyWemoVirtualDevice") { return nil }
        return url
    }

    /// IPv4 addresses of interfaces that are up, not loopback, and support multicast.
    static func interfaceAddresses() -> [in_addr] {
        var out: [in_addr] = []
        var ifap: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifap) == 0, let first = ifap else { return out }
        defer { freeifaddrs(ifap) }
        var p: UnsafeMutablePointer<ifaddrs>? = first
        while let cur = p {
            let flags = Int32(cur.pointee.ifa_flags)
            if let sa = cur.pointee.ifa_addr, sa.pointee.sa_family == UInt8(AF_INET),
               flags & IFF_UP != 0, flags & IFF_LOOPBACK == 0, flags & IFF_MULTICAST != 0 {
                let sin = UnsafeRawPointer(sa).assumingMemoryBound(to: sockaddr_in.self).pointee
                out.append(sin.sin_addr)
            }
            p = cur.pointee.ifa_next
        }
        return out
    }

    /// Search for Wemo devices; returns unique setup.xml URLs.
    public static func search(timeout: TimeInterval) async -> [URL] {
        await Task.detached(priority: .userInitiated) { blockingSearch(timeout: timeout) }.value
    }

    static func blockingSearch(timeout: TimeInterval) -> [URL] {
        let message = Array(request().utf8)
        var dest = sockaddr_in()
        dest.sin_family = sa_family_t(AF_INET)
        dest.sin_port = in_port_t(1900).bigEndian
        dest.sin_addr.s_addr = inet_addr("239.255.255.250")

        func send(_ fd: Int32) {
            var d = dest
            _ = withUnsafePointer(to: &d) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    sendto(fd, message, message.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        }

        var sockets: [Int32] = []
        for addr in interfaceAddresses() {
            let fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
            guard fd >= 0 else { continue }
            var local = sockaddr_in()
            local.sin_family = sa_family_t(AF_INET)
            local.sin_addr = addr
            var ifaddr = addr
            setsockopt(fd, IPPROTO_IP, IP_MULTICAST_IF, &ifaddr, socklen_t(MemoryLayout<in_addr>.size))
            var ttl: UInt8 = 2
            setsockopt(fd, IPPROTO_IP, IP_MULTICAST_TTL, &ttl, socklen_t(MemoryLayout<UInt8>.size))
            let ok = withUnsafePointer(to: &local) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0
                }
            }
            if ok { send(fd); sockets.append(fd) } else { close(fd) }
        }
        defer { sockets.forEach { close($0) } }
        guard !sockets.isEmpty else { return [] }

        var found: [URL] = []
        var seen = Set<String>()
        let deadline = Date().addingTimeInterval(timeout)
        var buffer = [UInt8](repeating: 0, count: 2048)
        while Date() < deadline {
            var fds = sockets.map { pollfd(fd: $0, events: Int16(POLLIN), revents: 0) }
            let wait = Int32(min(1000, max(0, deadline.timeIntervalSinceNow * 1000)))
            let n = poll(&fds, nfds_t(fds.count), wait)
            if n <= 0 {
                sockets.forEach(send)  // quiet second: ask again, like pywemo
                continue
            }
            for pfd in fds where pfd.revents & Int16(POLLIN) != 0 {
                let len = recv(pfd.fd, &buffer, buffer.count, 0)
                guard len > 0 else { continue }
                let reply = String(decoding: buffer[0..<len], as: UTF8.self)
                if let url = location(fromReply: reply), seen.insert(url.absoluteString).inserted {
                    found.append(url)
                }
            }
        }
        return found
    }
}
