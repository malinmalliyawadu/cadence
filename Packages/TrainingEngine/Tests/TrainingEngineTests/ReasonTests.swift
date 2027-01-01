import Foundation
import Testing
@testable import TrainingEngine

@Suite("Why targets are what they are")
struct ReasonTests {
    let calendar = ScheduleTests.calendar
    let bench = ExerciseLibrary.exercise(id: "bb-bench")!
    let id = UUID(uuidString: "11111111-1111-4111-8111-111111111111")!

    func day(_ text: String) -> Date { ScheduleDay.date(text, in: calendar)!.addingTimeInterval(18 * 3600) }

    func entry(_ on: String, _ kg: Double = 100, _ reps: [Int] = [7, 7, 7, 8], rir: Int? = 2, target: ClosedRange<Int> = 5...8, isDeload: Bool = false) -> ExerciseHistoryEntry {
        ExerciseHistoryEntry(exerciseID: "bb-bench", date: day(on), targetReps: target, targetRIR: 2,
                             sets: reps.enumerated().map { PerformedSet(weightKg: kg, reps: $1, rir: $0 == reps.count - 1 ? rir : nil) }, isDeload: isDeload)
    }

    func next(_ history: [ExerciseHistoryEntry], readiness: Double = 1, reason: String? = nil, load: Double? = nil) -> ProgressionResult {
        Progression.nextLoad(for: bench, history: history, repRange: 5...8, targetRIR: 2, readiness: readiness, readinessReason: reason, loadReadiness: load)
    }

    /// The schedule's JSON for one lift, as the server gets it.
    func sent(_ lift: ScheduledSession.Lift, sharesRecovery: Bool = false) throws -> [String: Any] {
        let session = ScheduledSession(id: id, date: day("2027-01-07"), modality: .strength, title: "Upper body", minutes: 50, half: .upper, focus: .chest, lifts: [lift])
        let json = try export([session], sharesRecovery: sharesRecovery)
        let sessions = try #require(json["sessions"] as? [[String: Any]])
        return try #require((sessions.first?["exercises"] as? [[String: Any]])?.first)
    }

    func export(_ sessions: [ScheduledSession], extras: [UUID: ScheduleExport.Extra] = [:], planned: [String] = ["2027-01-04"], preview: SchedulePreview? = nil, sharesRecovery: Bool = false,
                recovery: RecoveryStatus? = nil, now: String = "2027-01-06") throws -> [String: Any] {
        let export = ScheduleExport(sessions: sessions, extras: extras, settings: [:], notes: [:], alwaysIncluded: [], equipment: Set(Equipment.allCases), nextUpper: .back, nextLower: .glutes,
                                    unavailableDays: [], plannedWeeks: Set(planned.map { ScheduleDay.date($0, in: calendar)! }), editing: true, results: [], preview: preview, sharesRecovery: sharesRecovery,
                                    recovery: recovery, now: day(now), calendar: calendar)
        return try #require(JSONSerialization.jsonObject(with: export.json()) as? [String: Any])
    }

    func lift(_ result: ProgressionResult, slot: SlotName = .focusOpener) -> ScheduledSession.Lift {
        .init(exerciseID: "bb-bench", sets: 4, reps: 5...8, rir: 2, weightKg: result.weightKg,
              reason: TargetReason(slot: .init(name: slot, scheme: .init(sets: 4, reps: 5...8, rir: 2)), schemeFrom: .slot, weight: result.reason))
    }

    // MARK: Progression

    @Test("A normal progression says which rule, which session and what changed")
    func progression() throws {
        let result = next([entry("2026-12-20", 97.5), entry("2026-12-28", 100, [8, 8, 8, 8], rir: 3)])
        #expect(result.decision == .increase && result.reason.source == .progression && result.reason.rule == .easierThanTarget)
        let exercise = try sent(lift(result)), why = try #require(exercise["why"] as? [String: Any])
        #expect(why["known"] as? Bool == true && why["sets_from"] as? String == "slot" && why["weight_from"] as? String == "progression" && why["rule"] as? String == "easier_than_target")
        #expect((why["slot"] as? [String: Any])?["name"] as? String == "focus_opener")
        let based = try #require(why["based_on"] as? [String: Any])
        #expect(based["date"] as? String == "2026-12-28" && (based["sets"] as? [[String: Any]])?.count == 4 && based["rir_assumed"] == nil)
        #expect(why["estimated_max_date"] as? String == "2026-12-28")
        let change = try #require(why["change_since_then"] as? [String: Any])
        #expect(change["weight_kg"] as? Double == result.weightKg! - 100 && change["weight_kg"] as? Double ?? 0 > 0 && change["sets"] as? Int == 0)
        #expect(exercise["lowered"] == nil && exercise["original_weight_kg"] == nil)
    }

