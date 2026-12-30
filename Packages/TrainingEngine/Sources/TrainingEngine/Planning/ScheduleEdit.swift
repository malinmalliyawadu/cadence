import Foundation

/// A change to the schedule asked for through the athlete's server. It is only a request:
/// `ScheduleRules` decides, against what is on the phone at the time.
public struct ScheduleEdit: Decodable, Sendable, Hashable, Identifiable {
    public enum Kind: String, Decodable, Sendable { case edit, add, skip }

    /// What an exercise should be planned at. Anything nil is left to Cadence.
    public struct Target: Decodable, Sendable, Hashable {
        public var sets: Int?
        public var minReps: Int?
        public var maxReps: Int?
        public var rir: Int?
        public var weightKg: Double?

        public init(sets: Int? = nil, minReps: Int? = nil, maxReps: Int? = nil, rir: Int? = nil, weightKg: Double? = nil) {
            self.sets = sets
            self.minReps = minReps
            self.maxReps = maxReps
            self.rir = rir
            self.weightKg = weightKg
        }

        public var reps: ClosedRange<Int>? { minReps.flatMap { low in maxReps.flatMap { low <= $0 ? low...$0 : nil } } }

        /// This target with whatever `later` says instead.
        func updated(with later: Target) -> Target {
            Target(sets: later.sets ?? sets, minReps: later.minReps ?? minReps, maxReps: later.maxReps ?? maxReps, rir: later.rir ?? rir,
                   weightKg: later.weightKg ?? weightKg)
        }
    }

    public struct Change: Decodable, Sendable, Hashable {
        public enum Action: String, Decodable, Sendable {
            case changeExercise = "change_exercise", swapExercise = "swap_exercise", addExercise = "add_exercise", removeExercise = "remove_exercise"
            case reorderExercises = "reorder_exercises", changeRun = "change_run", move
        }

        public var action: Action
        public var exerciseId: String?
        public var newExerciseId: String?
        public var exerciseIds: [String]?
        /// From 1.
        public var position: Int?
        public var target: Target
        public var runType: RunKind?
        public var workout: QualityWorkout?
        public var minutes: Int?
        public var date: String?

        private enum Key: String, CodingKey { case action, exerciseId, newExerciseId, exerciseIds, position, runType, workout, minutes, date }

        public init(from decoder: any Decoder) throws {
            let values = try decoder.container(keyedBy: Key.self)
            action = try values.decode(Action.self, forKey: .action)
            exerciseId = try values.decodeIfPresent(String.self, forKey: .exerciseId)
            newExerciseId = try values.decodeIfPresent(String.self, forKey: .newExerciseId)
            exerciseIds = try values.decodeIfPresent([String].self, forKey: .exerciseIds)
            position = try values.decodeIfPresent(Int.self, forKey: .position)
            target = try Target(from: decoder)
            runType = try values.decodeIfPresent(RunKind.self, forKey: .runType)
            workout = try values.decodeIfPresent(QualityWorkout.self, forKey: .workout)
            minutes = try values.decodeIfPresent(Int.self, forKey: .minutes)
            date = try values.decodeIfPresent(String.self, forKey: .date)
        }
    }

    public struct NewLift: Decodable, Sendable, Hashable {
        public var exerciseId: String
        public var target: Target

        private enum Key: String, CodingKey { case exerciseId }

        public init(from decoder: any Decoder) throws {
            exerciseId = try decoder.container(keyedBy: Key.self).decode(String.self, forKey: .exerciseId)
            target = try Target(from: decoder)
        }
    }

    public struct Seen: Decodable, Sendable, Hashable {
        public var id: UUID
        public var version: String
    }

    public var id: UUID
    public var kind: Kind
    /// For an added session, the ID it will have.
    public var sessionId: UUID
    /// The session's day, or the day to add one to.
    public var date: String
    public var reason: String
    /// The version of the session the edit was based on.
    public var version: String?
    public var changes: [Change]?
    /// For an added session, what was on the day when it was asked for.
    public var day: [Seen]?
    public var type: Modality?
    public var focus: FocusArea?
    public var exercises: [NewLift]?
    public var runType: RunKind?
    public var workout: QualityWorkout?
    public var minutes: Int?

    /// One the server is holding. An edit this version of Cadence cannot read still has an ID, so it can be turned down by name.
    public struct Waiting: Decodable, Sendable {
        public let id: UUID
        public let edit: ScheduleEdit?

