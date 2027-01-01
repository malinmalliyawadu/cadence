import Foundation
import SwiftData
import Testing
import TrainingEngine
@testable import Cadence

extension NetworkTests {
/// That the reason behind a target is kept with it, whoever set it, and that recovery and the preview say what they
/// should and change nothing they should not.
@MainActor
@Suite("Why targets were set", .serialized)
struct TargetReasonTests {
    struct NoForecast: ForecastProviding {
        func forecast(latitude: Double, longitude: Double, days: Int) async throws -> [DayForecast] { [] }
    }

    let folder = FileManager.default.temporaryDirectory.appending(path: "TargetReasonTests-\(UUID().uuidString)", directoryHint: .isDirectory)
    let key = ServerKey(service: "nz.malin.cadence.fitness.tests.\(UUID().uuidString)")
    let coordinator = PlanCoordinator(forecastProvider: NoForecast())
    let container: ModelContainer
    let editor: ScheduleEditor
    var context: ModelContext { container.mainContext }

    init() throws {
        FakeServer.reset()
        let schema = Schema([AthleteProfile.self, TrainingSession.self, PlannedExercise.self, SetRecord.self, ForecastDay.self, ExercisePreference.self, ScheduleEditRecord.self])
        container = try ModelContainer(for: schema, configurations: [ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)])
        editor = ScheduleEditor(container: container, coordinator: coordinator)
    }

    var today: Date { coordinator.calendar.startOfDay(for: .now) }
    func day(_ offset: Int) -> Date { coordinator.calendar.date(byAdding: .day, value: offset, to: today)! }
    func text(_ date: Date) -> String { ScheduleDay.string(date, in: coordinator.calendar) }
    func sessions() -> [TrainingSession] { try! context.fetch(FetchDescriptor<TrainingSession>(sortBy: [SortDescriptor(\.date)])) }

    /// A finished bench session.
    func bench(_ daysAgo: Int, kg: Double = 100, reps: [Int] = [7, 7, 7, 8], rir: Int = 2) {
        let session = TrainingSession(date: day(-daysAgo), modality: .strength, plannedMinutes: 60, weekStart: coordinator.weekStart(containing: day(-daysAgo)))
        session.half = .upper
        session.focus = .chest
        context.insert(session)
        let exercise = PlannedExercise(exerciseID: "bb-bench", order: 0, sets: reps.count, repRange: 5...8, targetRIR: 2)
        session.exercises = [exercise]
        exercise.sets = reps.enumerated().map { index, count in
            let set = SetRecord(index: index, weightKg: kg, reps: count, rir: index == reps.count - 1 ? rir : nil)
            set.completedAt = day(-daysAgo)
            return set
        }
        session.status = .completed
        session.completedAt = day(-daysAgo)
        session.actualMinutes = 60
        session.rpe = 7
        try! context.save()
    }

    /// A session still to do with bench in it, prescribed as the planner would.
    func planned(on offset: Int = 0) -> (session: TrainingSession, bench: PlannedExercise) {
        let session = TrainingSession(date: day(offset).addingTimeInterval(6 * 3600), modality: .strength, plannedMinutes: 60, weekStart: coordinator.weekStart(containing: day(offset)))
        session.half = .upper
        session.focus = .chest
        context.insert(session)
        let request = StrengthSessionRequest(half: .upper, focus: .chest, history: coordinator.history(in: context), bodyweightKg: 75)
        session.exercises = ["bb-bench", "cable-fly"].enumerated().map { order, id in
            PlannedExercise(prescription: WorkoutGenerator.prescription(adding: ExerciseLibrary.exercise(id: id)!, for: request), order: order)
        }
        try! context.save()
        return (session, session.orderedExercises[0])
    }

    /// Recovery with HRV well under the usual: low, so 5% off.
    func low() -> RecoveryStatus {
        var readings = RecoveryReadings()
        readings.hrv = (0...60).map { .init(date: day(-$0), value: $0 < 7 ? 45 : 60 + Double($0 % 3)) }
        return RecoveryAnalysis.status(from: readings, asOf: .now, calendar: coordinator.calendar)
    }

    func sent(sharesRecovery: Bool = false) throws -> [String: Any] {
        try #require(JSONSerialization.jsonObject(with: editor.export(editing: true, sharesRecovery: sharesRecovery).json()) as? [String: Any])
    }

    func lift(_ id: String = "bb-bench", in json: [String: Any]) -> [String: Any]? {
        (json["sessions"] as? [[String: Any]])?.lazy.compactMap { ($0["exercises"] as? [[String: Any]])?.first { $0["id"] as? String == id } }.first
    }

    // MARK: Who set it

