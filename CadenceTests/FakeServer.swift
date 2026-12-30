import Foundation

/// Stands in for the athlete's server: checks the key, wants an ID on every session, keeps each one by
/// ID and answers with counts, as the real one does. Reached through `URLProtocol`, so nothing leaves the test.
final class FakeServer: URLProtocol, @unchecked Sendable {
    struct Received {
        var authorization: String?
        var sessions: [String: [String: Any]]
        var movements: [[String: Any]]
    }

    enum Behaviour { case working, offline, broken(status: Int), wrongSite }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var _key = "right-key"
    nonisolated(unsafe) private static var _behaviour = Behaviour.working
    nonisolated(unsafe) private static var _requests: [Received] = []
    nonisolated(unsafe) private static var _stored: [String: Data] = [:]

    static func reset() { lock.withLock { _key = "right-key"; _behaviour = .working; _requests = []; _stored = [:] } }
    static func become(_ behaviour: Behaviour) { lock.withLock { _behaviour = behaviour } }
    static var requests: [Received] { lock.withLock { _requests } }
    static var stored: [String: Data] { lock.withLock { _stored } }

    static var configuration: URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [FakeServer.self]
        return configuration
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        let body = request.httpBody ?? request.httpBodyStream.map(Self.read) ?? Data()
        let json = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any]
        let sessions = json?["sessions"] as? [[String: Any]] ?? []
        let answer: (Int, Data)? = Self.lock.withLock {
            let byID = Dictionary(sessions.compactMap { session in (session["id"] as? String).map { ($0, session) } }) { first, _ in first }
            Self._requests.append(Received(authorization: request.value(forHTTPHeaderField: "Authorization"), sessions: byID, movements: json?["movements"] as? [[String: Any]] ?? []))
            switch Self._behaviour {
            case .offline: return nil
            case .broken(let status): return (status, Data())
            case .wrongSite: return (200, Data("<html>Welcome</html>".utf8))
            case .working: break
            }
            guard request.httpMethod == "POST", request.value(forHTTPHeaderField: "Authorization") == "Bearer \(Self._key)" else { return (401, Data()) }
            guard json?["source"] as? String == "Cadence", byID.count == sessions.count else { return (400, Data()) }
            var added = 0, updated = 0, unchanged = 0
            for (id, session) in byID {
                let data = try! JSONSerialization.data(withJSONObject: session, options: .sortedKeys)
                if let before = Self._stored[id] { if before == data { unchanged += 1 } else { updated += 1 } } else { added += 1 }
                Self._stored[id] = data
            }
            return (200, Data(#"{"added":\#(added),"updated":\#(updated),"unchanged":\#(unchanged)}"#.utf8))
        }
        guard let (status, data) = answer else {
            client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
            return
        }
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: nil)!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    private static func read(_ stream: InputStream) -> Data {
        stream.open()
        defer { stream.close() }
        var data = Data(), buffer = [UInt8](repeating: 0, count: 65_536)
        while true {
            let count = stream.read(&buffer, maxLength: buffer.count)
            guard count > 0 else { return data }
            data.append(buffer, count: count)
        }
    }
}