        private enum Key: String, CodingKey { case id }

        public init(from decoder: any Decoder) throws {
            id = try decoder.container(keyedBy: Key.self).decode(UUID.self, forKey: .id)
            edit = try? ScheduleEdit(from: decoder)
        }
    }

    private struct Answer: Decodable { let edits: [Waiting] }

    /// The edits in the server's answer, oldest first, or nil when it is not that server's answer.
    public static func waiting(in data: Data) -> [Waiting]? {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return (try? decoder.decode(Answer.self, from: data))?.edits
    }
}

/// Decides whether an edit can go ahead, against the schedule and settings on the phone.
public struct ScheduleRules: Sendable {
    /// Every session from today on, and any other an edit names.
    public var sessions: [ScheduledSession]
    public var today: Date
    /// The Mondays of planned weeks.
    public var plannedWeeks: Set<Date>
    /// 0 is Monday.
    public var unavailableDays: Set<Int>
    public var equipment: Set<Equipment>
    public var settings: [String: ExerciseSettings]
    public var alwaysIncluded: Set<String>
    /// The version each session was left at by the last edit applied to it. While it is still at that version, the
    /// athlete has not touched it since.
    public var leftByEdits: [UUID: String]
    public var calendar: Calendar

    public init(sessions: [ScheduledSession], today: Date, plannedWeeks: Set<Date>, unavailableDays: Set<Int>, equipment: Set<Equipment>, settings: [String: ExerciseSettings],
                alwaysIncluded: Set<String>, leftByEdits: [UUID: String] = [:], calendar: Calendar) {
        self.sessions = sessions
        self.today = calendar.startOfDay(for: today)
        self.plannedWeeks = plannedWeeks
        self.unavailableDays = unavailableDays
        self.equipment = equipment
        self.settings = settings
        self.alwaysIncluded = alwaysIncluded
        self.leftByEdits = leftByEdits
        self.calendar = calendar
    }

    /// One exercise of the session as the edit leaves it.
    public struct Slot: Sendable, Hashable {
        /// Where it was in the session before. Nil when it is new.
        public var origin: Int?
        public var exerciseID: String
        /// The exercise it takes the place of.
        public var replaces: String?
        public var target: ScheduleEdit.Target?
    }

    public struct Run: Sendable, Hashable {
        public var kind: RunKind?
        public var workout: QualityWorkout?
        public var minutes: Int?
    }

    public enum Plan: Sendable, Hashable {
        /// Nil parts stay as they are.
        case change(UUID, slots: [Slot]?, run: Run?, day: Date?)
        case add(Modality, day: Date, focus: FocusArea?, slots: [Slot]?, run: Run)
        case skip(UUID)
    }

    /// Why an edit was turned down, for whoever asked for it.
    public struct Rejection: Error, Sendable, Hashable {
        public let why: String
        public init(_ why: String) { self.why = why }
    }

    static let sets = 1...10, reps = 1...50, rir = 0...5, weight = 0.0...500.0, minutes = 10...300, mostLifts = 12

    public func plan(for edit: ScheduleEdit) -> Result<Plan, Rejection> {
        do throws(Rejection) {
            return .success(try decide(edit))
        } catch {
            return .failure(error)
        }
    }

