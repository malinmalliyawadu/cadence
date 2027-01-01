import Foundation
import SwiftData
import TrainingEngine

/// The schedule as the athlete's server hears about it, and the edits that come back. `ScheduleRules` in the
/// engine decides whether an edit goes ahead; this makes the change, keeps what is needed to undo it, and
/// remembers the outcome, all in one save. `ServerSyncService` does the sending and fetching.
@MainActor
final class ScheduleEditor {
    private let container: ModelContainer
    private let coordinator: PlanCoordinator
    /// Whether the watch is recording this session, which means it has started even with nothing logged.
    var isRecording: (TrainingSession) -> Bool = { _ in false }
    /// Sessions on screen that may no longer change under the athlete.
    private var held: Set<UUID> = []
    /// Whether an edit was left for later because its session was on screen.
    private(set) var hasDeferred = false
    /// What the days not planned yet would hold, for the server alone. Never saved, here or in the store.
    private var preview: (inputs: PreviewInputs, preview: SchedulePreview)?

    private var context: ModelContext { container.mainContext }
    private var calendar: Calendar { coordinator.calendar }

    init(container: ModelContainer, coordinator: PlanCoordinator) {
        self.container = container
        self.coordinator = coordinator
    }

    // MARK: On screen

    func hold(_ id: UUID) { held.insert(id) }
    func release(_ id: UUID) { held.remove(id) }

    // MARK: The schedule

    func status(of session: TrainingSession) -> ScheduledSession.Status {
        switch session.status {
        case .completed: .completed
        case .skipped: .skipped
        case .planned: session.loggedSetCount > 0 || session.recordedLive || session.exercises.contains { $0.warmUpsDone > 0 } || isRecording(session) ? .inProgress : .planned
        }
    }

    func scheduled(_ session: TrainingSession) -> ScheduledSession {
        ScheduledSession(
            id: session.id, date: session.date, modality: session.modality, title: session.title, status: status(of: session), minutes: session.plannedMinutes,
            half: session.half, focus: session.focus, runKind: session.runKind, workout: session.qualityWorkout,
            lifts: session.orderedExercises.map { exercise in
                .init(exerciseID: exercise.exerciseID, sets: exercise.targetSets, reps: exercise.repRange, rir: exercise.targetRIR, weightKg: exercise.prescribedWeightKg, isWeightFixed: exercise.isWeightFixed,
                      setsByHand: exercise.orderedSets.filter { $0.completedAt == nil }.map { .init(index: $0.index, weightKg: $0.weightKg, reps: $0.reps) }, reason: exercise.reason)
            },
            runReason: session.runReason, recoveryPercentOff: Int(((1 - session.recoveryFactor) * 100).rounded())
        )
    }

