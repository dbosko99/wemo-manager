import Foundation

/// Plain activity log (JSON lines): what was scanned, found, saved, changed.
/// HomeKit codes, QR payloads and Wi-Fi passwords must never be written here.
/// Callers don't pass them, and `scrub` blanks anything code-shaped as a
/// second safety net.
public final class ActivityLog: @unchecked Sendable {
    public let url: URL
    private let lock = NSLock()

    public init(url: URL) { self.url = url }

    public struct Entry: Codable, Sendable, Identifiable {
        public var time: String
        public var event: String
        public var detail: String
        public var id: String { time + event + detail }
    }

    static let codeLike = try! NSRegularExpression(pattern: #"\b\d{3}-?\d{2}-?\d{3}\b"#)
    static let payloadLike = try! NSRegularExpression(pattern: #"X-HM://\S*"#, options: .caseInsensitive)

    public static func scrub(_ text: String) -> String {
        var t = text
        for re in [payloadLike, codeLike] {
            t = re.stringByReplacingMatches(in: t, range: NSRange(t.startIndex..., in: t), withTemplate: "[redacted]")
        }
        return t
    }

    public func add(_ event: String, _ detail: String = "") {
        let entry = Entry(time: nowISO(), event: Self.scrub(event), detail: Self.scrub(detail))
        guard var line = try? JSONEncoder().encode(entry) else { return }
        line.append(0x0A)
        lock.lock(); defer { lock.unlock() }
        if let h = try? FileHandle(forWritingTo: url) {
            h.seekToEndOfFile(); h.write(line); try? h.close()
        } else {
            try? line.write(to: url)
        }
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    public func recent(limit: Int = 200) -> [Entry] {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return [] }
        return text.split(separator: "\n").suffix(limit).reversed().compactMap {
            try? JSONDecoder().decode(Entry.self, from: Data($0.utf8))
        }
    }
}