    private func decide(_ edit: ScheduleEdit) throws(Rejection) -> Plan {
        guard !edit.reason.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw Rejection("It has no reason.") }
        switch edit.kind {
        case .add: return try added(edit)
        case .skip: return .skip(try editable(edit).id)
        case .edit: return try changed(try editable(edit), by: edit.changes ?? [])
        }
    }

    private func editable(_ edit: ScheduleEdit) throws(Rejection) -> ScheduledSession {
        guard let session = sessions.first(where: { $0.id == edit.sessionId }) else {
            throw Rejection("That session is no longer in the schedule. It was deleted or its week was planned again.")
        }
        switch session.status {
        case .planned: break
        case .inProgress: throw Rejection("The session had already started, so it was left as it was.")
        case .completed: throw Rejection("The session was already finished.")
        case .skipped: throw Rejection("The session was already skipped.")
        }
        guard session.date >= today else { throw Rejection("The session's date has passed.") }
        guard let version = edit.version, version == session.version(calendar: calendar) else {
            throw Rejection("The session was changed in Cadence after this edit was based on it, so it was left as it was.")
        }
        return session
    }

    private func changed(_ session: ScheduledSession, by changes: [ScheduleEdit.Change]) throws(Rejection) -> Plan {
        guard !changes.isEmpty else { throw Rejection("It does not say what to change.") }
        var slots = session.lifts.enumerated().map { Slot(origin: $0, exerciseID: $1.exerciseID) }
        var touchesLifts = false
        var run: Run?
        var day: Date?

        func index(of id: String?) throws(Rejection) -> Int {
            guard session.modality == .strength else { throw Rejection("That is not a strength session, so it has no exercises.") }
            let found = slots.indices.filter { slots[$0].exerciseID == id }
            guard let first = found.first else { throw Rejection("\(name(id)) is not in the session.") }
            guard found.count == 1 else { throw Rejection("\(name(id)) is in the session twice.") }
            return first
        }

        for change in changes {
            switch change.action {
            case .changeExercise:
                let at = try index(of: change.exerciseId)
                guard change.target != .init() else { throw Rejection("It does not say what to change about \(name(change.exerciseId)).") }
                try check(change.target, for: try known(change.exerciseId))
                slots[at].target = (slots[at].target ?? .init()).updated(with: change.target)
                touchesLifts = true
            case .swapExercise:
                let at = try index(of: change.exerciseId)
                let new = try addable(change.newExerciseId, half: session.half, among: slots)
                try check(change.target, for: new)
                slots[at] = Slot(origin: slots[at].origin, exerciseID: new.id, replaces: slots[at].replaces ?? slots[at].exerciseID, target: change.target)
                touchesLifts = true
            case .addExercise:
                guard session.modality == .strength else { throw Rejection("That is not a strength session, so it has no exercises.") }
                let new = try addable(change.exerciseId, half: session.half, among: slots)
                try check(change.target, for: new)
                guard slots.count < Self.mostLifts else { throw Rejection("The session is full.") }
                let at = min(max((change.position ?? slots.count + 1) - 1, 0), slots.count)
                slots.insert(Slot(origin: nil, exerciseID: new.id, target: change.target), at: at)
                touchesLifts = true
            case .removeExercise:
                slots.remove(at: try index(of: change.exerciseId))
                guard !slots.isEmpty else { throw Rejection("That would leave the session with no exercises.") }
                touchesLifts = true
            case .reorderExercises:
                let order = change.exerciseIds ?? []
                guard session.modality == .strength, order.sorted() == slots.map(\.exerciseID).sorted(), Set(order).count == order.count else {
                    throw Rejection("The new order does not list every exercise in the session once.")
                }
                slots = order.compactMap { id in slots.first { $0.exerciseID == id } }
                touchesLifts = true
            case .changeRun:
                guard session.modality == .running else { throw Rejection("That session is not a run.") }
                let new = Run(kind: change.runType ?? run?.kind, workout: change.workout ?? run?.workout, minutes: change.minutes ?? run?.minutes)
                guard new != Run() else { throw Rejection("It does not say what to change about the run.") }
                try check(new, kind: new.kind ?? session.runKind)
                run = new
            case .move:
                let to = try openDay(change.date)
                guard !calendar.isDate(to, inSameDayAs: session.date) else { throw Rejection("The session is already on that day.") }
                day = to
            }
        }
        return .change(session.id, slots: touchesLifts ? slots : nil, run: run, day: day)
    }

    private func added(_ edit: ScheduleEdit) throws(Rejection) -> Plan {
        let day = try openDay(edit.date)
        guard !sessions.contains(where: { $0.id == edit.id }) else { throw Rejection("That session has already been added.") }
        try checkUntouched(day, seen: edit.day ?? [])
        guard let type = edit.type else { throw Rejection("It does not say what kind of session to add.") }
        let run = Run(kind: edit.runType, workout: edit.workout, minutes: edit.minutes)
        switch type {
        case .strength:
            guard let focus = edit.focus else { throw Rejection("A strength session needs a focus.") }
            guard let wanted = edit.exercises else { return .add(type, day: day, focus: focus, slots: nil, run: Run()) }
            guard (1...Self.mostLifts).contains(wanted.count) else { throw Rejection("A strength session holds 1 to \(Self.mostLifts) exercises.") }
            var slots: [Slot] = []
            for lift in wanted {
                let new = try addable(lift.exerciseId, half: focus.half, among: slots)
                try check(lift.target, for: new)
                slots.append(Slot(origin: nil, exerciseID: new.id, target: lift.target))
            }
            return .add(type, day: day, focus: focus, slots: slots, run: Run())
        case .running:
            guard run.kind != nil else { throw Rejection("A run needs a type.") }
            try check(run, kind: run.kind)
            return .add(type, day: day, focus: nil, slots: nil, run: run)
        case .yoga:
            return .add(type, day: day, focus: nil, slots: nil, run: Run())
        }
    }

    // MARK: Checks

    /// The day still holds what it did when the session was asked for, counting only the athlete's own changes.
    private func checkUntouched(_ day: Date, seen: [ScheduleEdit.Seen]) throws(Rejection) {
        let seen = Dictionary(seen.map { ($0.id, $0.version) }) { first, _ in first }
        let here = Set(sessions.filter { calendar.isDate($0.date, inSameDayAs: day) }.map(\.id))
        for id in here.union(seen.keys) {
            let version = sessions.first { $0.id == id }?.version(calendar: calendar)
            let isAsSeen = here.contains(id) && version != nil && seen[id] == version
            let isFromAnEdit = version != nil && leftByEdits[id] == version
            guard isAsSeen || isFromAnEdit else { throw Rejection("That day was changed in Cadence after this was asked for, so nothing was added.") }
        }
    }

    private func openDay(_ text: String?) throws(Rejection) -> Date {
        guard let day = text.flatMap({ ScheduleDay.date($0, in: calendar) }) else { throw Rejection("That is not a date.") }
        guard day >= today else { throw Rejection("That date has passed.") }
        let index = (calendar.component(.weekday, from: day) + 5) % 7 // 0 is Monday
        guard let monday = calendar.date(byAdding: .day, value: -index, to: day), plannedWeeks.contains(monday) else { throw Rejection("That week is not planned yet.") }
        guard !unavailableDays.contains(index) else { throw Rejection("That is a day set as unavailable in Cadence.") }
        return day
    }

    private func known(_ id: String?) throws(Rejection) -> Exercise {
        guard let exercise = id.flatMap(ExerciseLibrary.exercise(id:)) else { throw Rejection("Cadence does not know that exercise.") }
        return exercise.configured(with: settings[exercise.id])
    }

    private func addable(_ id: String?, half: BodyHalf?, among slots: [Slot]) throws(Rejection) -> Exercise {
        let exercise = try known(id)
        if let why = Self.whyNotAdd(exercise, equipment: equipment, alwaysIncluded: alwaysIncluded) { throw Rejection(why) }
        guard exercise.half == half else { throw Rejection("\(exercise.name) is for the other half of the body.") }
        guard !slots.contains(where: { $0.exerciseID == exercise.id }) else { throw Rejection("\(exercise.name) is already in the session.") }
        return exercise
    }

    /// Why nobody but the athlete can put a movement into a session. Being in every session wins over how often to suggest it.
    public static func whyNotAdd(_ exercise: Exercise, equipment: Set<Equipment>, alwaysIncluded: Set<String>) -> String? {
        if !alwaysIncluded.contains(exercise.id) {
            switch exercise.settings.suggestion {
            case .never: return "\(exercise.name) is set to Never in Cadence."
            case .less: return "\(exercise.name) is set to Less often in Cadence."
            case .normal, .more: break
            }
        }
        return equipment.contains(exercise.equipment) ? nil : "\(exercise.name) needs equipment that is turned off in Cadence."
    }

    private func check(_ target: ScheduleEdit.Target, for exercise: Exercise) throws(Rejection) {
        guard target.sets.map(Self.sets.contains) ?? true, target.rir.map(Self.rir.contains) ?? true, target.weightKg.map(Self.weight.contains) ?? true,
              target.minReps.map(Self.reps.contains) ?? true, target.maxReps.map(Self.reps.contains) ?? true,
              (target.minReps == nil && target.maxReps == nil) || target.reps != nil else { throw Rejection("The sets, reps, reps in reserve or weight for \(exercise.name) are not possible.") }
        if let weight = target.weightKg, abs(exercise.loadable(weight) - weight) > 0.001 {
            throw Rejection("\(ScheduleWords.kg(weight)) cannot be loaded on \(exercise.name). The nearest under it is \(ScheduleWords.kg(exercise.loadable(weight))).")
        }
    }

    private func check(_ run: Run, kind: RunKind?) throws(Rejection) {
        guard run.minutes.map(Self.minutes.contains) ?? true else { throw Rejection("A run is \(Self.minutes.lowerBound) to \(Self.minutes.upperBound) minutes.") }
        guard run.workout == nil || kind == .quality else { throw Rejection("Only a quality run has a workout.") }
    }

    private func name(_ id: String?) -> String { id.flatMap(ExerciseLibrary.exercise(id:))?.name ?? "That exercise" }
}

