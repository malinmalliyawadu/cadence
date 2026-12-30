import Foundation
import SwiftData
import Testing
import TrainingEngine
@testable import Cadence

extension NetworkTests {
@MainActor
@Suite("Edits to the schedule", .serialized)
struct ScheduleEditTests {
    let folder = FileManager.default.temporaryDirectory.appending(path: "ScheduleEditTests-\(UUID().uuidString)", directoryHint: .isDirectory)
    let key = ServerKey(service: "nz.malin.cadence.fitness.tests.\(UUID().uuidString)")
    let coordinator = PlanCoordinator()
    let container: ModelContainer
    let editor: ScheduleEditor
    var context: ModelContext { container.mainContext }

    init() throws {
        FakeServer.reset()
        let schema = Schema([AthleteProfile.self, TrainingSession.self, PlannedExercise.self, SetRecord.self, ForecastDay.self, ExercisePreference.self, ScheduleEditRecord.self])
        container = try ModelContainer(for: schema, configurations: [ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)])
        editor = ScheduleEditor(container: container, coordinator: coordinator)
    }

    // Tomorrow's week, so the day after is there to move to whatever day the tests run on.
    var today: Date { coordinator.calendar.startOfDay(for: .now) }
    func day(_ offset: Int) -> Date { coordinator.calendar.date(byAdding: .day, value: offset, to: today)! }
    func text(_ date: Date) -> String { ScheduleDay.string(date, in: coordinator.calendar) }

    @discardableResult
    func lift(on offset: Int = 1, _ exercises: [String] = ["bb-bench", "cable-fly", "dip"]) -> TrainingSession {
        // Something in each week, so both are planned.
        coordinator.add(.yoga, on: day(offset + 7), in: context)
        coordinator.add(.lift(.chest), on: day(offset), in: context)
        let session = try! context.fetch(FetchDescriptor<TrainingSession>()).first { $0.modality == .strength && coordinator.calendar.isDate($0.date, inSameDayAs: day(offset)) }!
        for exercise in session.exercises { context.delete(exercise) }
        session.exercises = exercises.enumerated().map { order, id in
            let exercise = PlannedExercise(exerciseID: id, order: order, sets: 3, repRange: 6...8, targetRIR: 2)
            exercise.prescribedWeightKg = 60
            return exercise
        }
        try! context.save()
        return session
    }

    func edit(_ session: TrainingSession, _ changes: String, kind: String = "edit", id: UUID = UUID()) -> String {
        """
        {"id":"\(id)","kind":"\(kind)","session_id":"\(session.id)","date":"\(text(session.date))","reason":"Your bench has stalled","version":"\(editor.scheduled(session).version(calendar: coordinator.calendar))","changes":[\(changes)]}
        """
    }

