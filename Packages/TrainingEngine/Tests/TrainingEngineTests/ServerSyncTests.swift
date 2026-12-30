import Foundation
import Testing
@testable import TrainingEngine

@Suite("Server sync")
struct ServerSyncTests {
    let calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Pacific/Auckland")!
        return calendar
    }()

    func date(_ month: Int, _ day: Int) -> Date { calendar.date(from: DateComponents(year: 2026, month: month, day: day, hour: 7))! }

    func lift(_ month: Int, _ day: Int, kg: Double = 80, id: UUID = UUID()) -> ExportSession {
        let on = date(month, day)
        return ExportSession(id: id, date: on, modality: .strength, title: "Upper body", minutes: 60, lifts: [
            ExerciseHistoryEntry(exerciseID: "bb-bench", date: on, targetReps: 5...8, targetRIR: 2, sets: [PerformedSet(weightKg: kg, reps: 5)]),
        ])
    }

    func batches(_ sessions: [ExportSession], sent: SentSessions = SentSessions(), force: Bool = false, maximumBytes: Int = ServerSync.maximumBytes) throws -> [ServerBatch] {
        let export = TrainingExport(sessions: sessions, bodyweight: [], bodyweightKg: 80, since: nil, now: date(12, 23), calendar: calendar)
        return try ServerSync.batches(of: export, sent: sent, recentSince: "2026-12-09", evenIfUnchanged: force, maximumBytes: maximumBytes)
    }

    func ids(_ batch: ServerBatch) -> Set<String> { Set(batch.fingerprints.keys) }

    func accepted(_ sessions: [ExportSession]) throws -> SentSessions {
        var sent = SentSessions()
        for batch in try batches(sessions) { sent.accept(batch.fingerprints) }
        return sent
    }

    @Test("The first send is the whole history")
    func first() throws {
        let all = [lift(2, 1), lift(6, 1), lift(12, 20)]
        #expect(try batches(all).map(ids) == [Set(all.map(\.id.uuidString))])
    }

    @Test("Nothing changed, nothing sent, unless asked")
    func unchanged() throws {
        let all = [lift(2, 1), lift(12, 20)]
        let sent = try accepted(all)
        #expect(try batches(all, sent: sent).isEmpty)
        #expect(try batches(all, sent: sent, force: true).map(ids) == [[all[1].id.uuidString]])
    }

    @Test("An edited old session goes again with the recent ones, under the same ID, with all-time records")
    func edited() throws {
        let old = lift(2, 1, kg: 100), middle = lift(6, 1), recent = lift(12, 20)
        let sent = try accepted([old, middle, recent])
        let edited = lift(2, 1, kg: 105, id: old.id)
        let result = try batches([edited, middle, recent], sent: sent)
        #expect(result.map(ids) == [[old.id.uuidString, recent.id.uuidString]])
        let json = try #require(try JSONSerialization.jsonObject(with: result[0].body) as? [String: Any])
        let movement = try #require((json["movements"] as? [[String: Any]])?.first)
        #expect(movement["times_logged"] as? Int == 3)
        #expect(json["from"] as? String == "2026-02-01")
    }

    @Test("What is remembered survives being written and read back")
    func remembered() throws {
        let all = [lift(2, 1)]
        let restored = try JSONDecoder().decode(SentSessions.self, from: JSONEncoder().encode(accepted(all)))
        #expect(try batches(all, sent: restored).isEmpty)
        #expect(ServerSync.fingerprint(of: Data("cadence".utf8)) == ServerSync.fingerprint(of: Data("cadence".utf8)))
        #expect(ServerSync.fingerprint(of: Data()) == "cbf29ce484222325")
    }

    @Test("A long history is split to fit, each part with every record")
    func split() throws {
        let all = (1...28).map { lift(11, $0) }
        let limit = 3500
        let result = try batches(all, maximumBytes: limit)
        #expect(result.count > 1)
        #expect(result.allSatisfy { $0.body.count <= limit })
        #expect(result.reduce(into: Set<String>()) { $0.formUnion(ids($1)) } == Set(all.map(\.id.uuidString)))
        #expect(result.map(\.fingerprints.count).reduce(0, +) == all.count)
        #expect(result.allSatisfy { String(decoding: $0.body, as: UTF8.self).contains("\"times_logged\":28") })
    }

    @Test("Only HTTPS addresses are taken", arguments: [
        ("https://training.example.com/workouts", nil),
        (" training.example.com/workouts\n", nil),
        ("HTTPS://training.example.com", nil),
        ("", ServerAddress.Problem.empty),
        ("http://training.example.com", .notSecure),
        ("ftp://training.example.com", .invalid),
        ("https://", .invalid),
        ("https://me:secret@training.example.com", .invalid),
        ("two words", .invalid),
    ])
    func address(text: String, problem: ServerAddress.Problem?) {
        switch ServerAddress.parse(text) {
        case .success(let url): #expect(problem == nil && url.scheme?.lowercased() == "https")
        case .failure(let found): #expect(found == problem)
        }
    }

    @Test("Answers")
    func replies() {
        let counts = Data(#"{"added":2,"updated":1,"unchanged":3}"#.utf8)
        #expect(ServerReply(status: 200, body: counts) == .accepted(.init(added: 2, updated: 1, unchanged: 3)))
        #expect(ServerReply(status: 200, body: Data("<html>".utf8)) == .notUnderstood)
        #expect(ServerReply(status: 401, body: Data()) == .keyRefused)
        #expect(ServerReply(status: 502, body: Data()) == .tryLater(status: 502))
        #expect(ServerReply(status: 429, body: Data()) == .tryLater(status: 429))
        #expect(ServerReply(status: 413, body: Data()) == .rejected(status: 413))
    }

    @Test("Retries space out, up to six hours")
    func delays() {
        #expect((1...8).map { ServerSync.retryDelay(afterFailures: $0) / 60 } == [1, 5, 15, 60, 180, 360, 360, 360])
        #expect(ServerSync.retryDelay(afterFailures: 0) == 60)
    }
}