/// What an edit changed, in the athlete's words.
public enum ScheduleWords {
    static func kg(_ weight: Double) -> String { "\(weight.formatted(.number.precision(.fractionLength(0...2)).grouping(.never))) kg" }
    private static func reps(_ lift: ScheduledSession.Lift) -> String { lift.repLower == lift.repUpper ? "\(lift.repLower)" : "\(lift.repLower) to \(lift.repUpper)" }
    private static func summary(_ lift: ScheduledSession.Lift) -> String {
        "\(lift.sets) \(lift.sets == 1 ? "set" : "sets") of \(reps(lift))" + (lift.weightKg.map { " at \(kg($0))" } ?? "")
    }
    private static func name(_ id: String) -> String { ExerciseLibrary.exercise(id: id)?.name ?? id }

    /// One line per change. `swaps` has what each new exercise took the place of.
    public static func changes(from before: ScheduledSession?, to after: ScheduledSession, swaps: [String: String] = [:], calendar: Calendar) -> [String] {
        guard let before else { return ["Added to your week"] }
        if after.status == .skipped, before.status != .skipped { return ["Skipped"] }
        var lines: [String] = []
        if !calendar.isDate(before.date, inSameDayAs: after.date) {
            var style = Date.FormatStyle.dateTime.weekday(.wide)
            style.timeZone = calendar.timeZone
            style.calendar = calendar
            lines.append("Moved to \(after.date.formatted(style)) from \(before.date.formatted(style))")
        }
        if before.runKind != after.runKind || before.workout != after.workout { lines.append("\(after.title), was \(before.title.lowercased())") }
        if after.modality != .strength, before.minutes != after.minutes { lines.append("\(Int(after.minutes)) minutes, was \(Int(before.minutes))") }

        for lift in after.lifts {
            if let old = before.lifts.first(where: { $0.exerciseID == lift.exerciseID }) {
                var parts: [String] = []
                if old.sets != lift.sets { parts.append("\(lift.sets) \(lift.sets == 1 ? "set" : "sets"), was \(old.sets)") }
                if reps(old) != reps(lift) { parts.append("\(reps(lift)) reps, was \(reps(old))") }
                if old.rir != lift.rir { parts.append("\(lift.rir) in reserve, was \(old.rir)") }
                if old.weightKg != lift.weightKg, let weight = lift.weightKg { parts.append(kg(weight) + (old.weightKg.map { ", was \(kg($0))" } ?? "")) }
                if parts.isEmpty, !old.setsByHand.isEmpty, lift.setsByHand.isEmpty { parts.append(summary(lift) + ", in place of sets you planned") }
                if !parts.isEmpty { lines.append("\(name(lift.exerciseID)): \(parts.joined(separator: "; "))") }
            } else if let old = swaps[lift.exerciseID] {
                lines.append("\(name(lift.exerciseID)) in place of \(name(old)): \(summary(lift))")
            } else {
                lines.append("Added \(name(lift.exerciseID)): \(summary(lift))")
            }
        }
        let replaced = Set(swaps.filter { swap in after.lifts.contains { $0.exerciseID == swap.key } }.values)
        for lift in before.lifts where !replaced.contains(lift.exerciseID) && !after.lifts.contains(where: { $0.exerciseID == lift.exerciseID }) {
            lines.append("Removed \(name(lift.exerciseID))")
        }
        let stayed = before.lifts.map(\.exerciseID).filter { id in after.lifts.contains { $0.exerciseID == id } }
        if after.lifts.map(\.exerciseID).filter(stayed.contains) != stayed { lines.append("New order") }
        return lines.isEmpty ? ["No visible change"] : lines
    }
}