    @Test("An unrated session says its last set was taken to be on target")
    func assumed() throws {
        let why = try #require(try sent(lift(next([entry("2026-12-28", rir: nil)])))["why"] as? [String: Any])
        #expect((why["based_on"] as? [String: Any])?["rir_assumed"] as? Bool == true)
    }

    @Test("A deload says it is one, and the estimate it came off, not always the last session's")
    func deload() throws {
        let stall = [entry("2026-12-07", 102.5), entry("2026-12-14"), entry("2026-12-21")]
        let result = next(stall, readiness: 0.9, reason: "HRV is below your normal range")
        #expect(result.decision == .deload && result.reason.source == .deload && result.reason.rule == .deloadAfterStall)
        // Light already, so nothing more comes off.
        #expect(result.reason.cuts.isEmpty && result.weightKg == next(stall).weightKg)
        let why = try #require(try sent(lift(result))["why"] as? [String: Any])
        #expect(why["weight_from"] as? String == "deload" && why["estimated_max_date"] as? String == "2026-12-07" && (why["based_on"] as? [String: Any])?["date"] as? String == "2026-12-21")
        let back = next(stall + [entry("2026-12-28", result.weightKg!, isDeload: true)])
        #expect(back.reason.rule == .resumeAfterDeload && back.reason.basedOn?.wasDeload == true)
    }

    @Test("A starting weight says whose it is")
    func starting() {
        #expect(next([]).reason.source == .defaultStartingWeight && next([]).reason.rule == .firstTime && next([]).reason.basedOn == nil)
        let own = bench.configured(with: .init(startingWeightKg: 45))
        #expect(Progression.nextLoad(for: own, history: [], repRange: 5...8, targetRIR: 2).reason.source == .ownStartingWeight)
        let none = bench.configured(with: .init(startingWeightKg: 0))
        let result = Progression.nextLoad(for: none, history: [], repRange: 5...8, targetRIR: 2, readiness: 0.9)
        #expect(result.weightKg == nil && result.reason.source == .noHistory && result.reason.earnedKg == nil)
    }

    @Test("The generator says which slot a movement fills, and whose sets and reps they are")
    func slots() {
        let own = SetScheme(sets: 5, reps: 5...5, rir: 1)
        let plain = WorkoutGenerator.generate(StrengthSessionRequest(half: .upper, focus: .chest))
        #expect(plain.prescriptions.first?.reason.slot?.name == .focusOpener)
        #expect(plain.prescriptions.allSatisfy { $0.reason.slot != nil && $0.reason.setsFrom == .slot && $0.reason.slot?.scheme == $0.plannerScheme })
        let opener = plain.prescriptions[0].exercise.id
        let mine = WorkoutGenerator.generate(StrengthSessionRequest(half: .upper, focus: .chest, setReduction: 1, settings: [opener: .init(scheme: own)])).prescriptions[0]
        #expect(mine.exercise.id == opener && mine.reason.setsFrom == .ownSettings && mine.reason.repsFrom == .ownSettings && mine.reason.setsTakenOff == 1 && mine.sets == 4)
        let request = StrengthSessionRequest(half: .upper, focus: .chest)
        #expect(WorkoutGenerator.prescription(adding: bench, for: request).reason.slot?.name == .addedByRole)
    }

    // MARK: Cuts

