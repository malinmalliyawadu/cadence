import Foundation

/// Everything a week is planned from, as plain values: what the athlete wants, what they have done, and where
/// the focus rotation stands. Planning is worked out from this alone, so a week can be drafted without
/// touching anything saved. `PlanCoordinator` saves a draft; the preview never does.
public struct PlanState: Sendable, Hashable {
    /// What a whole week holds. Its `weekStart` is set when a week is drafted.
    public var preferences: PlannerPreferences
    public var equipment: Set<Equipment>
    public var bodyweightKg: Double
    public var alwaysUpper: [String]
    public var alwaysLower: [String]
    public var settings: [String: ExerciseSettings]
    public var hasRaceGoal: Bool
    /// The half trained last. The next lift is the other.
    public var lastHalf: BodyHalf?
    public var upperFocus: FocusArea
    public var lowerFocus: FocusArea
    /// What the last session of each half held, so the next differs.
    public var recentUpper: Set<String>
    public var recentLower: Set<String>
    public var history: [ExerciseHistoryEntry]
    public var load: [LoadEntry]
    public var runs: [RunEffort]
    public var forecasts: [DayForecast]

    public init(preferences: PlannerPreferences, equipment: Set<Equipment> = Set(Equipment.allCases), bodyweightKg: Double, alwaysUpper: [String] = [], alwaysLower: [String] = [],
                settings: [String: ExerciseSettings] = [:], hasRaceGoal: Bool = false, lastHalf: BodyHalf? = nil, upperFocus: FocusArea, lowerFocus: FocusArea, recentUpper: Set<String> = [],
                recentLower: Set<String> = [], history: [ExerciseHistoryEntry] = [], load: [LoadEntry] = [], runs: [RunEffort] = [], forecasts: [DayForecast] = []) {
        self.preferences = preferences
        self.equipment = equipment
        self.bodyweightKg = bodyweightKg
        self.alwaysUpper = alwaysUpper
        self.alwaysLower = alwaysLower
        self.settings = settings
        self.hasRaceGoal = hasRaceGoal
        self.lastHalf = lastHalf
        self.upperFocus = upperFocus
        self.lowerFocus = lowerFocus
        self.recentUpper = recentUpper
        self.recentLower = recentLower
        self.history = history
        self.load = load
        self.runs = runs
        self.forecasts = forecasts
    }
}

/// A week worked out but not saved.
public struct WeekDraft: Sendable, Hashable {
    public struct Session: Sendable, Hashable {
        /// The start of its day.
        public let day: Date
        /// Its place among the day's sessions, from 0.
        public let order: Int
        public let planned: PlannedSession
        /// What a lift holds.
        public let strength: GeneratedStrengthSession?
        public let runKind: RunKind?
        public let workout: QualityWorkout?
        public let runReason: RunReason?
    }

    public let plan: WeekPlan
    /// In the order of the week.
    public let sessions: [Session]
}

extension PlanState {
    /// Drafts the week starting on `weekStart`, with nothing before `today`.
    public func draftWeek(starting weekStart: Date, from today: Date, calendar: Calendar) -> WeekDraft {
        var preferences = preferences
        preferences.weekStart = weekStart
        for index in 0..<7 {
            if let day = calendar.date(byAdding: .day, value: index, to: weekStart), day < today { preferences.unavailableDays.insert(index) }
        }
        let snapshot = LoadAnalysis.snapshot(entries: load, planningOn: max(today, weekStart), calendar: calendar)
        let lifts = lifts(preferences.strengthSessions, weekStart: weekStart, readiness: Readiness.from(snapshot))
        let plan = WeekPlanner.plan(.init(preferences: preferences, strength: lifts.map(StrengthSlot.init), forecasts: forecasts, load: snapshot, calendar: calendar))
        let workout: QualityWorkout = hasRaceGoal ? QualityWorkout.rotation(weekStart: weekStart, calendar: calendar) : .threshold

        let sessions = plan.days.flatMap { day in
            day.sessions.enumerated().map { order, planned in
                switch planned.kind {
                case .strength(let index, _, _):
                    WeekDraft.Session(day: day.date, order: order, planned: planned, strength: lifts[index], runKind: nil, workout: nil, runReason: nil)
                case .run(let kind):
                    WeekDraft.Session(day: day.date, order: order, planned: planned, strength: nil, runKind: kind, workout: kind == .quality ? workout : nil,
                                      runReason: RunReason(typeFrom: .weekPlan, minutesFrom: .weekLoad, budget: planned.budget,
                                                           workoutFrom: kind == .quality ? (hasRaceGoal ? .raceGoalRotation : .standard) : nil))
                case .yoga:
                    WeekDraft.Session(day: day.date, order: order, planned: planned, strength: nil, runKind: nil, workout: nil, runReason: nil)
                }
            }
        }
        return WeekDraft(plan: plan, sessions: sessions)
    }

