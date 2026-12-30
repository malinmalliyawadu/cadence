import Foundation

/// The address the athlete's training is sent to. HTTPS only: the key and the training travel with every request.
public enum ServerAddress {
    public enum Problem: Error, Equatable, Sendable {
        case empty, notSecure, invalid
    }

    /// Reads what was typed. A name on its own ("training.example.com/workouts") is taken as HTTPS.
    public static func parse(_ text: String) -> Result<URL, Problem> {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .failure(.empty) }
        let full = trimmed.contains("://") ? trimmed : "https://\(trimmed)"
        guard !full.contains(where: \.isWhitespace), let parts = URLComponents(string: full), let scheme = parts.scheme?.lowercased(),
              let host = parts.host, !host.isEmpty, let url = parts.url else { return .failure(.invalid) }
        guard scheme == "https" else { return .failure(scheme == "http" ? .notSecure : .invalid) }
        // A password in the address would be shown on screen and kept outside the Keychain.
        guard parts.user == nil, parts.password == nil, parts.fragment == nil else { return .failure(.invalid) }
        return .success(url)
    }

    /// Where the same server takes something else: beside the address for finished training.
    public static func beside(_ url: URL, _ name: String) -> URL {
        guard var parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return url }
        var path = parts.path.split(separator: "/").dropLast().map(String.init)
        path.append(name)
        parts.path = "/" + path.joined(separator: "/")
        parts.query = nil
        return parts.url ?? url
    }
}

/// What the server has already accepted: a fingerprint of each session as it was sent, by ID. A session
/// whose fingerprint differs was edited since, whatever edited it.
public struct SentSessions: Codable, Sendable, Equatable {
    public private(set) var fingerprints: [String: String] = [:]

    public init() {}

    public var isEmpty: Bool { fingerprints.isEmpty }

    public mutating func accept(_ sent: [String: String]) {
        fingerprints.merge(sent) { _, new in new }
    }

    func hasAccepted(_ id: String, _ fingerprint: String) -> Bool { fingerprints[id] == fingerprint }
}

/// One request's worth of training.
public struct ServerBatch: Sendable, Equatable {
    public let body: Data
    /// What to remember once the server accepts it.
    public let fingerprints: [String: String]
}

/// Picks what to send: every session that is new or changed, with the recent ones alongside in case
/// the server lost any, and always every all-time record.
public enum ServerSync {
    public static let recentDays = 14
    /// The server takes 10 MB. This leaves room.
    public static let maximumBytes = 8_000_000

    /// Empty when the server is up to date, unless `evenIfUnchanged`. `recentSince` is a day as the export writes it.
    public static func batches(of export: TrainingExport, sent: SentSessions, recentSince: String, evenIfUnchanged: Bool = false,
                               maximumBytes: Int = maximumBytes) throws -> [ServerBatch] {
        let encoder = TrainingExport.encoder
        let written = try export.sessions.map { session in
            let data = try encoder.encode(session)
            return (session: session, bytes: data.count + 1, fingerprint: fingerprint(of: data))
        }
        let isNew = written.map { !sent.hasAccepted($0.session.id, $0.fingerprint) }
        guard evenIfUnchanged || isNew.contains(true) else { return [] }
        let chosen = zip(written, isNew).filter { $1 || $0.session.date >= recentSince }.map(\.0)

        let room = maximumBytes - (try export.keeping([]).json().count)
        var groups: [[(session: TrainingExport.Session, bytes: Int, fingerprint: String)]] = [[]]
        var used = 0
        for item in chosen {
            if used + item.bytes > room, !groups[groups.count - 1].isEmpty {
                groups.append([])
                used = 0
            }
            groups[groups.count - 1].append(item)
            used += item.bytes
        }
        return try groups.map { group in
            ServerBatch(body: try export.keeping(group.map(\.session)).json(),
                        fingerprints: Dictionary(group.map { ($0.session.id, $0.fingerprint) }) { _, last in last })
        }
    }

    /// 64-bit FNV-1a. It only has to notice a change, and must read the same on every launch, which `Hasher` does not.
    static func fingerprint(of data: Data) -> String {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in data { hash = (hash ^ UInt64(byte)) &* 0x0000_0100_0000_01b3 }
        return String(hash, radix: 16)
    }

    /// How long to wait before trying again after `failures` in a row.
    public static func retryDelay(afterFailures failures: Int) -> TimeInterval {
        let minutes: [Double] = [1, 5, 15, 60, 180, 360]
        return minutes[min(max(failures, 1), minutes.count) - 1] * 60
    }
}

/// What a server's answer means for what was sent.
public enum ServerReply: Equatable, Sendable {
    public struct Counts: Codable, Equatable, Sendable {
        public let added: Int
        public let updated: Int
        public let unchanged: Int

        public init(added: Int, updated: Int, unchanged: Int) {
            self.added = added
            self.updated = updated
            self.unchanged = unchanged
        }
    }

    case accepted(Counts)
    /// The key is wrong. Trying again cannot help.
    case keyRefused
    /// The server is busy or broken. Try again later.
    case tryLater(status: Int)
    /// The server will not take this as it is.
    case rejected(status: Int)
    /// Something answered, but not a server that takes Cadence's export.
    case notUnderstood

    public init(status: Int, body: Data) {
        switch status {
        case 200...299:
            // Checked, since any website answers 200 to something: nothing counts as sent until the server says so.
            self = (try? JSONDecoder().decode(Counts.self, from: body)).map(Self.accepted) ?? .notUnderstood
        case 401, 403: self = .keyRefused
        case 408, 425, 429, 500...599: self = .tryLater(status: status)
        default: self = .rejected(status: status)
        }
    }
}