    @Test("A cut comes off what was earned, so a low day never asks for more")
    func neverHeavier() {
        // Holding at 100 kg, though the estimate alone would put 107.5 on the bar. 5% used to come off that, and give 102.5.
        let history = [entry("2026-12-28")]
        #expect(next(history).weightKg == 100)
        let low = next(history, readiness: 0.95, reason: "HRV is below your normal range")
        #expect(low.weightKg == 95 && low.reason.earnedKg == 100)
        #expect(low.reason.cuts == [.init(cause: .recovery, percent: 5, fromKg: 100, toKg: 95, detail: "HRV is below your normal range")])
        for kg in stride(from: 2.5, through: 140, by: 2.5) {
            for reps in 4...12 {
                for rir in 0...5 {
                    for factor in [0.95, 0.9, 0.85] {
                        let history = [entry("2026-12-28", kg, [reps, reps, reps], rir: rir)]
                        let fresh = next(history).weightKg!, cut = next(history, readiness: factor).weightKg!
                        #expect(cut <= fresh && cut >= 0, "\(kg) kg, \(reps) reps, \(rir) RIR at \(factor): \(cut), fresh \(fresh)")
                        // Never more than half a step past the percentage.
                        #expect(cut >= fresh * factor - bench.incrementKg / 2 - 0.001, "\(kg) kg at \(factor): \(cut), fresh \(fresh)")
                    }
                }
            }
        }
    }

    @Test("A light weight with no lighter step close enough stays, and says so")
    func tooLight() {
        let result = next([entry("2026-12-28", 10)], readiness: 0.95, reason: "HRV is below your normal range")
        #expect(result.weightKg == 10 && result.reason.cuts.isEmpty && result.rationale.contains("no lighter weight is close enough"))
    }

    @Test("Training load and recovery are told apart, and only the larger of the two counts")
    func twoCauses() throws {
        let history = [entry("2026-12-28", 150)]
        let both = next(history, readiness: 0.95, reason: "sleep was short", load: 0.95)
        #expect(both.reason.cuts.map(\.cause) == [.trainingLoad])
        let more = next(history, readiness: 0.9, reason: "sleep was short", load: 0.95)
        // Two steps of 2.5 kg is as far as one session goes.
        #expect(more.weightKg == 145 && more.reason.cuts.map(\.cause) == [.trainingLoad])
        let wide = bench.configured(with: .init(incrementKg: 10))
        let split = Progression.nextLoad(for: wide, history: history, repRange: 5...8, targetRIR: 2, readiness: 0.9, readinessReason: "sleep was short", loadReadiness: 0.95)
        #expect(split.reason.cuts.map(\.cause) == [.trainingLoad, .recovery] && split.reason.cuts[0].toKg == split.reason.cuts[1].fromKg && split.reason.cuts[1].toKg == split.weightKg)
    }

    @Test("A session lowered on the day sends both weights, and why only if recovery is shared")
    func lowered() throws {
        let result = next([entry("2026-12-28")], readiness: 0.95, reason: "HRV is below your normal range")
        let shared = try sent(lift(result), sharesRecovery: true), cut = try #require((shared["lowered"] as? [[String: Any]])?.first)
        #expect(shared["weight_kg"] as? Double == 95 && shared["original_weight_kg"] as? Double == 100)
        #expect(cut["because"] as? String == "recovery" && cut["why"] as? String == "HRV is below your normal range" && cut["percent"] as? Int == 5)
        let quiet = try sent(lift(result)), hidden = try #require((quiet["lowered"] as? [[String: Any]])?.first)
        #expect(quiet["original_weight_kg"] as? Double == 100 && hidden["because"] as? String == "not_shared" && hidden["why"] == nil)
    }

    // MARK: Kept reasons

    @Test("A reason survives being stored, and a session without one is unknown, never guessed")
    func stored() throws {
        let reason = try #require(lift(next([entry("2026-12-28")], readiness: 0.95, reason: "sleep was short")).reason)
        #expect(try JSONDecoder().decode(TargetReason.self, from: JSONEncoder().encode(reason)) == reason)
        let old = try sent(.init(exerciseID: "bb-bench", sets: 3, reps: 6...8, rir: 2, weightKg: 80))
        #expect((old["why"] as? [String: Any])?.count == 1 && (old["why"] as? [String: Any])?["known"] as? Bool == false)
    }