    func apply(_ edits: String...) {
        _ = editor.apply(ScheduleEdit.waiting(in: Data(#"{"edits":[\#(edits.joined(separator: ","))]}"#.utf8))!)
    }

    func records() -> [ScheduleEditRecord] { try! context.fetch(FetchDescriptor<ScheduleEditRecord>(sortBy: [SortDescriptor(\.decidedAt)])) }
    func ids(_ session: TrainingSession) -> [String] { session.orderedExercises.map(\.exerciseID) }
    let swap = #"{"action":"swap_exercise","exercise_id":"dip","new_exercise_id":"hs-chest-press"}"#
    let heavier = #"{"action":"change_exercise","exercise_id":"bb-bench","weight_kg":62.5,"sets":4,"min_reps":5,"max_reps":5}"#

    // MARK: Making them

    @Test("An edit changes the session, says what changed, and one tap puts everything back")
    func applyAndUndo() throws {
        let session = lift()
        coordinator.planSet(session.orderedExercises[1], at: 1, weightKg: 17.5, reps: 12, in: context)
        let before = editor.scheduled(session), minutes = session.plannedMinutes
        apply(edit(session, "\(swap),\(heavier),{\"action\":\"add_exercise\",\"exercise_id\":\"db-flat-press\",\"position\":1},{\"action\":\"move\",\"date\":\"\(text(day(2)))\"}"))
        let record = try #require(records().first)
        #expect(record.status == .applied, "\(record.why ?? "")")
        #expect(ids(session) == ["db-flat-press", "bb-bench", "cable-fly", "hs-chest-press"])
        let bench = session.orderedExercises[1]
        #expect(bench.prescribedWeightKg == 62.5 && bench.isWeightFixed && bench.targetSets == 4 && bench.repRange == 5...5)
        #expect(session.orderedExercises.map(\.order) == [0, 1, 2, 3] && session.orderedExercises[2].sets.count == 1)
        #expect(coordinator.calendar.isDate(session.date, inSameDayAs: day(2)) && session.weekStart == coordinator.weekStart(containing: day(2)))
        #expect(record.changes.count == 4 && record.reason == "Your bench has stalled" && editor.canUndo(record))

        editor.undo(record)
        #expect(editor.scheduled(session) == before && session.plannedMinutes == minutes && record.status == .undone && !editor.canUndo(record))
        #expect(try context.fetchCount(FetchDescriptor<PlannedExercise>()) == session.exercises.count)
        editor.undo(record)
        #expect(editor.scheduled(session) == before)
    }

    @Test("The same edit arriving twice does nothing the second time, applied or undone")
    func twice() throws {
        let session = lift(), asked = edit(session, swap)
        apply(asked)
        let after = editor.scheduled(session)
        editor.markReported([.init(id: records()[0].id, status: .applied)])
        apply(asked, asked)
        #expect(editor.scheduled(session) == after && records().count == 1 && !records()[0].isReported)
        editor.undo(records()[0])
        let undone = editor.scheduled(session)
        apply(asked)
        #expect(editor.scheduled(session) == undone && records().count == 1 && records()[0].status == .undone)
    }

    @Test("Where the athlete changed the session first, theirs stays")
    func clash() throws {
        let session = lift(), asked = edit(session, swap)
        coordinator.planSet(session.orderedExercises[0], at: 0, weightKg: 70, reps: 6, in: context)
        apply(asked)
        #expect(ids(session).contains("dip") && records()[0].status == .rejected && records()[0].why?.contains("changed in Cadence") == true)
        let moved = lift(on: 3), another = edit(moved, swap)
        coordinator.move(moved, to: day(4), in: context)
        apply(another)
        #expect(records().allSatisfy { $0.status == .rejected } && ids(moved).contains("dip"))
        // Planning the week again replaces its sessions.
        let gone = lift(on: 5), late = edit(gone, swap)
        context.delete(gone)
        try context.save()
        apply(late)
        #expect(records().last?.why?.contains("no longer in the schedule") == true)
    }

    @Test("After the athlete changes an edited session, undo is off the table")
    func undoAfterChange() throws {
        let session = lift()
        apply(edit(session, swap))
        coordinator.planSet(session.orderedExercises[0], at: 0, weightKg: 70, reps: 6, in: context)
        #expect(!editor.canUndo(records()[0]))
        editor.undo(records()[0])
        #expect(ids(session).contains("hs-chest-press") && records()[0].status == .applied)
    }

    @Test("An edit that arrives mid-workout never changes it")
    func midWorkout() throws {
        let session = lift(on: 0), asked = edit(session, swap)
        coordinator.logSet(session.orderedExercises[0], at: 0, weightKg: 60, reps: 8, rir: nil, in: context)
        apply(asked)
        #expect(ids(session).contains("dip") && records()[0].status == .rejected && records()[0].why?.contains("started") == true)
        // Started on the watch, a warm-up ticked off, or finished: the same.
        for (offset, start) in [{ $0.recordedLive = true }, { $0.orderedExercises[0].warmUpsDone = 1 }, { coordinator.complete($0, rpe: 7, in: context) }].enumerated() as EnumeratedSequence<[(TrainingSession) -> Void]> {
            let other = lift(on: offset + 1), late = edit(other, swap)
            start(other)
            apply(late)
            #expect(ids(other).contains("dip") && records().last?.status == .rejected)
        }
    }

    @Test("A session on screen waits, and gets the edit once it is closed")
    func onScreen() throws {
        let session = lift(), asked = edit(session, swap)
        editor.hold(session.id)
        apply(asked)
        #expect(ids(session).contains("dip") && records().isEmpty && editor.hasDeferred)
        editor.release(session.id)
        apply(asked)
        #expect(ids(session).contains("hs-chest-press") && !editor.hasDeferred)
    }

    @Test("An edit that was waiting when its exercise was disliked is turned down, and works once that is cleared")
    func dislikedMeanwhile() throws {
        let session = lift(), press = try #require(ExerciseLibrary.exercise(id: "hs-chest-press"))
        for (level, word) in [(SuggestionLevel.less, "Less often"), (.never, "Never")] {
            let asked = edit(session, swap)
            coordinator.configure(press, settings: .init(suggestion: level), notes: "", inEverySession: false, in: context)
            apply(asked)
            #expect(ids(session).contains("dip") && records().last?.why?.contains(word) == true)
        }
        // Taking a disliked one out is always fine.
        coordinator.configure(try #require(ExerciseLibrary.exercise(id: "dip")), settings: .init(suggestion: .less), notes: "", inEverySession: false, in: context)
        coordinator.configure(press, settings: .standard, notes: "", inEverySession: false, in: context)
        apply(edit(session, swap))
        #expect(ids(session).contains("hs-chest-press") && records().last?.status == .applied)
    }

    @Test("Sessions are added and skipped, and undo takes either back")
    func addAndSkip() throws {
        let session = lift(), id = UUID()
        let version = editor.scheduled(session).version(calendar: coordinator.calendar)
        let run = #"{"id":"\#(id)","kind":"add","session_id":"\#(id)","date":"\#(text(session.date))","reason":"Easy miles","day":[{"id":"\#(session.id)","version":"\#(version)"}],"type":"running","run_type":"quality","workout":"speed","minutes":45}"#
        apply(edit(session, "", kind: "skip"), run, run)
        // The skip came first and was an edit, not the athlete, so the run still goes in.
        #expect(session.status == .skipped && records().map(\.status) == [.applied, .applied])
        let added = try #require(try context.fetch(FetchDescriptor<TrainingSession>()).first { $0.id == id })
        #expect(added.runKind == .quality && added.qualityWorkout == .speed && added.plannedMinutes == 45 && added.date > session.date)
        for record in records() { editor.undo(record) }
        #expect(session.status == .planned && session.exercises.count == 3)
        #expect(try context.fetch(FetchDescriptor<TrainingSession>()).contains { $0.id == id } == false)

        let lifts = UUID()
        apply(#"{"id":"\#(lifts)","kind":"add","session_id":"\#(lifts)","date":"\#(text(day(3)))","reason":"Arms","day":[],"type":"strength","focus":"arms","exercises":[{"exercise_id":"cg-bench","weight_kg":50},{"exercise_id":"cable-fly","sets":2}]}"#)
        let arms = try #require(try context.fetch(FetchDescriptor<TrainingSession>()).first { $0.id == lifts })
        #expect(ids(arms) == ["cg-bench", "cable-fly"] && arms.orderedExercises[0].prescribedWeightKg == 50 && arms.orderedExercises[1].targetSets == 2 && arms.half == .upper && arms.plannedMinutes > 8)
    }

    @Test("Recovery trims the other lifts, never a weight that was asked for")
    func recovery() throws {
        let session = lift(on: 0)
        apply(edit(session, heavier))
        let version = editor.scheduled(session).version(calendar: coordinator.calendar)
        session.recoveryFactor = 0.9 // As if it had been trimmed, so recovery now has something to redo.
        session.orderedExercises[1].prescribedWeightKg = 1
        coordinator.applyRecovery(in: context)
        #expect(session.recoveryFactor == 1 && session.orderedExercises[0].prescribedWeightKg == 62.5 && session.orderedExercises[1].prescribedWeightKg != 1)
        #expect(editor.scheduled(session).version(calendar: coordinator.calendar) == version && editor.canUndo(records()[0]))
    }

    // MARK: Sending and fetching

    func service(retryDelay: @escaping (Int) -> TimeInterval = { _ in 0 }) -> ServerSyncService {
        ServerSyncService(container: container, folder: folder, key: key, configuration: FakeServer.configuration, fetchConfiguration: FakeServer.configuration, schedule: editor, retryDelay: retryDelay)
    }

    func wait(_ what: Comment, until done: () -> Bool) async {
        for _ in 0..<250 where !done() { try? await Task.sleep(for: .milliseconds(20)) }
        #expect(done(), what)
    }

    func turnOn(_ service: ServerSyncService) throws {
        try service.save(address: URL(string: "https://training.example.com/cadence/workouts")!, key: "right-key")
        service.setOn(true)
    }

    func sessions(_ schedule: [String: Any]?) -> [String] { (schedule?["sessions"] as? [[String: Any]] ?? []).compactMap { $0["id"] as? String } }

    @Test("The whole schedule goes when turned on and after any change, and not when nothing changed")
    func sending() async throws {
        let session = lift(), service = service()
        try turnOn(service)
        await wait("The schedule was not sent") { service.scheduleSentAt != nil && !service.isWaiting }
        #expect(sessions(FakeServer.schedules.last).contains(session.id.uuidString) && FakeServer.schedules.last?["editing"] as? Bool == false)
        let count = FakeServer.schedules.count
        try context.save()
        service.requestSchedule()
        try await Task.sleep(for: .milliseconds(1300))
        #expect(FakeServer.schedules.count == count)

        coordinator.configure(try #require(ExerciseLibrary.exercise(id: "cable-fly")), settings: .init(suggestion: .less), notes: "Low pulley", inEverySession: false, in: context)
        await wait("A changed setting was not sent") { FakeServer.schedules.count == count + 1 }
        func fly() -> [String: Any]? { (FakeServer.schedules.last?["exercises"] as? [[String: Any]])?.first { $0["id"] as? String == "cable-fly" } }
        #expect(fly()?["suggest_it"] as? String == "less_often" && fly()?["note"] as? String == "Low pulley")
        coordinator.configure(try #require(ExerciseLibrary.exercise(id: "cable-fly")), settings: .standard, notes: "", inEverySession: false, in: context)
        await wait("A cleared setting was not sent") { FakeServer.schedules.count == count + 2 }
        #expect(fly()?["suggest_it"] as? String == "normally" && fly()?["note"] == nil)

        context.delete(session)
        try context.save()
        await wait("A deleted session was not sent") { FakeServer.schedules.count == count + 3 }
        #expect(!sessions(FakeServer.schedules.last).contains(session.id.uuidString))
        // Each is later than the last, so none that is late can replace a newer one.
        let sent = FakeServer.schedules.compactMap { $0["sent_at"] as? String }
        #expect(sent == sent.sorted() && Set(sent).count == sent.count)
    }

    @Test("Edits are fetched only once Claude is let in, and the outcome goes back until the server has it")
    func fetching() async throws {
        let session = lift(), service = service(), id = UUID()
        try turnOn(service)
        await wait("The schedule was not sent") { service.scheduleSentAt != nil && !service.isWaiting }
        FakeServer.hold([edit(session, swap, id: id)])
        await service.fetchEdits()
        #expect(!service.letsClaudeEdit && FakeServer.fetches == 0 && records().isEmpty)

        service.setLetsClaudeEdit(true)
        await wait("The server was not told editing is on") { FakeServer.schedules.last?["editing"] as? Bool == true && !service.isWaiting }
        FakeServer.become(.offline)
        await service.fetchEdits()
        #expect(records().isEmpty)
        FakeServer.become(.working)
        await service.fetchEdits()
        #expect(ids(session).contains("hs-chest-press"))
        func results() -> [[String: Any]] { FakeServer.schedules.last?["results"] as? [[String: Any]] ?? [] }
        await wait("The outcome was not sent") { results().first?["id"] as? String == id.uuidString && records()[0].isReported }
        #expect(results().first?["status"] as? String == "applied")
        #expect(((FakeServer.schedules.last?["sessions"] as? [[String: Any]])?.first { $0["id"] as? String == session.id.uuidString }?["edited_by_claude"] as? [[String: Any]])?.count == 1)
        editor.undo(records()[0])
        await wait("The undo was not sent") { results().first?["status"] as? String == "undone" && records()[0].isReported }
    }

    @Test("A session opening looks for an edit, then holds still from the first touch")
    func opening() async throws {
        let session = lift(), service = service()
        try turnOn(service)
        service.setLetsClaudeEdit(true)
        FakeServer.hold([edit(session, swap)])
        let opening = Task { await service.opened(session) }
        await wait("The edit did not arrive while opening") { ids(session).contains("hs-chest-press") }
        opening.cancel()
        service.touched(session)
        FakeServer.hold([edit(session, #"{"action":"remove_exercise","exercise_id":"cable-fly"}"#)])
        await service.fetchEdits()
        // Coming back to Cadence asks again, and it still holds.
        await service.fetchEdits()
        #expect(ids(session).contains("cable-fly"))
        service.closed(session)
        await wait("The edit was not made after closing") { !ids(session).contains("cable-fly") }
    }

    @Test("A server that only takes workouts still gets them, and is left alone about the schedule")
    func notSupported() async throws {
        FakeServer.refuseSchedules()
        let done = lift(on: 0), service = service()
        coordinator.complete(done, rpe: 7, in: context)
        try turnOn(service)
        await wait("The workout was not sent") { FakeServer.stored.count == 1 }
        await wait("The refusal was not noticed") { service.scheduleProblem == .notSupported }
        await wait("The workout was not counted as sent") { service.lastSuccess != nil }
        #expect(service.problem == nil)
    }

    @Test("Settings saved by the version before keep working, with editing off")
    func olderState() throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let old = #"{"isOn":true,"address":"https://training.example.com/cadence/workouts","sent":{"fingerprints":{"A":"1"}},"uploads":{"x":{"fingerprints":{},"failures":0}},"lastSuccess":788000000}"#
        try Data(old.utf8).write(to: folder.appending(path: "state.json"))
        let service = service()
        #expect(service.isOn && service.address.hasSuffix("/cadence/workouts") && service.lastSuccess != nil && !service.letsClaudeEdit)
    }
}
}

/// Both suites talk to the one fake server, so they take turns.
@Suite("Server", .serialized)
struct NetworkTests {}