    /// The week's lifts in turn: halves alternate from the last one trained, and each half's focus moves on.
    private func lifts(_ count: Int, weekStart: Date, readiness: Readiness) -> [GeneratedStrengthSession] {
        var state = self
        return (0..<count).map { index in
            let half: BodyHalf = state.lastHalf == .upper ? .lower : .upper
            let focus = half == .upper ? state.upperFocus : state.lowerFocus
            let session = WorkoutGenerator.generate(StrengthSessionRequest(
                half: half,
                focus: focus,
                availableEquipment: equipment,
                recentExerciseIDs: half == .upper ? state.recentUpper : state.recentLower,
                history: history,
                readiness: readiness.loadMultiplier,
                setReduction: readiness.setReduction,
                variationSeed: Int(weekStart.timeIntervalSince1970 / 86_400) + index,
                bodyweightKg: bodyweightKg,
                alwaysIncluded: half == .upper ? alwaysUpper : alwaysLower,
                settings: settings
            ))
            state.finishLift(half: half, focus: focus, exerciseIDs: Set(session.prescriptions.map(\.exercise.id)))
            return session
        }
    }

    fileprivate mutating func finishLift(half: BodyHalf, focus: FocusArea?, exerciseIDs: Set<String>) {
        lastHalf = half
        if half == .upper {
            if let focus { upperFocus = focus.next }
            recentUpper = exerciseIDs
        } else {
            if let focus { lowerFocus = focus.next }
            recentLower = exerciseIDs
        }
    }
}

/// What the days after the last planned week would hold if they were planned now. Worked out from a copy of the
/// plan's state and never saved, so it changes no session, no plan and no progression.
///
/// It takes what is already planned as done: the focus moves on and its load counts, or the next week would look
/// like a taper. Weights come only from sets that were logged, since nobody knows yet how the planned ones will go.
public struct SchedulePreview: Sendable, Hashable {
    /// A session already saved from this week on, as much as the preview needs.
    public struct Saved: Sendable, Hashable {
        public var date: Date
        public var weekStart: Date
        public var modality: Modality
        public var half: BodyHalf?
        public var focus: FocusArea?
        public var exerciseIDs: Set<String>
        public var load: Double
        /// Planned, and today or later. Finished ones are in the state's history already, and missed ones were not trained.
        public var isStillToCome: Bool

        public init(date: Date, weekStart: Date, modality: Modality, half: BodyHalf? = nil, focus: FocusArea? = nil, exerciseIDs: Set<String> = [], load: Double, isStillToCome: Bool) {
            self.date = date
            self.weekStart = weekStart
            self.modality = modality
            self.half = half
            self.focus = focus
            self.exerciseIDs = exerciseIDs
            self.load = load
            self.isStillToCome = isStillToCome
        }
    }

    public static let days = 14

    public struct Session: Sendable, Hashable {
        public let weekStart: Date
        public let draft: WeekDraft.Session
        public let pace: PaceRange?
        public let paceReason: PaceReason?
    }

    public let madeAt: Date
    /// The last day it covers.
    public let through: Date
    public let sessions: [Session]

    public init(madeAt: Date, through: Date, sessions: [Session]) {
        self.madeAt = madeAt
        self.through = through
        self.sessions = sessions
    }

    /// `thisWeek` is the Monday of the week `now` is in. A week with anything saved in it is planned, and left out.
    public static func make(from state: PlanState, saved: [Saved], thisWeek: Date, now: Date, calendar: Calendar) -> SchedulePreview {
        let today = calendar.startOfDay(for: now)
        let through = calendar.date(byAdding: .day, value: days - 1, to: today) ?? today
        let planned = Set(saved.map(\.weekStart))
        var state = state
        var sessions: [Session] = []
        var week = thisWeek
        while week <= through {
            if planned.contains(week) {
                for session in saved.filter({ $0.weekStart == week && $0.isStillToCome }).sorted(by: { $0.date < $1.date }) {
                    if session.modality == .strength, let half = session.half { state.finishLift(half: half, focus: session.focus, exerciseIDs: session.exerciseIDs) }
                    state.load.append(LoadEntry(date: session.date, modality: session.modality, load: session.load))
                }
            } else {
                for draft in state.draftWeek(starting: week, from: today, calendar: calendar).sessions {
                    if let lift = draft.strength { state.finishLift(half: lift.half, focus: lift.focus, exerciseIDs: Set(lift.prescriptions.map(\.exercise.id))) }
                    state.load.append(LoadEntry(date: draft.day, modality: draft.planned.modality, load: draft.planned.estimatedLoad))
                    guard draft.day <= through else { continue }
                    let vdot = RunPacing.fitness(from: state.runs, asOf: draft.day)
                    sessions.append(Session(
                        weekStart: week, draft: draft,
                        pace: draft.runKind.flatMap { RunPacing.target(for: $0, vdot: vdot, zones: nil, workout: draft.workout ?? .threshold).pace },
                        paceReason: draft.runKind.map { RunPacing.paceReason(for: $0, workout: draft.workout, runs: state.runs, asOf: draft.day) }
                    ))
                }
            }
            guard let next = calendar.date(byAdding: .day, value: 7, to: week) else { break }
            week = next
        }
        return SchedulePreview(madeAt: now, through: through, sessions: sessions)
    }
}