    @Test("Set by hand and by Claude are told apart")
    func byWhom() throws {
        var reason = try #require(lift(next([entry("2026-12-28")])).reason)
        reason.setsFrom = .athlete
        reason.repsFrom = .claude
        reason.weight = .claude(editID: id)
        let why = try #require(try sent(.init(exerciseID: "bb-bench", sets: 5, reps: 5...5, rir: 2, weightKg: 102.5, isWeightFixed: true, reason: reason))["why"] as? [String: Any])
        #expect(why["sets_from"] as? String == "athlete" && why["reps_from"] as? String == "claude" && why["rir_from"] as? String == "slot")
        #expect(why["weight_from"] as? String == "claude" && why["rule"] as? String == "asked_for" && why["edit_id"] as? String == id.uuidString && why["based_on"] == nil)
    }

    @Test("A reason is never a new version, so edits already waiting still fit")
    func version() {
        let plain = ScheduledSession(id: id, date: day("2027-01-07"), modality: .strength, title: "Upper body", minutes: 50, lifts: [.init(exerciseID: "bb-bench", sets: 4, reps: 5...8, rir: 2, weightKg: 100)])
        var explained = plain
        explained.lifts = [lift(next([entry("2026-12-28")]))]
        explained.recoveryPercentOff = 5
        explained.runReason = .unknown
        #expect(plain.version(calendar: calendar) == explained.version(calendar: calendar))
    }

    // MARK: Runs

    @Test("A run's minutes come with the sum behind them, and its pace with the run it is from")
    func runs() throws {
        let steady = (1..<84).map { LoadEntry(date: day("2027-01-04").addingTimeInterval(-Double($0) * 86_400), modality: .strength, load: 300) }
        let state = PlanState(preferences: PlannerPreferences(weekStart: day("2027-01-04"), strengthSessions: 2, easyRuns: 1, includeLongRun: true, includeQualityRun: true, yogaSessions: 1), bodyweightKg: 75,
                              hasRaceGoal: true, upperFocus: .chest, lowerFocus: .quads, load: steady)
        let monday = ScheduleDay.date("2027-01-04", in: calendar)!
        let drafts = state.draftWeek(starting: monday, from: monday, calendar: calendar).sessions.filter { $0.runKind != nil }
        #expect(drafts.count == 3)
        for draft in drafts {
            let budget = try #require(draft.runReason?.budget)
            #expect(draft.planned.plannedMinutes >= budget.shortestMinutes && draft.planned.plannedMinutes <= budget.longestMinutes)
            let limited = min(max(budget.minutesBeforeLimits, budget.shortestMinutes), budget.longestMinutes)
            #expect(abs(draft.planned.plannedMinutes - limited) <= 2.5)
            #expect(budget.usualWeekLoad != nil && abs(budget.usualWeekLoad! * budget.factor! - budget.weekLoad) < 0.001)
        }
        #expect(drafts.first { $0.runKind == .quality }?.runReason?.workoutFrom == .raceGoalRotation)

        let fast = RunEffort(date: day("2026-12-20"), distanceKm: 5, minutes: 25), slow = RunEffort(date: day("2026-12-30"), distanceKm: 8, minutes: 52), old = RunEffort(date: day("2026-09-01"), distanceKm: 5, minutes: 20)
        let pace = RunPacing.paceReason(for: .easy, workout: nil, runs: [slow, fast, old], asOf: day("2027-01-08"))
        #expect(pace.run == fast && pace.share == 0.65...0.74 && pace.fitness == RunPacing.fitness(from: [slow, fast, old], asOf: day("2027-01-08")))
        let session = ScheduledSession(id: id, date: day("2027-01-08"), modality: .running, title: "Easy run", minutes: 40, runKind: .easy, runReason: drafts[0].runReason)
        let json = try export([session], extras: [id: .init(pace: .init(fastest: 300, slowest: 330), paceReason: pace)])
        let why = try #require((json["sessions"] as? [[String: Any]])?.first?["why"] as? [String: Any])
        #expect(why["minutes_from"] as? String == "week_load" && why["budget"] != nil)
        #expect((why["pace"] as? [String: Any])?["percent_of_fitness"] as? [Int] == [65, 74] && ((why["pace"] as? [String: Any])?["run"] as? [String: Any])?["date"] as? String == "2026-12-20")
        #expect(RunPacing.paceReason(for: .easy, workout: nil, runs: [old], asOf: day("2027-01-08")).run == nil)
    }