    @Test("A planned week keeps a reason for every lift and run")
    func week() async throws {
        for week in 1...8 { bench(week * 7) }
        // Monday of a week from now, so every day of it can be used.
        await coordinator.planWeek(containing: coordinator.weekStart(containing: day(7)), in: context)
        let week = sessions().filter { $0.status == .planned }
        #expect(week.contains { $0.modality == .strength } && week.contains { $0.modality == .running })
        for session in week {
            for exercise in session.exercises { #expect(exercise.reason?.slot != nil && exercise.reason?.weight != nil) }
            if session.modality == .running { #expect(session.runReason?.typeFrom == .weekPlan && session.runReason?.budget != nil) }
        }
    }

    @Test("A session from before reasons were kept is unknown, and only what changes since is explained")
    func older() throws {
        bench(7)
        let (_, bench) = planned()
        bench.reason = nil
        try context.save()
        #expect((lift(in: try sent())?["why"] as? [String: Any])?["known"] as? Bool == false)
        coordinator.addSet(to: bench, in: context)
        let why = try #require(lift(in: try sent())?["why"] as? [String: Any])
        #expect(why["sets_from"] as? String == "athlete" && why["reps_from"] as? String == "unknown" && why["weight_from"] as? String == "unknown" && why["based_on"] == nil)
    }

    @Test("Sets, a scheme, and a movement's own settings are each put down to whoever chose them")
    func byHand() throws {
        bench(7)
        let (_, bench) = planned(on: 1)
        #expect(bench.reason?.setsFrom == .slot && bench.reason?.weight?.rule == .onTarget)
        coordinator.addSet(to: bench, in: context)
        #expect(bench.reason?.setsFrom == .athlete && bench.reason?.repsFrom == .slot)
        // The set added is a planned one, which goes as the athlete's.
        #expect((lift(in: try sent())?["sets_by_hand"] as? [Any])?.count == 1)

        coordinator.apply(SchemePreset.all[0], to: bench, in: context)
        #expect(bench.reason?.setsFrom == .preset && bench.reason?.repsFrom == .preset && bench.reason?.rirFrom == .slot && bench.reason?.weight?.source == .preset)

        let movement = try #require(ExerciseLibrary.exercise(id: "bb-bench"))
        coordinator.configure(movement, settings: .init(scheme: .init(sets: 5, reps: 5...5, rir: 1)), notes: "", inEverySession: false, in: context)
        #expect(bench.reason?.setsFrom == .ownSettings && bench.reason?.rirFrom == .ownSettings && bench.reason?.weight?.rule == .newRepRange && bench.targetSets == 5)
        coordinator.configure(movement, settings: .standard, notes: "", inEverySession: false, in: context)
        #expect(bench.reason?.setsFrom == .slot && bench.scheme == bench.reason?.slot?.scheme)
    }

    @Test("A swap explains the new movement's weight, and keeps who chose the slot's sets")
    func swapped() throws {
        bench(7)
        let (_, bench) = planned(on: 1)
        coordinator.addSet(to: bench, in: context)
        coordinator.swap(bench, to: try #require(ExerciseLibrary.exercise(id: "hs-chest-press")), in: context)
        #expect(bench.reason?.setsFrom == .athlete && bench.reason?.repsFrom == .slot && bench.reason?.weight?.rule == .firstTime && bench.reason?.weight?.basedOn == nil)
    }

    @Test("Claude's numbers are Claude's, the rest stay as they were, and undo puts the reason back")
    func claude() throws {
        bench(7)
        let (session, bench) = planned(on: 1), before = bench.reason, id = UUID()
        let version = editor.scheduled(session).version(calendar: coordinator.calendar)
        _ = editor.apply(ScheduleEdit.waiting(in: Data("""
        {"edits":[{"id":"\(id)","kind":"edit","session_id":"\(session.id)","date":"\(text(session.date))","reason":"Heavier","version":"\(version)","changes":[{"action":"change_exercise","exercise_id":"bb-bench","sets":5,"weight_kg":105}]}]}
        """.utf8))!)
        let why = try #require(lift(in: try sent())?["why"] as? [String: Any])
        #expect(why["sets_from"] as? String == "claude" && why["reps_from"] as? String == "slot" && why["weight_from"] as? String == "claude" && why["edit_id"] as? String == id.uuidString)
        editor.undo(try #require(try context.fetch(FetchDescriptor<ScheduleEditRecord>()).first))
        #expect(session.orderedExercises[0].reason == before && before != nil)
    }

    @Test("A run says who set its type and minutes")
    func runs() throws {
        coordinator.add(.run(.easy), on: day(1), in: context)
        let run = try #require(sessions().first)
        #expect(run.runReason == RunReason(typeFrom: .athlete, minutesFrom: .standardLength))
        let version = editor.scheduled(run).version(calendar: coordinator.calendar)
        _ = editor.apply(ScheduleEdit.waiting(in: Data("""
        {"edits":[{"id":"\(UUID())","kind":"edit","session_id":"\(run.id)","date":"\(text(run.date))","reason":"Longer","version":"\(version)","changes":[{"action":"change_run","minutes":55}]}]}
        """.utf8))!)
        #expect(run.plannedMinutes == 55 && run.runReason == RunReason(typeFrom: .athlete, minutesFrom: .claude))
        coordinator.change(run, to: .yoga, in: context)
        #expect(run.runReason == nil)
    }

    // MARK: Recovery

    @Test("A session lowered on the day keeps both weights, never asks for more, and goes back when recovery does")
    func lowered() throws {
        bench(7)
        let (session, bench) = planned()
        let version = editor.scheduled(session).version(calendar: coordinator.calendar)
        #expect(bench.prescribedWeightKg == 100)
        coordinator.updateRecovery(low(), in: context)
        #expect(bench.prescribedWeightKg == 95 && bench.reason?.weight?.earnedKg == 100 && session.recoveryFactor == 0.95)
        let shared = try sent(sharesRecovery: true), cut = try #require((lift(in: shared)?["lowered"] as? [[String: Any]])?.first)
        #expect(cut["because"] as? String == "recovery" && cut["from_kg"] as? Double == 100 && cut["to_kg"] as? Double == 95 && lift(in: shared)?["original_weight_kg"] as? Double == 100)
        #expect((shared["sessions"] as? [[String: Any]])?.first?["recovery_percent_off"] as? Int == 5 && (shared["recovery"] as? [String: Any])?["level"] as? String == "low")
        #expect(editor.scheduled(session).version(calendar: coordinator.calendar) == version)

        coordinator.updateRecovery(RecoveryAnalysis.status(from: RecoveryReadings(), asOf: .now, calendar: coordinator.calendar), in: context)
        #expect(bench.prescribedWeightKg == 100 && bench.reason?.weight?.cuts.isEmpty == true)
        let missing = try #require(try sent(sharesRecovery: true)["recovery"] as? [String: Any])
        #expect(missing["level"] == nil && (missing["missing"] as? [Any])?.count == 3)
    }

    @Test("Recovery is sent only once its own switch is on, and turning it off says so")
    func recoverySwitch() async throws {
        bench(7)
        _ = planned()
        let service = ServerSyncService(container: container, folder: folder, key: key, configuration: FakeServer.configuration, fetchConfiguration: FakeServer.configuration, schedule: editor, retryDelay: { _ in 0 })
        coordinator.onRecoveryChange = { if service.sendsRecovery { service.requestSchedule() } }
        coordinator.updateRecovery(low(), in: context)
        try service.save(address: URL(string: "https://training.example.com/cadence/workouts")!, key: "right-key")
        service.setOn(true)
        func wait(_ what: Comment, until done: () -> Bool) async {
            for _ in 0..<250 where !done() { try? await Task.sleep(for: .milliseconds(20)) }
            #expect(done(), what)
        }
        await wait("The schedule was not sent") { !FakeServer.schedules.isEmpty && !service.isWaiting }
        #expect(!service.sendsRecovery)
        for schedule in FakeServer.schedules {
            let all = String(decoding: try JSONSerialization.data(withJSONObject: schedule["sessions"]!), as: UTF8.self)
            #expect(schedule["recovery"] == nil && schedule["recovery_sharing"] as? Bool == false && !all.contains("HRV"))
        }
        service.setSendsRecovery(true)
        await wait("Recovery was not sent") { (FakeServer.schedules.last?["recovery"] as? [String: Any])?["level"] as? String == "low" }
        service.setSendsRecovery(false)
        await wait("The server was not told to drop it") { FakeServer.schedules.last?["recovery_sharing"] as? Bool == false && FakeServer.schedules.last?["recovery"] == nil }
    }

    // MARK: The preview

    @Test("A preview saves nothing and changes nothing, and planning the week for real takes its place")
    func preview() async throws {
        for week in 1...8 { bench(week * 7) }
        coordinator.add(.yoga, on: day(0), in: context)
        let profile = coordinator.profile(in: context)
        func everything() -> [String] { sessions().map { "\($0.id) \($0.date) \($0.statusRaw) \($0.exercises.count)" } + [profile.nextUpperFocusRaw, profile.nextLowerFocusRaw] }
        let before = everything(), next = coordinator.weekStart(containing: day(7))
        await editor.refreshPreview()
        #expect(everything() == before && !context.hasChanges)
        func provisional() throws -> [[String: Any]] { try #require((try sent()["preview"] as? [String: Any])?["sessions"] as? [[String: Any]]) }
        let after = coordinator.calendar.date(byAdding: .day, value: 7, to: next)!
        let shown = try provisional().filter { (text(next)..<text(after)).contains($0["date"] as! String) }
        #expect(!shown.isEmpty && shown.allSatisfy { $0["provisional"] as? Bool == true && $0["version"] == nil })
        #expect((try sent()["sessions"] as? [Any])?.count == 1)

        await coordinator.planWeek(containing: next, in: context)
        // Before it is worked out again, the old preview's days in that week are gone already.
        #expect(try provisional().allSatisfy { $0["date"] as! String >= text(after) })
        await editor.refreshPreview()
        let real = try #require(try sent()["sessions"] as? [[String: Any]]).filter { $0["date"] as! String >= text(next) }
        #expect(!real.isEmpty && real.allSatisfy { $0["version"] != nil && $0["provisional"] == nil })
    }
}
}
