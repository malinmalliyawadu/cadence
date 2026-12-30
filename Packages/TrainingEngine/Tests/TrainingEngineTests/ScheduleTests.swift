import Foundation
import Testing
@testable import TrainingEngine

@Suite("Schedule edits")
struct ScheduleTests {
    static let calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Pacific/Auckland")!
        calendar.firstWeekday = 2
        return calendar
    }()
    let calendar = ScheduleTests.calendar
    let id = UUID(uuidString: "11111111-1111-4111-8111-111111111111")!, other = UUID(uuidString: "22222222-2222-4222-8222-222222222222")!, editID = UUID(uuidString: "33333333-3333-4333-8333-333333333333")!

    func day(_ text: String) -> Date { ScheduleDay.date(text, in: calendar)! }

    /// Wednesday 6 January 2027, in a week and the next that are both planned.
    func rules(_ sessions: [ScheduledSession], today: String = "2027-01-06", settings: [String: ExerciseSettings] = [:], equipment: Set<Equipment> = Set(Equipment.allCases),
               always: Set<String> = [], left: [UUID: String] = [:]) -> ScheduleRules {
        ScheduleRules(sessions: sessions, today: day(today), plannedWeeks: [day("2027-01-04"), day("2027-01-11")], unavailableDays: [6], equipment: equipment,
                      settings: settings, alwaysIncluded: always, leftByEdits: left, calendar: calendar)
    }

    func lift(_ exercises: [String] = ["bb-bench", "cable-fly"], on date: String = "2027-01-07", status: ScheduledSession.Status = .planned) -> ScheduledSession {
        ScheduledSession(id: id, date: day(date).addingTimeInterval(6 * 3600), modality: .strength, title: "Upper body", status: status, minutes: 50, half: .upper, focus: .chest,
                         lifts: exercises.map { .init(exerciseID: $0, sets: 3, reps: 6...8, rir: 2, weightKg: 80) })
    }

    func run(on date: String = "2027-01-08") -> ScheduledSession {
        ScheduledSession(id: other, date: day(date).addingTimeInterval(6 * 3600), modality: .running, title: "Easy run", minutes: 40, runKind: .easy)
    }

    func edit(_ session: ScheduledSession, _ changes: String, kind: String = "edit", version: String? = nil) throws -> ScheduleEdit {
        try read("""
        {"id":"\(editID)","kind":"\(kind)","session_id":"\(session.id)","date":"2027-01-07","reason":"Testing","version":"\(version ?? session.version(calendar: calendar))","changes":[\(changes)]}
        """)
    }

    func read(_ json: String) throws -> ScheduleEdit {
        let waiting = try #require(ScheduleEdit.waiting(in: Data(#"{"edits":[\#(json)]}"#.utf8)))
        return try #require(waiting.first?.edit)
    }

    func why(_ rules: ScheduleRules, _ edit: ScheduleEdit) -> String? {
        if case .failure(let rejection) = rules.plan(for: edit) { rejection.why } else { nil }
    }

    @Test("Changes are worked through in order, down to the exercises the session ends with")
    func inOrder() throws {
        let session = lift(["bb-bench", "cable-fly", "dip"])
        let asked = try edit(session, """
        {"action":"swap_exercise","exercise_id":"dip","new_exercise_id":"hs-chest-press","sets":4},{"action":"change_exercise","exercise_id":"hs-chest-press","weight_kg":60},
        {"action":"remove_exercise","exercise_id":"cable-fly"},{"action":"add_exercise","exercise_id":"db-flat-press","position":1},
        {"action":"reorder_exercises","exercise_ids":["bb-bench","db-flat-press","hs-chest-press"]},{"action":"move","date":"2027-01-09"}
        """)
        guard case .success(.change(let changed, let slots?, nil, let to)) = rules([session]).plan(for: asked) else { Issue.record("Turned down"); return }
        #expect(changed == id && to == day("2027-01-09"))
        #expect(slots.map(\.exerciseID) == ["bb-bench", "db-flat-press", "hs-chest-press"] && slots.map(\.origin) == [0, nil, 2])
        #expect(slots[2].replaces == "dip" && slots[2].target == .init(sets: 4, weightKg: 60) && slots[0].target == nil)
    }

    @Test("An edit based on an older version is turned down, but a weight Cadence moved is not a new version")
    func clashes() throws {
        let before = lift()
        let asked = try edit(before, #"{"action":"remove_exercise","exercise_id":"cable-fly"}"#)
        var recovered = before
        recovered.lifts[0].weightKg = 72.5
        recovered.minutes = 48
        #expect(why(rules([recovered]), asked) == nil)
        var changes: [ScheduledSession] = []
        for change in [{ $0.lifts[0].sets = 4 }, { $0.lifts.swapAt(0, 1) }, { $0.focus = .back }, { $0.date = day("2027-01-08") }, { $0.lifts[1].exerciseID = "dip" },
                       { $0.lifts[0].setsByHand = [.init(index: 0, weightKg: 85, reps: 5)] }, { $0.lifts[0].isWeightFixed = true }] as [(inout ScheduledSession) -> Void] {
            var session = before
            change(&session)
            changes.append(session)
        }
        for session in changes { #expect(why(rules([session]), asked)?.contains("changed in Cadence") == true) }
        #expect(why(rules([]), asked)?.contains("no longer in the schedule") == true)
    }

    @Test("Started, finished, skipped and past sessions are never touched")
    func leftAlone() throws {
        for (status, words) in [(ScheduledSession.Status.inProgress, "already started"), (.completed, "finished"), (.skipped, "skipped")] {
            let session = lift(status: status)
            #expect(why(rules([session]), try edit(session, #"{"action":"remove_exercise","exercise_id":"cable-fly"}"#))?.contains(words) == true)
            #expect(why(rules([session]), try edit(session, "", kind: "skip"))?.contains(words) == true)
        }
        let past = lift(on: "2027-01-05")
        #expect(why(rules([past]), try edit(past, "", kind: "skip"))?.contains("passed") == true)
    }

    @Test("Disliked and excluded movements can be taken out, never put in")
    func disliked() throws {
        let session = lift(["bb-bench", "dip"])
        for (level, words) in [(SuggestionLevel.never, "Never"), (.less, "Less often")] {
            let rules = rules([session], settings: ["cable-fly": .init(suggestion: level), "dip": .init(suggestion: level)])
            #expect(why(rules, try edit(session, #"{"action":"add_exercise","exercise_id":"cable-fly"}"#))?.contains(words) == true)
            #expect(why(rules, try edit(session, #"{"action":"swap_exercise","exercise_id":"bb-bench","new_exercise_id":"cable-fly"}"#))?.contains(words) == true)
            #expect(why(rules, try edit(session, #"{"action":"remove_exercise","exercise_id":"dip"}"#)) == nil)
            #expect(why(rules, try edit(session, #"{"action":"swap_exercise","exercise_id":"dip","new_exercise_id":"hs-chest-press"}"#)) == nil)
        }
        // Being in every session wins, as it does for the planner, and a cleared dislike is gone.
        #expect(why(rules([session], settings: ["cable-fly": .init(suggestion: .less)], always: ["cable-fly"]), try edit(session, #"{"action":"add_exercise","exercise_id":"cable-fly"}"#)) == nil)
        #expect(why(rules([session], settings: ["cable-fly": .standard]), try edit(session, #"{"action":"add_exercise","exercise_id":"cable-fly"}"#)) == nil)
        #expect(why(rules([session], equipment: [.barbell]), try edit(session, #"{"action":"add_exercise","exercise_id":"cable-fly"}"#))?.contains("turned off") == true)
    }

    @Test("Impossible values and exercises are turned down", arguments: [
        #"{"action":"change_exercise","exercise_id":"bb-bench","sets":0}"#, #"{"action":"change_exercise","exercise_id":"bb-bench","weight_kg":81}"#,
        #"{"action":"change_exercise","exercise_id":"bb-bench","weight_kg":-5}"#, #"{"action":"change_exercise","exercise_id":"bb-bench","min_reps":8,"max_reps":5}"#,
        #"{"action":"change_exercise","exercise_id":"bb-bench","min_reps":8}"#, #"{"action":"change_exercise","exercise_id":"bb-bench"}"#,
        #"{"action":"change_exercise","exercise_id":"bb-bench","rir":9}"#, #"{"action":"add_exercise","exercise_id":"made-up"}"#, #"{"action":"add_exercise","exercise_id":"leg-press"}"#,
        #"{"action":"add_exercise","exercise_id":"cable-fly"}"#, #"{"action":"remove_exercise","exercise_id":"dip"}"#, #"{"action":"reorder_exercises","exercise_ids":["bb-bench"]}"#,
        #"{"action":"change_run","minutes":40}"#, #"{"action":"move","date":"2027-01-05"}"#, #"{"action":"move","date":"2027-01-10"}"#, #"{"action":"move","date":"2027-01-19"}"#,
        #"{"action":"move","date":"2027-02-30"}"#, #"{"action":"move","date":"2027-01-07"}"#,
        #"{"action":"remove_exercise","exercise_id":"bb-bench"},{"action":"remove_exercise","exercise_id":"cable-fly"}"#, "",
    ])
    func impossible(_ changes: String) throws {
        let session = lift()
        #expect(why(rules([session]), try edit(session, changes)) != nil)
    }

    @Test("Runs change type, workout and minutes")
    func runs() throws {
        let session = run()
        #expect(rules([session]).plan(for: try edit(session, #"{"action":"change_run","run_type":"quality","workout":"speed","minutes":50}"#))
            == .success(.change(other, slots: nil, run: .init(kind: .quality, workout: .speed, minutes: 50), day: nil)))
        for bad in [#"{"action":"change_run","workout":"speed"}"#, #"{"action":"change_run","minutes":5}"#, #"{"action":"change_run"}"#, #"{"action":"add_exercise","exercise_id":"dip"}"#] {
            #expect(why(rules([session]), try edit(session, bad)) != nil)
        }
    }

    @Test("A session is added only to the day as it was seen, whatever earlier edits did to it")
    func adding() throws {
        let there = run(), seen = there.version(calendar: calendar)
        let asked = try read(#"{"id":"\#(editID)","kind":"add","session_id":"\#(editID)","date":"2027-01-08","reason":"More","day":[{"id":"\#(other)","version":"\#(seen)"}],"type":"yoga"}"#)
        #expect(rules([there]).plan(for: asked) == .success(.add(.yoga, day: day("2027-01-08"), focus: nil, slots: nil, run: .init())))
        #expect(why(rules([there, lift(on: "2027-01-08")]), asked)?.contains("changed") == true)
        #expect(why(rules([]), asked)?.contains("changed") == true)
        // An earlier edit moved the run away. The athlete has done nothing, so it still goes in.
        let moved = run(on: "2027-01-09")
        #expect(why(rules([moved]), asked) != nil)
        #expect(why(rules([moved], left: [other: moved.version(calendar: calendar)]), asked) == nil)
        var added = there
        added.id = editID
        #expect(why(rules([there, added]), asked) != nil)
    }

    @Test("An edit this version cannot read keeps its ID, and an answer that is not the server's is nil")
    func unreadable() throws {
        let waiting = try #require(ScheduleEdit.waiting(in: Data(#"{"edits":[{"id":"\#(editID)","kind":"teleport"}]}"#.utf8)))
        #expect(waiting.count == 1 && waiting[0].id == editID && waiting[0].edit == nil)
        #expect(ScheduleEdit.waiting(in: Data("<html>".utf8)) == nil)
    }

    @Test("Days hold through both New Zealand clock changes", arguments: ["2026-09-26", "2026-09-27", "2026-09-28", "2026-04-04", "2026-04-05", "2026-04-06"])
    func daylightSaving(_ text: String) throws {
        let start = day(text)
        #expect(calendar.component(.hour, from: start) == 0 && ScheduleDay.string(start, in: calendar) == text)
        for hour in [0, 6, 23] { #expect(ScheduleDay.string(calendar.date(bySettingHour: hour, minute: 30, second: 0, of: start)!, in: calendar) == text) }
        // The day after is a calendar day on, though the clocks make it 23 or 25 hours.
        var rules = rules([], today: text)
        rules.plannedWeeks = Set((0..<3).map { calendar.date(byAdding: .day, value: 7 * $0 - (calendar.component(.weekday, from: start) + 5) % 7, to: start)! })
        rules.unavailableDays = []
        let next = calendar.date(byAdding: .day, value: 1, to: start)!
        let asked = try read(#"{"id":"\#(editID)","kind":"add","session_id":"\#(editID)","date":"\#(ScheduleDay.string(next, in: calendar))","reason":"More","day":[],"type":"yoga"}"#)
        #expect(rules.plan(for: asked) == .success(.add(.yoga, day: next, focus: nil, slots: nil, run: .init())))
    }

    @Test("What changed reads as words")
    func words() {
        let before = lift(["bb-bench", "cable-fly", "dip"])
        var after = lift(["bb-bench", "hs-chest-press", "db-flat-press"], on: "2027-01-09")
        after.lifts[0].weightKg = 82.5
        after.lifts[0].sets = 4
        #expect(ScheduleWords.changes(from: before, to: after, swaps: ["hs-chest-press": "cable-fly"], calendar: calendar) == [
            "Moved to Saturday from Thursday", "Barbell Bench Press: 4 sets, was 3; 82.5 kg, was 80 kg",
            "Hammer Strength Chest Press in place of Cable Fly: 3 sets of 6 to 8 at 80 kg", "Added Flat Dumbbell Press: 3 sets of 6 to 8 at 80 kg", "Removed Weighted Dip",
        ])
        #expect(ScheduleWords.changes(from: nil, to: after, calendar: calendar) == ["Added to your week"])
        var skipped = before
        skipped.status = .skipped
        #expect(ScheduleWords.changes(from: before, to: skipped, calendar: calendar) == ["Skipped"])
    }

    @Test("The export has every exercise and setting in Cadence's own words, and leaves out what it does not have")
    func export() throws {
        let settings: [String: ExerciseSettings] = [
            "dip": .init(suggestion: .less), "cable-fly": .init(suggestion: .never), "leg-press": .init(suggestion: .more),
            "bb-bench": .init(incrementKg: 1.25, minimumWeightKg: 20, startingWeightKg: 45, scheme: .init(sets: 5, reps: 5...5, rir: 1), restSeconds: 210, warmUp: .always),
        ]
        func export(_ sessions: [ScheduledSession], now: String = "2027-01-06", results: [ScheduleExport.Result] = []) -> ScheduleExport {
            ScheduleExport(sessions: sessions, extras: [other: .init(pace: .init(fastest: 300, slowest: 329.6), edits: [(editID, "Testing")])], settings: settings, notes: ["bb-bench": "Pins at 4", "dip": ""], alwaysIncluded: ["bb-bench"],
                           equipment: [.barbell, .cable], nextUpper: .back, nextLower: .glutes, unavailableDays: [6], plannedWeeks: [day("2027-01-04")], editing: true, results: results,
                           now: day(now).addingTimeInterval(9 * 3600), calendar: calendar)
        }
        var session = lift()
        session.lifts[1].weightKg = nil
        let sent = export([run(), session, lift(on: "2027-01-05")])
        let json = try #require(JSONSerialization.jsonObject(with: sent.json()) as? [String: Any])
        #expect(json["from"] as? String == "2027-01-06" && json["planned_weeks"] as? [String] == ["2027-01-04"] && json["sent_at"] as? String == "2027-01-05T20:00:00.000Z")
        let sessions = try #require(json["sessions"] as? [[String: Any]])
        #expect(sessions.map { $0["type"] as? String } == ["strength", "running"])
        #expect(sessions[0]["final"] as? Bool == false && sessions[1]["final"] as? Bool == true)
        let lifts = try #require(sessions[0]["exercises"] as? [[String: Any]])
        #expect(lifts[0]["weight_kg"] as? Double == 80 && lifts[1]["weight_kg"] == nil && lifts[0]["min_reps"] as? Int == 6)
        #expect(sessions[1]["pace_per_km"] as? [String: String] == ["fastest": "5:00", "slowest": "5:30"])
        #expect(sessions[1]["distance_km"] == nil && sessions[1]["exercises"] == nil && (sessions[1]["edited_by_claude"] as? [[String: String]])?.first?["reason"] == "Testing")
        let exercises = Dictionary(uniqueKeysWithValues: try #require(json["exercises"] as? [[String: Any]]).map { ($0["id"] as! String, $0) })
        #expect(exercises.count == ExerciseLibrary.all.count)
        #expect(["dip", "cable-fly", "leg-press", "bb-bench", "cg-bench"].map { exercises[$0]?["suggest_it"] as? String } == ["less_often", "never", "more_often", "every_session", "normally"])
        let own = try #require(exercises["bb-bench"]?["own_settings"] as? [String: Any])
        #expect(own["weight_step_kg"] as? Double == 1.25 && own["sets"] as? Int == 5 && own["rest_seconds"] as? Int == 210 && own["warm_up"] as? String == "always" && own.count == 9)
        #expect(exercises["bb-bench"]?["note"] as? String == "Pins at 4" && exercises["dip"]?["note"] == nil && exercises["dip"]?["own_settings"] == nil)
        let general = try #require(json["settings"] as? [String: Any])
        #expect(general["equipment_available"] as? [String] == ["barbell", "cable"] && general["unavailable_days"] as? [String] == ["Sunday"])
        // The same schedule sent later is the same; another day or an edit's outcome aside, only a change makes a new one.
        var later = export([run(), session], results: [.init(id: editID, status: .applied)])
        later.sentAt = "later"
        #expect(try later.fingerprint() == sent.fingerprint())
        #expect(try export([session]).fingerprint() != sent.fingerprint())
    }

    @Test("The schedule goes beside the address for training, and only the right answer counts")
    func server() {
        for (address, wanted) in [("https://a.nz/cadence/workouts", "https://a.nz/cadence/schedule"), ("https://a.nz", "https://a.nz/schedule"), ("https://a.nz/x/?b=1", "https://a.nz/schedule")] {
            #expect(ServerAddress.beside(URL(string: address)!, "schedule").absoluteString == wanted)
        }
        #expect(ScheduleReply(status: 200, body: Data(#"{"stored":false,"sessions":0,"results":0}"#.utf8)) == .accepted)
        #expect(ScheduleReply(status: 200, body: Data("<html>".utf8)) == .notSupported && ScheduleReply(status: 404, body: Data()) == .notSupported)
        #expect(ScheduleReply(status: 401, body: Data()) == .keyRefused && ScheduleReply(status: 400, body: Data()) == .rejected(status: 400) && ScheduleReply(status: 502, body: Data()) == .tryLater(status: 502))
    }
}