    // MARK: Recovery

    @Test("Recovery says what it was worked out from and when, and what was missing")
    func recovery() throws {
        let now = day("2027-01-06")
        func back(_ days: Int) -> Date { now.addingTimeInterval(-Double(days) * 86_400) }
        var readings = RecoveryReadings()
        readings.hrv = (0...60).map { .init(date: back($0), value: $0 < 7 ? 45 : 60 + Double($0 % 3)) }
        let status = RecoveryAnalysis.status(from: readings, asOf: now, calendar: calendar)
        let json = try export([], sharesRecovery: true, recovery: status), recovery = try #require(json["recovery"] as? [String: Any])
        #expect(json["recovery_sharing"] as? Bool == true && recovery["level"] as? String == "low" && recovery["points"] as? Int == 2 && recovery["percent_off"] as? Int == 5 && recovery["day"] as? String == "2027-01-06")
        let hrv = try #require(recovery["hrv"] as? [String: Any])
        let measured = try #require(hrv["measured"] as? [String: Any])
        #expect(measured["from"] as? String == "2026-12-31" && measured["to"] as? String == "2027-01-06" && measured["days_with_readings"] as? Int == 7)
        #expect((hrv["usual_from"] as? [String: Any])?["to"] as? String == "2026-12-30")
        #expect(recovery["sleep"] == nil && (recovery["missing"] as? [[String: String]])?.compactMap { $0["input"] } == ["resting_heart_rate", "sleep"])
        #expect(((recovery["rule"] as? [String: Any])?["levels"] as? [[String: Any]])?.compactMap { $0["percent_off"] as? Int } == [0, 0, 5, 10])

        // Nothing to go by is not the same as recovered.
        let nothing = try #require(try export([], sharesRecovery: true, recovery: RecoveryAnalysis.status(from: RecoveryReadings(), asOf: now, calendar: calendar))["recovery"] as? [String: Any])
        #expect(nothing["level"] == nil && nothing["percent_off"] as? Int == 0 && (nothing["missing"] as? [Any])?.count == 3)
    }

    @Test("Without the switch, nothing about recovery leaves the phone")
    func recoveryOff() throws {
        let status = RecoveryAnalysis.status(from: RecoveryReadings(), asOf: day("2027-01-06"), calendar: calendar)
        var session = ScheduledSession(id: id, date: day("2027-01-07"), modality: .strength, title: "Upper body", minutes: 50,
                                       lifts: [lift(next([entry("2026-12-28")], readiness: 0.95, reason: "HRV is below your normal range"))])
        session.recoveryPercentOff = 5
        let json = try export([session], recovery: status)
        #expect(json["recovery"] == nil && json["recovery_sharing"] as? Bool == false)
        let text = String(decoding: try JSONSerialization.data(withJSONObject: json["sessions"]!), as: UTF8.self)
        #expect(!text.contains("HRV") && !text.contains("recovery_percent_off") && !text.contains("\"because\":\"recovery\""))
    }

    // MARK: The preview

    var state: PlanState {
        PlanState(preferences: PlannerPreferences(weekStart: day("2027-01-04"), strengthSessions: 4, easyRuns: 1, includeLongRun: true, yogaSessions: 1), bodyweightKg: 75, lastHalf: .lower, upperFocus: .chest, lowerFocus: .quads,
                  history: [entry("2026-12-28")], load: (1..<60).map { LoadEntry(date: day("2027-01-04").addingTimeInterval(-Double($0) * 86_400), modality: .strength, load: 300) })
    }

    func saved(_ on: String, week: String, half: BodyHalf, focus: FocusArea) -> SchedulePreview.Saved {
        .init(date: day(on), weekStart: ScheduleDay.date(week, in: calendar)!, modality: .strength, half: half, focus: focus, exerciseIDs: ["bb-bench"], load: 400, isStillToCome: true)
    }