    private func sessions(from date: Date) -> [TrainingSession] {
        (try? context.fetch(FetchDescriptor<TrainingSession>(predicate: #Predicate { $0.date >= date }, sortBy: [SortDescriptor(\.date)]))) ?? []
    }

    private func session(_ id: UUID) -> TrainingSession? {
        try? context.fetch(FetchDescriptor<TrainingSession>(predicate: #Predicate { $0.id == id })).first
    }

    private func record(_ id: UUID) -> ScheduleEditRecord? {
        try? context.fetch(FetchDescriptor<ScheduleEditRecord>(predicate: #Predicate { $0.id == id })).first
    }

    private func appliedRecords() -> [ScheduleEditRecord] {
        let applied = ScheduleEditRecord.applied
        return (try? context.fetch(FetchDescriptor<ScheduleEditRecord>(predicate: #Predicate { $0.statusRaw == applied }, sortBy: [SortDescriptor(\.decidedAt)]))) ?? []
    }

    /// Works the preview out again if anything it goes by has changed, away from the screen.
    func refreshPreview(now: Date = .now) async {
        let container = container, calendar = calendar, thisWeek = coordinator.weekStart(containing: now), current = preview?.inputs
        let made = await Task.detached(priority: .utility) {
            try? await HistoryReader(modelContainer: container).preview(thisWeek: thisWeek, now: now, calendar: calendar, unless: current)
        }.value
        if let made { preview = made }
    }

    func export(editing: Bool, sharesRecovery: Bool = false, now: Date = .now) -> ScheduleExport {
        let profile = coordinator.profile(in: context)
        let preferences = (try? context.fetch(FetchDescriptor<ExercisePreference>())) ?? []
        let thisWeek = sessions(from: coordinator.weekStart(containing: now))
        let today = calendar.startOfDay(for: now)
        let upcoming = thisWeek.filter { $0.date >= today }
        let edits = Dictionary(grouping: appliedRecords(), by: \.sessionID)
        let extras = Dictionary(uniqueKeysWithValues: upcoming.map { session in
            let isRun = session.modality == .running && session.status == .planned
            return (session.id, ScheduleExport.Extra(pace: isRun ? coordinator.runTarget(for: session, in: context).pace : nil,
                                                     paceReason: isRun ? coordinator.paceReason(for: session, in: context) : nil, edits: (edits[session.id] ?? []).map { ($0.id, $0.reason) }))
        })
        let unreported = (try? context.fetch(FetchDescriptor<ScheduleEditRecord>(predicate: #Predicate { !$0.isReported }))) ?? []
        return ScheduleExport(
            sessions: upcoming.map(scheduled), extras: extras, settings: coordinator.exerciseSettings(in: context),
            notes: Dictionary(preferences.map { ($0.exerciseID, $0.notes) }) { first, _ in first }, alwaysIncluded: Set(profile.alwaysIncludedUpper + profile.alwaysIncludedLower),
            equipment: profile.equipment, nextUpper: profile.nextUpperFocus, nextLower: profile.nextLowerFocus, unavailableDays: Set(profile.unavailableDays),
            plannedWeeks: Set(thisWeek.map(\.weekStart)), editing: editing, results: unreported.map { .init(id: $0.id, status: $0.status, why: $0.why) },
            preview: preview?.preview, sharesRecovery: sharesRecovery, recovery: coordinator.recovery, now: now, calendar: calendar
        )
    }

    /// The server has these. One that moved on meanwhile, applied and then undone, still has news to send.
    func markReported(_ results: [ScheduleExport.Result]) {
        for result in results {
            guard let id = UUID(uuidString: result.id), let record = record(id), record.status == result.status else { continue }
            record.isReported = true
        }
        try? context.save()
    }

    // MARK: Edits

    /// Works through what the server is holding. Returns whether there is anything to tell it.
    func apply(_ waiting: [ScheduleEdit.Waiting], now: Date = .now) -> Bool {
        hasDeferred = false
        var hasNews = false
        for item in waiting {
            if let known = record(item.id) {
                // Done already, and the server has not heard. Say so again, and change nothing.
                known.isReported = false
                hasNews = true
                continue
            }
            if let edit = item.edit, edit.kind != .add, held.contains(edit.sessionId), session(edit.sessionId).map(status) == .planned {
                hasDeferred = true
                continue
            }
            // What is on the phone is saved first, so a change that cannot be saved takes nothing else with it.
            guard (try? context.save()) != nil else { return hasNews }
            decide(item, now: now)
            if (try? context.save()) != nil { hasNews = true } else { context.rollback() }
        }
        try? context.save()
        if hasNews { coordinator.applyRecovery(in: context) }
        return hasNews
    }

    private func decide(_ item: ScheduleEdit.Waiting, now: Date) {
        guard let edit = item.edit else {
            context.insert(ScheduleEditRecord(id: item.id, sessionID: item.id, status: .rejected, reason: "", why: "This version of Cadence does not know how to make that change."))
            return
        }
        switch rules(for: edit, now: now).plan(for: edit) {
        case .failure(let rejection):
            context.insert(ScheduleEditRecord(id: edit.id, sessionID: edit.sessionId, status: .rejected, reason: edit.reason, why: rejection.why))
        case .success(let plan):
            let target = session(edit.sessionId)
            let before = target.map(scheduled), snapshot = target.map(SessionSnapshot.init)
            guard let (changed, swaps) = make(plan, for: edit, now: now) else { return }
            let after = scheduled(changed)
            let record = ScheduleEditRecord(id: edit.id, sessionID: changed.id, status: .applied, reason: edit.reason)
            record.before = snapshot.flatMap { try? JSONEncoder().encode($0) }
            record.changes = ScheduleWords.changes(from: before, to: after, swaps: swaps, calendar: calendar)
            record.versionAfter = after.version(calendar: calendar)
            context.insert(record)
        }
    }

    private func rules(for edit: ScheduleEdit, now: Date) -> ScheduleRules {
        let profile = coordinator.profile(in: context)
        let thisWeek = sessions(from: coordinator.weekStart(containing: now))
        var known = thisWeek
        if let named = session(edit.sessionId), !known.contains(named) { known.append(named) }
        return ScheduleRules(
            sessions: known.map(scheduled), today: now, plannedWeeks: Set(thisWeek.map(\.weekStart)), unavailableDays: Set(profile.unavailableDays), equipment: profile.equipment,
            settings: coordinator.exerciseSettings(in: context), alwaysIncluded: Set(profile.alwaysIncludedUpper + profile.alwaysIncludedLower),
            leftByEdits: Dictionary(appliedRecords().compactMap { record in record.versionAfter.map { (record.sessionID, $0) } }) { _, last in last }, calendar: calendar
        )
    }

    private func make(_ plan: ScheduleRules.Plan, for edit: ScheduleEdit, now: Date) -> (TrainingSession, swaps: [String: String])? {
        switch plan {
        case .skip(let id):
            guard let session = session(id) else { return nil }
            session.status = .skipped
            return (session, [:])
        case .change(let id, let slots, let run, let day):
            guard let session = session(id) else { return nil }
            if let day { put(session, on: day) }
            if let run { change(session, to: run) }
            if let slots { fill(session, with: slots, for: edit) }
            return (session, Dictionary((slots ?? []).compactMap { slot in slot.replaces.map { (slot.exerciseID, $0) } }) { first, _ in first })
        case .add(let modality, let day, let focus, let slots, let run):
            let session = TrainingSession(date: day, modality: modality, plannedMinutes: 0, weekStart: coordinator.weekStart(containing: day))
            session.id = edit.id
            put(session, on: day)
            context.insert(session)
            switch modality {
            case .strength:
                guard let focus else { return nil }
                if let slots {
                    session.half = focus.half
                    session.focus = focus
                    fill(session, with: slots, for: edit)
                } else {
                    coordinator.fill(session, with: .lift(focus), in: context)
                }
            case .running:
                coordinator.fill(session, with: .run(run.kind ?? .easy), in: context)
                change(session, to: run)
                explain(session) { $0.typeFrom = .claude }
            case .yoga:
                coordinator.fill(session, with: .yoga, in: context)
            }
            return (session, [:])
        }
    }

    /// Last on the day. The hour only orders a day's sessions, starting at 6 as the planner does.
    private func put(_ session: TrainingSession, on day: Date) {
        let start = calendar.startOfDay(for: day)
        let last = sessions(from: start).filter { $0.id != session.id && calendar.isDate($0.date, inSameDayAs: start) }.map { calendar.component(.hour, from: $0.date) }.max()
        session.date = calendar.date(bySettingHour: min(23, max(6, (last ?? 5) + 1)), minute: 0, second: 0, of: start) ?? start
        session.weekStart = coordinator.weekStart(containing: start)
    }

    private func change(_ session: TrainingSession, to run: ScheduleRules.Run) {
        if let kind = run.kind, kind != session.runKind {
            coordinator.fill(session, with: .run(kind), in: context)
            explain(session) { $0.typeFrom = .claude }
        }
        if let workout = run.workout {
            session.qualityWorkout = workout
            explain(session) { $0.workoutFrom = .claude }
        }
        if let minutes = run.minutes {
            session.plannedMinutes = Double(minutes)
            explain(session) { $0.minutesFrom = .claude; $0.budget = nil }
        }
    }

    private func explain(_ session: TrainingSession, _ change: (inout RunReason) -> Void) {
        var reason = session.runReason ?? .unknown
        change(&reason)
        session.runReason = reason
    }

    private func fill(_ session: TrainingSession, with slots: [ScheduleRules.Slot], for edit: ScheduleEdit) {
        let old = session.orderedExercises
        let kept = Set(slots.compactMap(\.origin))
        for (index, exercise) in old.enumerated() where !kept.contains(index) {
            session.exercises.removeAll { $0 === exercise }
            context.delete(exercise)
        }
        let settings = coordinator.exerciseSettings(in: context)
        let readiness = coordinator.readiness(on: session.date, entries: coordinator.loadEntries(in: context))
        let history = coordinator.history(in: context)
        let bodyweight = coordinator.profile(in: context).bodyweightKg
        for (order, slot) in slots.enumerated() {
            guard let movement = ExerciseLibrary.exercise(id: slot.exerciseID)?.configured(with: settings[slot.exerciseID]) else { continue }
            let exercise: PlannedExercise
            if let origin = slot.origin, old.indices.contains(origin) {
                exercise = old[origin]
                if slot.replaces != nil { coordinator.replace(exercise, with: movement, in: context) }
            } else {
                let half = session.half ?? movement.half
                let request = StrengthSessionRequest(half: half, focus: session.focus ?? FocusArea.areas(for: half)[0], history: history, readiness: readiness.loadMultiplier,
                                                     readinessReason: readiness.cutReason, loadReadiness: readiness.loadOnlyMultiplier, setReduction: readiness.setReduction, bodyweightKg: bodyweight)
                exercise = PlannedExercise(prescription: WorkoutGenerator.prescription(adding: movement, for: request), order: order)
                session.exercises.append(exercise)
            }
            exercise.order = order
            guard let target = slot.target else { continue }
            let before = exercise.scheme
            let scheme = SetScheme(sets: target.sets ?? before.sets, reps: target.reps ?? before.reps, rir: target.rir ?? before.rir)
            if exercise.plannerScheme == nil { exercise.plannerScheme = before }
            exercise.scheme = scheme
            exercise.explain { why in
                if target.sets != nil { why.setsFrom = .claude; why.setsTakenOff = 0 }
                if target.reps != nil { why.repsFrom = .claude }
                if target.rir != nil { why.rirFrom = .claude }
                if target.weightKg != nil { why.weight = .claude(editID: edit.id) }
            }
            let hasNewReps = scheme.reps != before.reps || scheme.rir != before.rir
            for set in exercise.sets where hasNewReps || target.weightKg != nil || set.index >= scheme.sets {
                exercise.sets.removeAll { $0 === set }
                context.delete(set)
            }
            if let weight = target.weightKg {
                exercise.isDeload = exercise.isDeload && weight <= exercise.prescribedWeightKg ?? 0
                exercise.prescribedWeightKg = weight
                exercise.isWeightFixed = true
                exercise.rationale = "Claude set this weight. \(edit.reason)"
            } else if hasNewReps {
                let result = Progression.nextLoad(for: movement, history: history, repRange: scheme.reps, targetRIR: scheme.rir, readiness: readiness.loadMultiplier,
                                                  readinessReason: readiness.cutReason, loadReadiness: readiness.loadOnlyMultiplier, bodyweightKg: bodyweight)
                exercise.prescribe(result)
                exercise.isWeightFixed = false
            }
        }
        coordinator.refreshMinutes(session, in: context)
    }

    // MARK: Undo

    /// Whether one tap can still put the session back: not started, not changed since, and its old day not gone.
    func canUndo(_ record: ScheduleEditRecord, now: Date = .now) -> Bool {
        guard record.status == .applied, let session = session(record.sessionID) else { return false }
        let scheduled = scheduled(session)
        guard scheduled.status == .planned || scheduled.status == .skipped, scheduled.version(calendar: calendar) == record.versionAfter else { return false }
        guard let before = snapshot(of: record) else { return record.before == nil }
        return before.date >= calendar.startOfDay(for: now)
    }

    func undo(_ record: ScheduleEditRecord, now: Date = .now) {
        guard canUndo(record, now: now), let session = session(record.sessionID) else { return }
        if let before = snapshot(of: record) { before.restore(session, in: context) } else { context.delete(session) }
        record.status = .undone
        record.decidedAt = now
        record.isReported = false
        guard (try? context.save()) != nil else { return context.rollback() }
        coordinator.applyRecovery(in: context)
    }

    private func snapshot(of record: ScheduleEditRecord) -> SessionSnapshot? {
        record.before.flatMap { try? JSONDecoder().decode(SessionSnapshot.self, from: $0) }
    }
}
