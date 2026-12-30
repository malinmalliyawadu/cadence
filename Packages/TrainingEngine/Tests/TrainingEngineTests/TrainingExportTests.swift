import Foundation
import Testing
@testable import TrainingEngine

@Suite("Training export")
struct TrainingExportTests {
    /// Auckland, so a morning session is still the day before in UTC.
    let calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Pacific/Auckland")!
        return calendar
    }()

    func date(_ month: Int, _ day: Int, hour: Int = 7) -> Date {
        calendar.date(from: DateComponents(year: 2026, month: month, day: day, hour: hour))!
    }

    func entry(_ id: String, on date: Date, _ sets: [PerformedSet], isDeload: Bool = false) -> ExerciseHistoryEntry {
        ExerciseHistoryEntry(exerciseID: id, date: date, targetReps: 5...8, targetRIR: 2, sets: sets, isDeload: isDeload)
    }

    func lift(on date: Date, imported: Bool = false, _ entries: [ExerciseHistoryEntry]) -> ExportSession {
        ExportSession(id: UUID(), date: date, modality: .strength, title: "Upper body", focus: .chest, minutes: 60, effort: 7, isImported: imported, lifts: entries)
    }

    func export(_ sessions: [ExportSession], bodyweight: [BodyweightReading] = [], since: Date? = nil) -> TrainingExport {
        TrainingExport(sessions: sessions, bodyweight: bodyweight, bodyweightKg: 80, since: since, now: date(12, 23, hour: 9), calendar: calendar)
    }

    @Test("Dates are the athlete's own days, in ISO 8601")
    func dates() {
        let result = export([lift(on: date(12, 20), [])], since: date(12, 1, hour: 0))
        #expect(result.exportedAt == "2026-12-23T09:00:00+13:00")
        #expect(result.from == "2026-12-01")
        #expect(result.to == "2026-12-23")
        #expect(result.sessions.map(\.date) == ["2026-12-20"])
    }

    @Test("A lift carries its sets, with reps in reserve only where rated")
    func sets() throws {
        let day = date(12, 20)
        let session = lift(on: day, [entry("bb-bench", on: day, [PerformedSet(weightKg: 81.25, reps: 8), PerformedSet(weightKg: 81.25, reps: 6, rir: 1)], isDeload: true)])
        let written = try #require(export([session]).sessions.first?.exercises?.first)
        #expect(written.name == ExerciseLibrary.exercise(id: "bb-bench")?.name)
        #expect(written.targetReps == "5-8")
        #expect(written.targetRir == 2)
        #expect(written.deload == true)
        #expect(written.sets == [.init(weightKg: 81.25, reps: 8, rir: nil), .init(weightKg: 81.25, reps: 6, rir: 1)])
    }

    @Test("A session's ID is written, and an edit does not change it")
    func stableID() throws {
        let day = date(12, 20), id = UUID()
        var session = ExportSession(id: id, date: day, modality: .strength, title: "Upper body", minutes: 60, lifts: [entry("bb-bench", on: day, [PerformedSet(weightKg: 80, reps: 8)])])
        let before = try #require(export([session]).sessions.first)
        session.minutes = 70
        session.date = date(12, 19)
        let after = try #require(export([session]).sessions.first)
        #expect(before.id == id.uuidString && after.id == id.uuidString)
        #expect(before != after)
        #expect(String(decoding: try export([session]).json(), as: UTF8.self).contains("\"id\":\"\(id.uuidString)\""))
    }

    @Test("An imported lift does not claim a target it never had")
    func importedLift() throws {
        let day = date(3, 1)
        let session = try #require(export([lift(on: day, imported: true, [entry("bb-bench", on: day, [PerformedSet(weightKg: 80, reps: 8)])])]).sessions.first)
        #expect(session.imported == true)
        #expect(session.exercises?.first?.targetReps == nil)
        #expect(session.exercises?.first?.targetRir == nil)
    }

    @Test("The range narrows sessions and bodyweight, but records stay all-time")
    func range() throws {
        let old = date(2, 1), recent = date(12, 10)
        let result = export(
            [lift(on: recent, [entry("bb-bench", on: recent, [PerformedSet(weightKg: 80, reps: 5, rir: 2)])]),
             lift(on: old, [entry("bb-bench", on: old, [PerformedSet(weightKg: 100, reps: 5, rir: 2)])])],
            bodyweight: [BodyweightReading(date: old, kilograms: 82), BodyweightReading(date: recent, kilograms: 80)],
            since: date(12, 1, hour: 0)
        )
        #expect(result.sessions.map(\.date) == ["2026-12-10"])
        #expect(result.bodyweight == [.init(date: "2026-12-10", weightKg: 80)])
        let bench = try #require(result.movements.first)
        #expect(bench.timesLogged == 2)
        #expect(bench.records.heaviestSet == .init(date: "2026-02-01", weightKg: 100, reps: 5))
        #expect(bench.records.bestEstimatedOneRepMax == .init(date: "2026-02-01", weightKg: 123.3))
    }

    @Test("Best reps leaves out a weight that a heavier one matched")
    func bestReps() throws {
        let first = date(12, 1), second = date(12, 8)
        let result = export([
            lift(on: first, [entry("bb-bench", on: first, [PerformedSet(weightKg: 80, reps: 8), PerformedSet(weightKg: 70, reps: 8), PerformedSet(weightKg: 60, reps: 12)])]),
            lift(on: second, [entry("bb-bench", on: second, [PerformedSet(weightKg: 80, reps: 8), PerformedSet(weightKg: 90, reps: 3)])]),
        ])
        let best = try #require(result.movements.first).records.bestRepsAtWeight
        #expect(best == [
            .init(date: "2026-12-08", weightKg: 90, reps: 3),
            .init(date: "2026-12-01", weightKg: 80, reps: 8),
            .init(date: "2026-12-01", weightKg: 60, reps: 12),
        ])
    }

    @Test("Bodyweight movements say so and estimate with bodyweight in")
    func bodyweightMovement() throws {
        let day = date(12, 20)
        let dip = try #require(export([lift(on: day, [entry("dip", on: day, [PerformedSet(weightKg: 0, reps: 10, rir: 0)])])]).movements.first)
        #expect(dip.weightMeans == "added to bodyweight")
        #expect(dip.records.heaviestSet.weightKg == 0)
        #expect(dip.records.bestEstimatedOneRepMax.weightKg == 106.7)
    }

    @Test("Bodyweight keeps the last reading of each day")
    func bodyweight() {
        let result = export([], bodyweight: [
            BodyweightReading(date: date(12, 20, hour: 20), kilograms: 80.96),
            BodyweightReading(date: date(12, 20, hour: 7), kilograms: 80.1),
            BodyweightReading(date: date(12, 19), kilograms: 80.4),
        ])
        #expect(result.bodyweight == [.init(date: "2026-12-19", weightKg: 80.4), .init(date: "2026-12-20", weightKg: 81)])
    }

    @Test("Runs carry distance, pace and heart rate, and no exercises")
    func run() throws {
        let run = ExportSession(id: UUID(), date: date(12, 21), modality: .running, title: "Easy run", minutes: 30, effort: 4, notes: "Windy", distanceKm: 5, averageHeartRate: 141.6, activeKilocalories: 320.2)
        let written = try #require(export([run]).sessions.first)
        #expect(written.paceSecondsPerKm == 360)
        #expect(written.averageHeartRateBpm == 142)
        #expect(written.activeEnergyKcal == 320)
        #expect(written.notes == "Windy")
        #expect(written.exercises == nil)
    }

    @Test("The JSON names its units, skips what was not recorded and repeats exactly")
    func json() throws {
        let day = date(12, 20)
        let result = export([lift(on: day, [entry("bb-bench", on: day, [PerformedSet(weightKg: 41.3, reps: 8)])])])
        let data = try result.json()
        #expect(try data == result.json())
        let text = String(decoding: data, as: UTF8.self)
        #expect(text.contains(#""sets":[{"reps":8,"weight_kg":41.3}]"#))
        #expect(text.contains(#""effort_rpe":7"#))
        #expect(!text.contains("null"))
        #expect(!text.contains("distance_km"))
        #expect(try JSONSerialization.jsonObject(with: data) is [String: Any])
    }

    @Test("No history still writes a file")
    func empty() throws {
        let result = export([])
        #expect(result.sessions.isEmpty && result.movements.isEmpty)
        #expect(try !result.json().isEmpty)
    }
}