    @Test("The preview covers unplanned weeks for 14 days, and takes planned sessions as done")
    func preview() throws {
        let monday = ScheduleDay.date("2027-01-04", in: calendar)!, now = day("2027-01-06")
        let preview = SchedulePreview.make(from: state, saved: [saved("2027-01-08", week: "2027-01-04", half: .upper, focus: .chest)], thisWeek: monday, now: now, calendar: calendar)
        let days = preview.sessions.map { ScheduleDay.string($0.draft.day, in: calendar) }
        #expect(!days.isEmpty && days == days.sorted() && days.first! >= "2027-01-11" && days.last! <= "2027-01-19" && ScheduleDay.string(preview.through, in: calendar) == "2027-01-19")
        // The upper session still to come turns the rotation, so the first lift is lower and the next upper is not chest again.
        let lifts = preview.sessions.compactMap(\.draft.strength)
        #expect(lifts.first?.half == .lower && lifts.first { $0.half == .upper }?.focus == FocusArea.chest.next)
        // The same inputs give the same preview.
        #expect(SchedulePreview.make(from: state, saved: [saved("2027-01-08", week: "2027-01-04", half: .upper, focus: .chest)], thisWeek: monday, now: now, calendar: calendar) == preview)

        let json = try export([], preview: preview), sessions = try #require((json["preview"] as? [String: Any])?["sessions"] as? [[String: Any]])
        #expect(sessions.count == preview.sessions.count && sessions.allSatisfy { $0["provisional"] as? Bool == true && $0["version"] == nil && $0["final"] as? Bool == false })
        #expect(Set(sessions.compactMap { $0["id"] as? String }).count == sessions.count && (json["sessions"] as? [Any])?.isEmpty == true)
        let strength = try #require(sessions.first { $0["type"] as? String == "strength" }?["exercises"] as? [[String: Any]])
        #expect(strength.allSatisfy { ($0["why"] as? [String: Any])?["known"] as? Bool == true })
    }

    @Test("Planning a provisional week for real gives what it showed, and takes it out of the preview")
    func becomesReal() throws {
        let monday = ScheduleDay.date("2027-01-04", in: calendar)!, next = ScheduleDay.date("2027-01-11", in: calendar)!, now = day("2027-01-09")
        var done = state
        // Nothing left to do this week, so the week after is planned from the same place.
        done.lastHalf = .upper
        done.upperFocus = .back
        let rest = [SchedulePreview.Saved(date: day("2027-01-05"), weekStart: monday, modality: .strength, load: 300, isStillToCome: false)]
        let preview = SchedulePreview.make(from: done, saved: rest, thisWeek: monday, now: now, calendar: calendar)
        let shown = preview.sessions.filter { $0.weekStart == next }.map(\.draft)
        let real = done.draftWeek(starting: next, from: next, calendar: calendar)
        #expect(!shown.isEmpty && shown == real.sessions)

        // Until a new preview is made, the old one's days in a planned week are left out.
        let json = try export([], planned: ["2027-01-04", "2027-01-11"], preview: preview, now: "2027-01-09")
        let left = try #require((json["preview"] as? [String: Any])?["sessions"] as? [[String: Any]])
        #expect(left.allSatisfy { $0["date"] as! String >= "2027-01-18" })
        let after = SchedulePreview.make(from: done, saved: rest + [saved("2027-01-12", week: "2027-01-11", half: .lower, focus: .quads)], thisWeek: monday, now: now, calendar: calendar)
        #expect(after.sessions.allSatisfy { $0.weekStart > next })
    }

    @Test("A preview made again with nothing new is not a new schedule")
    func sameFingerprint() throws {
        let monday = ScheduleDay.date("2027-01-04", in: calendar)!
        func print(_ hour: Double) throws -> String {
            let now = ScheduleDay.date("2027-01-06", in: calendar)!.addingTimeInterval(hour * 3600)
            let status = RecoveryAnalysis.status(from: RecoveryReadings(), asOf: now, calendar: calendar)
            return try ScheduleExport(sessions: [], extras: [:], settings: [:], notes: [:], alwaysIncluded: [], equipment: [], nextUpper: .back, nextLower: .glutes, unavailableDays: [], plannedWeeks: [monday], editing: true, results: [],
                                      preview: SchedulePreview.make(from: state, saved: [saved("2027-01-08", week: "2027-01-04", half: .upper, focus: .chest)], thisWeek: monday, now: now, calendar: calendar),
                                      sharesRecovery: true, recovery: status, now: now, calendar: calendar).fingerprint()
        }
        #expect(try print(7) == print(9))
    }
}
