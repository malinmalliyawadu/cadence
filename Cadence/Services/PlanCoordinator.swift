import Foundation
import Observation
import SwiftData
import TrainingEngine

/// Bridges the store and the engine: builds history, runs the generator and planner,
/// persists the week, and records completions.
@MainActor
@Observable
final class PlanCoordinator {
    enum Phase: Equatable {
        case idle
        case planning
        case failed(String)
    }

    private(set) var phase: Phase = .idle
    private(set) var lastPlan: WeekPlan?
    private(set) var forecastError: String?
    /// Today's recovery from the watch. Nil until Apple Health has been read this launch.
    private(set) var recovery: RecoveryStatus?

    let forecastProvider: any ForecastProviding
    var calendar: Calendar
    /// Called when finished training may have changed: a session done, an import, a Health sync. It must return at once.
    @ObservationIgnored var onTrainingChange: () -> Void = {}

    init(forecastProvider: any ForecastProviding = Forecasts.standard, calendar: Calendar = .current) {
        var calendar = calendar
        calendar.firstWeekday = 2 // Monday
        self.forecastProvider = forecastProvider
        self.calendar = calendar
    }

    // MARK: Profile

    func profile(in context: ModelContext) -> AthleteProfile {
        if let existing = try? context.fetch(FetchDescriptor<AthleteProfile>()).first { return existing }
        let profile = AthleteProfile()
        context.insert(profile)
        try? context.save()
        return profile
    }

    // MARK: Movement settings

    /// What the athlete has changed about each movement, by exercise ID.
    func exerciseSettings(in context: ModelContext) -> [String: ExerciseSettings] {
        let preferences = (try? context.fetch(FetchDescriptor<ExercisePreference>())) ?? []
        return Dictionary(preferences.map { ($0.exerciseID, $0.settings) }, uniquingKeysWith: { first, _ in first })
    }

    private func preference(for id: String, in context: ModelContext) -> ExercisePreference? {
        try? context.fetch(FetchDescriptor<ExercisePreference>(predicate: #Predicate { $0.exerciseID == id })).first
    }

    /// The movement in a slot as the athlete has set it up.
    func movement(for exercise: PlannedExercise, in context: ModelContext) -> Exercise? {
        exercise.exercise.map { $0.configured(with: preference(for: $0.id, in: context)?.settings) }
    }

    /// The weight of the last set logged on a movement. Nil until there is one, and until then its
    /// starting weight is what its first session goes by.
    func lastLoggedWeight(_ exercise: Exercise, in context: ModelContext) -> Double? {
        let id = exercise.id
        var descriptor = FetchDescriptor<SetRecord>(predicate: #Predicate { $0.completedAt != nil && $0.exercise?.exerciseID == id },
                                                    sortBy: [SortDescriptor(\.completedAt, order: .reverse)])
        descriptor.fetchLimit = 1
        return (try? context.fetch(descriptor))?.first?.weightKg
    }

    /// Saves what the athlete changed about a movement, and brings it into line wherever it is
    /// still to come: new sets and reps, a load on its new steps, or, when it is never to be suggested,
    /// the closest match in its place. A movement with sets logged or planned by hand is left alone.
    func configure(_ exercise: Exercise, settings: ExerciseSettings, notes: String, inEverySession: Bool, in context: ModelContext) {
        let existing = preference(for: exercise.id, in: context)
        let previous = existing?.settings ?? .standard
        let preference = existing ?? {
            let new = ExercisePreference(exerciseID: exercise.id)
            context.insert(new)
            return new
        }()
        preference.settings = settings
        preference.notes = notes.trimmingCharacters(in: .whitespacesAndNewlines)
        if preference.isEmpty { context.delete(preference) }

        var included = profile(in: context).alwaysIncluded(for: exercise.half)
        if included.contains(exercise.id) != inEverySession {
            if inEverySession { included.append(exercise.id) } else { included.removeAll { $0 == exercise.id } }
            setAlwaysIncluded(included, for: exercise.half, in: context)
        }
        if settings != previous { apply(settings, replacing: previous, to: exercise.configured(with: settings), in: context) }
        try? context.save()
    }

    private func apply(_ settings: ExerciseSettings, replacing previous: ExerciseSettings, to movement: Exercise, in context: ModelContext) {
        let today = calendar.startOfDay(for: .now)
        let strength = Modality.strength.rawValue
        let planned = SessionStatus.planned.rawValue
        let descriptor = FetchDescriptor<TrainingSession>(predicate: #Predicate {
            $0.modalityRaw == strength && $0.statusRaw == planned && $0.date >= today
        })
        let upcoming = ((try? context.fetch(descriptor)) ?? []).compactMap { session in
            session.exercises.first { $0.exerciseID == movement.id && $0.sets.isEmpty }.map { (session: session, exercise: $0) }
        }
        guard !upcoming.isEmpty else { return }
        let history = history(in: context)
        let entries = loadEntries(in: context)
        let bodyweight = profile(in: context).bodyweightKg
        for (session, exercise) in upcoming {
            if settings.suggestion == .never, previous.suggestion != .never,
               let replacement = swapOptions(for: exercise, in: context).first(where: { $0.exercise.settings.suggestion != .never }) {
                // The slot goes back to the planner's sets and reps before the replacement takes it.
                if previous.scheme != nil, let plannerScheme = exercise.plannerScheme { exercise.scheme = plannerScheme }
                swap(exercise, to: replacement.exercise, in: context)
            } else if settings.changesLoad(from: previous) {
                let readiness = readiness(on: session.date, entries: entries)
                if settings.scheme != previous.scheme {
                    if let own = settings.scheme {
                        if exercise.plannerScheme == nil { exercise.plannerScheme = exercise.scheme }
                        exercise.scheme = own.reduced(by: readiness.setReduction, for: movement.role)
                    } else if let plannerScheme = exercise.plannerScheme {
                        exercise.scheme = plannerScheme
                    }
                }
                let result = Progression.nextLoad(for: movement, history: history, repRange: exercise.repRange, targetRIR: exercise.targetRIR,
                                                  readiness: readiness.loadMultiplier, readinessReason: readiness.cutReason, bodyweightKg: bodyweight)
                exercise.prescribedWeightKg = result.weightKg
                exercise.rationale = result.rationale
                exercise.isDeload = result.decision == .deload
                exercise.isWeightFixed = false
                exercise.warmUpsDone = 0
            }
            refreshMinutes(session, in: context)
        }
    }

    // MARK: Dates

    func weekStart(containing date: Date) -> Date {
        let day = calendar.startOfDay(for: date)
        let weekday = calendar.component(.weekday, from: day) // 1 = Sunday
        let offset = (weekday - calendar.firstWeekday + 7) % 7
        return calendar.date(byAdding: .day, value: -offset, to: day) ?? day
    }

    // MARK: History

    func history(in context: ModelContext) -> [ExerciseHistoryEntry] {
        let completed = SessionStatus.completed.rawValue
        let descriptor = FetchDescriptor<TrainingSession>(predicate: #Predicate { $0.statusRaw == completed })
        let sessions = (try? context.fetch(descriptor)) ?? []
        return sessions.flatMap { $0.exercises.compactMap(\.historyEntry) }
    }

    func loadEntries(in context: ModelContext) -> [LoadEntry] {
        let completed = SessionStatus.completed.rawValue
        let descriptor = FetchDescriptor<TrainingSession>(predicate: #Predicate { $0.statusRaw == completed })
        let sessions = (try? context.fetch(descriptor)) ?? []
        return sessions.compactMap(\.loadEntry)
    }

    func loadSnapshot(in context: ModelContext, asOf date: Date = .now) -> LoadSnapshot {
        LoadAnalysis.snapshot(entries: loadEntries(in: context), asOf: date, calendar: calendar)
    }

    /// The snapshot to show the athlete. Until something is logged today, "today" is a zero
    /// that would drag the acute line down every morning, so the reference day is yesterday.
    func displaySnapshot(entries: [LoadEntry], now: Date = .now) -> LoadSnapshot {
        let hasLoadToday = entries.contains { calendar.isDate($0.date, inSameDayAs: now) }
        return hasLoadToday
            ? LoadAnalysis.snapshot(entries: entries, asOf: now, calendar: calendar)
            : LoadAnalysis.snapshot(entries: entries, planningOn: now, calendar: calendar)
    }

    func forecasts(in context: ModelContext) -> [DayForecast] {
        let descriptor = FetchDescriptor<ForecastDay>(sortBy: [SortDescriptor(\.date)])
        return ((try? context.fetch(descriptor)) ?? []).map(\.forecast)
    }

    // MARK: Recovery

    /// Readiness for a session on `date`: load up to the day before, and recovery if the session is today.
    func readiness(on date: Date, entries: [LoadEntry]) -> Readiness {
        let snapshot = LoadAnalysis.snapshot(entries: entries, planningOn: date, calendar: calendar)
        let todays = recovery.flatMap { calendar.isDate($0.asOf, inSameDayAs: date) && calendar.isDateInToday(date) ? $0 : nil }
        return Readiness.from(snapshot, recovery: todays)
    }

    func updateRecovery(_ status: RecoveryStatus, in context: ModelContext) {
        recovery = status
        applyRecovery(in: context)
    }

    /// Re-prescribes today's strength session when recovery calls for different loads than it is
    /// prescribed at. Only before anything is logged, and only movements whose sets the athlete
    /// has not planned by hand and whose weight was not asked for. Recovery is a today signal, so later sessions are left alone.
    func applyRecovery(in context: ModelContext) {
        let today = calendar.startOfDay(for: .now)
        guard let tomorrow = calendar.date(byAdding: .day, value: 1, to: today) else { return }
        let strength = Modality.strength.rawValue
        let planned = SessionStatus.planned.rawValue
        let descriptor = FetchDescriptor<TrainingSession>(predicate: #Predicate {
            $0.modalityRaw == strength && $0.statusRaw == planned && $0.date >= today && $0.date < tomorrow
        })
        let sessions = ((try? context.fetch(descriptor)) ?? []).filter { $0.loggedSetCount == 0 }
        guard !sessions.isEmpty else { return }
        let entries = loadEntries(in: context)
        let history = history(in: context)
        let bodyweight = profile(in: context).bodyweightKg
        let settings = exerciseSettings(in: context)
        for session in sessions {
            let readiness = readiness(on: session.date, entries: entries)
            let factor = readiness.recovery?.loadMultiplier ?? 1
            guard session.recoveryFactor != factor else { continue }
            for exercise in session.exercises where exercise.sets.isEmpty && !exercise.isWeightFixed {
                guard let movement = exercise.exercise?.configured(with: settings[exercise.exerciseID]) else { continue }
                let result = Progression.nextLoad(for: movement, history: history, repRange: exercise.repRange, targetRIR: exercise.targetRIR,
                                                  readiness: readiness.loadMultiplier, readinessReason: readiness.cutReason, bodyweightKg: bodyweight)
                exercise.prescribedWeightKg = result.weightKg
                exercise.rationale = result.rationale
                exercise.isDeload = result.decision == .deload
            }
            session.recoveryFactor = factor
        }
        try? context.save()
    }

    // MARK: Forecast

    func refreshForecast(in context: ModelContext) async {
        let profile = profile(in: context)
        do {
            let days = try await forecastProvider.forecast(latitude: profile.latitude, longitude: profile.longitude, days: 10)
            let existing = (try? context.fetch(FetchDescriptor<ForecastDay>())) ?? []
            var byDate = Dictionary(uniqueKeysWithValues: existing.map { ($0.date, $0) })
            for day in days {
                if let record = byDate[day.date] {
                    record.update(from: day)
                    byDate[day.date] = nil
                } else {
                    context.insert(ForecastDay(day))
                }
            }
            // Drop stale days that are no longer in the forecast window and are in the past.
            let today = calendar.startOfDay(for: .now)
            for stale in byDate.values where stale.date < today { context.delete(stale) }
            try context.save()
            forecastError = nil
        } catch {
            forecastError = "Forecast unavailable. Runs were placed without weather."
        }
    }

    // MARK: Planning

    /// Plans (or re-plans) the week containing `date`. Completed and skipped sessions are
    /// kept; untouched planned sessions are replaced. Days already past are not planned.
    func planWeek(containing date: Date = .now, in context: ModelContext) async {
        phase = .planning
        defer { phase = .idle }

        let profile = profile(in: context)
        let start = weekStart(containing: date)
        // The Week tab passes the week's Monday; days already gone are never planned on.
        let today = max(calendar.startOfDay(for: date), calendar.startOfDay(for: .now))

        // 1. Clear this week's untouched sessions. A lift with sets logged is under way, so it stays.
        let weekSessions = sessions(weekStart: start, in: context)
        let untouched = { (session: TrainingSession) in session.status == .planned && session.date >= today && session.loggedSetCount == 0 }
        for session in weekSessions where untouched(session) {
            context.delete(session)
        }
        // What fills the week: sessions done or under way, and those still to come. One planned on a
        // day already gone and never started was missed, not trained, so it does not use up the week.
        let kept = weekSessions.filter { !untouched($0) && ($0.status == .completed || $0.loggedSetCount > 0 || $0.date >= today) }

        // 2. Work out what is left to place this week.
        var prefs = profile.plannerPreferences(weekStart: start)
        let keptStrength = kept.filter { $0.modality == .strength }
        let keptYoga = kept.filter { $0.modality == .yoga }.count
        let keptRuns = kept.filter { $0.modality == .running }
        prefs.strengthSessions = max(0, prefs.strengthSessions - keptStrength.count)
        prefs.yogaSessions = max(0, prefs.yogaSessions - keptYoga)
        if keptRuns.contains(where: { $0.runKind == .long }) { prefs.includeLongRun = false }
        if keptRuns.contains(where: { $0.runKind == .quality }) { prefs.includeQualityRun = false }
        prefs.easyRuns = max(0, prefs.easyRuns - keptRuns.filter { $0.runKind == .easy }.count)
        for index in 0..<7 {
            guard let day = calendar.date(byAdding: .day, value: index, to: start) else { continue }
            if day < today { prefs.unavailableDays.insert(index) }
            // A day with a kept hard session is full.
            if kept.contains(where: { calendar.isDate($0.date, inSameDayAs: day) && ($0.modality == .strength || $0.runKind?.isHard == true) }) {
                prefs.unavailableDays.insert(index)
            }
        }

        // 3. Generate strength content.
        let history = history(in: context)
        let snapshot = LoadAnalysis.snapshot(entries: loadEntries(in: context), planningOn: today, calendar: calendar)
        let readiness = Readiness.from(snapshot)
        let lastHalf = lastCompletedStrength(in: context)?.half
        var half: BodyHalf = lastHalf == .upper ? .lower : .upper
        if let lastThisWeek = keptStrength.sorted(by: { $0.date < $1.date }).last?.half {
            half = lastThisWeek == .upper ? .lower : .upper
        }
        var upperFocus = profile.nextUpperFocus
        var lowerFocus = profile.nextLowerFocus
        var recentUpper = Set(lastCompletedStrength(half: .upper, in: context)?.exercises.map(\.exerciseID) ?? [])
        var recentLower = Set(lastCompletedStrength(half: .lower, in: context)?.exercises.map(\.exerciseID) ?? [])
        let settings = exerciseSettings(in: context)
        var generated: [GeneratedStrengthSession] = []
        for index in 0..<prefs.strengthSessions {
            let focus = half == .upper ? upperFocus : lowerFocus
            let session = WorkoutGenerator.generate(StrengthSessionRequest(
                half: half,
                focus: focus,
                availableEquipment: profile.equipment,
                recentExerciseIDs: half == .upper ? recentUpper : recentLower,
                history: history,
                readiness: readiness.loadMultiplier,
                setReduction: readiness.setReduction,
                variationSeed: Int(start.timeIntervalSince1970 / 86_400) + index,
                bodyweightKg: profile.bodyweightKg,
                alwaysIncluded: profile.alwaysIncluded(for: half),
                settings: settings
            ))
            generated.append(session)
            let ids = Set(session.prescriptions.map(\.exercise.id))
            if half == .upper { upperFocus = focus.next; recentUpper = ids } else { lowerFocus = focus.next; recentLower = ids }
            half = half == .upper ? .lower : .upper
        }

        // 4. Place everything.
        let input = WeekPlanner.Input(
            preferences: prefs,
            strength: generated.map(StrengthSlot.init),
            forecasts: forecasts(in: context),
            load: snapshot,
            calendar: calendar
        )
        let plan = await Task.detached(priority: .userInitiated) { WeekPlanner.plan(input) }.value
        lastPlan = plan

        // 5. Persist.
        for day in plan.days {
            for (order, planned) in day.sessions.enumerated() {
                let date = calendar.date(byAdding: .hour, value: 6 + order, to: day.date) ?? day.date
                let session = TrainingSession(date: date, modality: planned.modality, plannedMinutes: planned.plannedMinutes, weekStart: start)
                switch planned.kind {
                case .strength(let index, let half, let focus):
                    session.half = half
                    session.focus = focus
                    let content = generated[index]
                    session.exercises = content.prescriptions.enumerated().map { PlannedExercise(prescription: $1, order: $0) }
                case .run(let kind):
                    session.runKind = kind
                    if kind == .quality { session.qualityWorkout = qualityWorkout(weekStart: start, goal: profile.runGoal) }
                case .yoga:
                    break
                }
                context.insert(session)
            }
        }
        do { try context.save() } catch { phase = .failed(error.localizedDescription) }
        applyRecovery(in: context)
    }

    func sessions(weekStart: Date, in context: ModelContext) -> [TrainingSession] {
        let end = calendar.date(byAdding: .day, value: 7, to: weekStart) ?? weekStart
        let descriptor = FetchDescriptor<TrainingSession>(predicate: #Predicate { $0.date >= weekStart && $0.date < end }, sortBy: [SortDescriptor(\.date)])
        return (try? context.fetch(descriptor)) ?? []
    }

    private func lastCompletedStrength(half: BodyHalf? = nil, in context: ModelContext) -> TrainingSession? {
        let completed = SessionStatus.completed.rawValue
        let strength = Modality.strength.rawValue
        var descriptor = FetchDescriptor<TrainingSession>(predicate: #Predicate { $0.statusRaw == completed && $0.modalityRaw == strength }, sortBy: [SortDescriptor(\.completedAt, order: .reverse)])
        if let half {
            let raw = half.rawValue
            descriptor.predicate = #Predicate { $0.statusRaw == completed && $0.modalityRaw == strength && $0.halfRaw == raw }
        }
        descriptor.fetchLimit = 1
        return try? context.fetch(descriptor).first
    }

    // MARK: Logging

    /// Marks a session done. Strength sessions take the effort rated on finishing (or from a
    /// watch workout), else derive it from the logged RIR, and advance the focus rotation so the
    /// next plan picks up where this one left off. Minutes already taken from an Apple Health
    /// workout are kept.
    func complete(_ session: TrainingSession, at date: Date = .now, minutes: Double? = nil, rpe: Double? = nil, distanceKm: Double? = nil, in context: ModelContext) {
        session.status = .completed
        session.completedAt = date
        session.actualMinutes = minutes ?? session.actualMinutes ?? session.plannedMinutes
        if let rpe { session.rpe = rpe }
        if let distanceKm { session.distanceKm = distanceKm }
        if session.modality == .strength {
            session.rpe = rpe ?? suggestedEffort(for: session)
            let profile = profile(in: context)
            if let focus = session.focus {
                if focus.half == .upper { profile.nextUpperFocus = focus.next } else { profile.nextLowerFocus = focus.next }
            }
        }
        try? context.save()
        onTrainingChange()
    }

    /// Where the effort question starts for a strength session: the RPE its reps in reserve imply.
    func suggestedEffort(for session: TrainingSession) -> Double {
        TrainingLoad.strengthSessionRPE(meanRIR: session.loggedMeanRIR ?? session.meanTargetRIR)
    }

    func skip(_ session: TrainingSession, in context: ModelContext) {
        session.status = .skipped
        try? context.save()
    }

    func deleteAllSessions(in context: ModelContext) {
        try? context.delete(model: TrainingSession.self)
        try? context.save()
        lastPlan = nil
    }

    func reopen(_ session: TrainingSession, in context: ModelContext) {
        session.status = .planned
        session.completedAt = nil
        session.actualMinutes = nil
        try? context.save()
    }

    /// Makes a planned session anything the athlete would rather do that day, whatever it was and
    /// however many of that kind the week already holds. Only allowed before anything is logged, so
    /// history stays truthful.
    func change(_ session: TrainingSession, to choice: SessionChoice, in context: ModelContext) {
        guard session.status == .planned, session.loggedSetCount == 0 else { return }
        if session.modality != choice.modality {
            for exercise in session.exercises { context.delete(exercise) }
            session.become(choice.modality)
        }
        fill(session, with: choice, in: context)
        try? context.save()
    }

    /// Puts a session on a day the plan left free.
    func add(_ choice: SessionChoice, on day: Date, in context: ModelContext) {
        let start = calendar.startOfDay(for: day)
        // 6 am, the hour the planner gives a day's first session.
        let session = TrainingSession(date: calendar.date(byAdding: .hour, value: 6, to: start) ?? start, modality: choice.modality,
                                      plannedMinutes: 0, weekStart: weekStart(containing: start))
        context.insert(session)
        fill(session, with: choice, in: context)
        try? context.save()
    }

    /// Plans a session of the choice's modality as that choice, at its default length.
    func fill(_ session: TrainingSession, with choice: SessionChoice, in context: ModelContext) {
        switch choice {
        case .lift(let focus):
            generateLift(session, focus: focus, in: context)
        case .run(let kind):
            session.runKind = kind
            session.qualityWorkout = kind == .quality ? qualityWorkout(weekStart: session.weekStart, goal: profile(in: context).runGoal) : nil
            session.plannedMinutes = kind.defaultMinutes
        case .yoga:
            session.plannedMinutes = profile(in: context).yogaMinutes
        }
    }

    /// Builds a strength session's movements for a focus, at the loads its day's readiness calls for.
    private func generateLift(_ session: TrainingSession, focus: FocusArea, in context: ModelContext) {
        let half = focus.half
        let profile = profile(in: context)
        let readiness = readiness(on: session.date, entries: loadEntries(in: context))
        let recent = Set(lastCompletedStrength(half: half, in: context)?.exercises.map(\.exerciseID) ?? [])
        let generated = WorkoutGenerator.generate(StrengthSessionRequest(
            half: half,
            focus: focus,
            availableEquipment: profile.equipment,
            recentExerciseIDs: recent,
            history: history(in: context),
            readiness: readiness.loadMultiplier,
            readinessReason: readiness.cutReason,
            setReduction: readiness.setReduction,
            variationSeed: Int(session.date.timeIntervalSince1970 / 86_400),
            bodyweightKg: profile.bodyweightKg,
            alwaysIncluded: profile.alwaysIncluded(for: half),
            settings: exerciseSettings(in: context)
        ))
        for exercise in session.exercises { context.delete(exercise) }
        session.exercises = generated.prescriptions.enumerated().map { PlannedExercise(prescription: $1, order: $0) }
        session.half = half
        session.focus = focus
        session.recoveryFactor = readiness.recovery?.loadMultiplier ?? 1
        session.plannedMinutes = generated.estimatedMinutes.rounded()
    }

    /// Sets the movements added to every session of a half, and brings upcoming sessions that
    /// have nothing logged into line: new ones are added where missing, dropped ones are removed.
    /// Adding one that was never to be suggested takes that back.
    func setAlwaysIncluded(_ ids: [String], for half: BodyHalf, in context: ModelContext) {
        let profile = profile(in: context)
        let previous = profile.alwaysIncluded(for: half)
        if half == .upper { profile.alwaysIncludedUpper = ids } else { profile.alwaysIncludedLower = ids }
        for id in ids {
            guard let preference = preference(for: id, in: context), preference.settings.suggestion == .never else { continue }
            preference.settings.suggestion = .normal
            if preference.isEmpty { context.delete(preference) }
        }
        let settings = exerciseSettings(in: context)
        let added = ids.filter { !previous.contains($0) }.compactMap { id in
            ExerciseLibrary.exercise(id: id)?.configured(with: settings[id])
        }
        let removed = Set(previous).subtracting(ids)

        let today = calendar.startOfDay(for: .now)
        let strength = Modality.strength.rawValue
        let planned = SessionStatus.planned.rawValue
        let halfRaw = half.rawValue
        let descriptor = FetchDescriptor<TrainingSession>(predicate: #Predicate {
            $0.modalityRaw == strength && $0.statusRaw == planned && $0.halfRaw == halfRaw && $0.date >= today
        })
        let upcoming = ((try? context.fetch(descriptor)) ?? []).filter { $0.loggedSetCount == 0 }
        let history = history(in: context)
        let entries = loadEntries(in: context)
        for session in upcoming {
            guard let focus = session.focus else { continue }
            let dropped = session.exercises.filter { removed.contains($0.exerciseID) }
            session.exercises.removeAll { removed.contains($0.exerciseID) }
            for exercise in dropped { context.delete(exercise) }

            let readiness = readiness(on: session.date, entries: entries)
            let request = StrengthSessionRequest(
                half: half,
                focus: focus,
                history: history,
                readiness: readiness.loadMultiplier,
                readinessReason: readiness.cutReason,
                setReduction: readiness.setReduction,
                bodyweightKg: profile.bodyweightKg
            )
            var ordered = session.orderedExercises
            for exercise in added where !ordered.contains(where: { $0.exerciseID == exercise.id }) {
                let index = WorkoutGenerator.insertionIndex(for: exercise.role, in: ordered.map { $0.exercise?.role ?? .isolation })
                let new = PlannedExercise(prescription: WorkoutGenerator.prescription(adding: exercise, for: request), order: index)
                session.exercises.append(new)
                ordered.insert(new, at: index)
            }
            for (order, exercise) in ordered.enumerated() { exercise.order = order }
            refreshMinutes(session, in: context)
        }
        try? context.save()
    }

    /// Exchanges the days of two planned sessions. Everything else about them stays.
    func swapDays(_ a: TrainingSession, _ b: TrainingSession, in context: ModelContext) {
        guard a.status == .planned, b.status == .planned, a != b else { return }
        let dateA = a.date
        a.date = b.date
        b.date = dateA
        try? context.save()
    }

    /// Moves a planned session to another day, keeping its time of day. Nothing logged yet, so its history stays put.
    func move(_ session: TrainingSession, to day: Date, in context: ModelContext) {
        guard session.status == .planned, session.loggedSetCount == 0 else { return }
        let time = calendar.dateComponents([.hour, .minute], from: session.date)
        let start = calendar.startOfDay(for: day)
        session.date = calendar.date(byAdding: time, to: start) ?? start
        session.weekStart = weekStart(containing: start)
        try? context.save()
        applyRecovery(in: context)
    }

    /// Planned sessions elsewhere in the week that could move to `day`. A missed one earlier in
    /// the week counts, so it can be made up; one with sets logged is under way and stays.
    func moveCandidates(to day: Date, in context: ModelContext) -> [TrainingSession] {
        sessions(weekStart: weekStart(containing: day), in: context).filter {
            $0.status == .planned && $0.loggedSetCount == 0 && !calendar.isDate($0.date, inSameDayAs: day)
        }
    }

    /// Days from today on in the session's week with nothing planned or done, for moving it to.
    func restDays(forMoving session: TrainingSession, in context: ModelContext) -> [Date] {
        let week = sessions(weekStart: session.weekStart, in: context).filter { $0.status != .skipped }
        let today = calendar.startOfDay(for: .now)
        return (0..<7).compactMap { calendar.date(byAdding: .day, value: $0, to: session.weekStart) }.filter { day in
            day >= today && !calendar.isDate(day, inSameDayAs: session.date) && !week.contains { calendar.isDate($0.date, inSameDayAs: day) }
        }
    }

    /// Other planned sessions in the same week, for swapping.
    func swapCandidates(for session: TrainingSession, in context: ModelContext) -> [TrainingSession] {
        sessions(weekStart: session.weekStart, in: context).filter { $0 != session && $0.status == .planned && !calendar.isDate($0.date, inSameDayAs: session.date) }
    }

    /// Every movement that could replace this one, best fit for the slot and the session's focus first.
    func swapOptions(for exercise: PlannedExercise, in context: ModelContext) -> [SwapOption] {
        guard let current = exercise.exercise, let session = exercise.session else { return [] }
        let familiarity = history(in: context).reduce(into: [String: Int]()) { counts, entry in
            if !entry.workingSets.isEmpty { counts[entry.exerciseID, default: 0] += 1 }
        }
        return SwapRanking.options(
            replacing: current,
            focus: session.focus,
            excluding: Set(session.exercises.map(\.exerciseID)),
            equipment: profile(in: context).equipment,
            familiarity: familiarity,
            settings: exerciseSettings(in: context)
        )
    }

    /// The sets and reps a replacement finds in this slot: the planner's when the movement there now
    /// has its own, since those are that movement's, else whatever the slot is set to today.
    func slotScheme(of exercise: PlannedExercise, in context: ModelContext) -> SetScheme {
        let hasOwn = movement(for: exercise, in: context)?.settings.scheme != nil
        return hasOwn ? exercise.plannerScheme ?? exercise.scheme : exercise.scheme
    }

    /// What the replacement would be prescribed at in a slot, from its own sets and reps if it has
    /// them, its own history and the session's readiness.
    func prescription(for replacement: Exercise, slot: SetScheme, history: [ExerciseHistoryEntry], readiness: Readiness?, bodyweightKg: Double) -> (scheme: SetScheme, load: ProgressionResult) {
        let scheme = replacement.settings.scheme?.reduced(by: readiness?.setReduction ?? 0, for: replacement.role) ?? slot
        let load = Progression.nextLoad(for: replacement, history: history, repRange: scheme.reps, targetRIR: scheme.rir,
                                        readiness: readiness?.loadMultiplier ?? 1, readinessReason: readiness?.cutReason, bodyweightKg: bodyweightKg)
        return (scheme, load)
    }

    /// Readiness for the session a movement belongs to.
    func readiness(for exercise: PlannedExercise, in context: ModelContext) -> Readiness? {
        exercise.session.map { readiness(on: $0.date, entries: loadEntries(in: context)) }
    }

    /// Puts `replacement` in this slot, keeping the scheme unless it has its own, and prescribing its
    /// load from its own history.
    func swap(_ exercise: PlannedExercise, to replacement: Exercise, in context: ModelContext) {
        replace(exercise, with: replacement, in: context)
        refreshMinutes(exercise.session, in: context)
        try? context.save()
    }

    /// The swap itself, for a caller with more to change before it saves.
    func replace(_ exercise: PlannedExercise, with replacement: Exercise, in context: ModelContext) {
        let replacement = replacement.configured(with: preference(for: replacement.id, in: context)?.settings)
        let slot = slotScheme(of: exercise, in: context)
        let result = prescription(for: replacement, slot: slot, history: history(in: context), readiness: readiness(for: exercise, in: context), bodyweightKg: profile(in: context).bodyweightKg)
        if exercise.plannerScheme == nil { exercise.plannerScheme = slot }
        exercise.exerciseID = replacement.id
        exercise.scheme = result.scheme
        exercise.prescribedWeightKg = result.load.weightKg
        exercise.rationale = result.load.rationale
        exercise.isDeload = result.load.decision == .deload
        exercise.isWeightFixed = false
        exercise.warmUpsDone = 0
        for set in exercise.sets { context.delete(set) }
        exercise.sets = []
    }

    // MARK: Set plan

    /// Ticks warm-ups off up to `count`, or back to it when undoing one.
    func setWarmUpsDone(_ count: Int, for exercise: PlannedExercise, in context: ModelContext) {
        exercise.warmUpsDone = min(max(0, count), exercise.warmUps(for: movement(for: exercise, in: context)).count)
        try? context.save()
    }

    /// Logs the set at `index`, keeping any planned record so the row does not move.
    func logSet(_ exercise: PlannedExercise, at index: Int, weightKg: Double, reps: Int, rir: Int?, in context: ModelContext) {
        let set = exercise.record(at: index) ?? {
            let new = SetRecord(index: index, weightKg: weightKg, reps: reps)
            new.exercise = exercise
            exercise.sets.append(new)
            return new
        }()
        set.weightKg = weightKg
        set.reps = reps
        set.rir = rir
        set.completedAt = .now
        try? context.save()
    }

    /// Puts a logged set back in the plan at the values it was logged at.
    func unlogSet(_ set: SetRecord, in context: ModelContext) {
        set.completedAt = nil
        set.rir = nil
        try? context.save()
    }

    /// Changes what an upcoming set is planned at.
    func planSet(_ exercise: PlannedExercise, at index: Int, weightKg: Double, reps: Int, in context: ModelContext) {
        if let set = exercise.record(at: index) {
            set.weightKg = weightKg
            set.reps = reps
        } else {
            let set = SetRecord(index: index, weightKg: weightKg, reps: reps)
            set.exercise = exercise
            exercise.sets.append(set)
        }
        try? context.save()
    }

    /// Adds a set at the end, planned like the one before it.
    func addSet(to exercise: PlannedExercise, in context: ModelContext) {
        guard exercise.targetSets < 10 else { return }
        let last = exercise.target(at: exercise.targetSets - 1)
        exercise.targetSets += 1
        refreshMinutes(exercise.session, in: context)
        planSet(exercise, at: exercise.targetSets - 1, weightKg: last.weightKg, reps: last.reps, in: context)
    }

    /// Removes the last set, as long as it has not been logged and one set remains.
    func removeLastSet(from exercise: PlannedExercise, in context: ModelContext) {
        let last = exercise.targetSets - 1
        guard last > 0, exercise.record(at: last)?.completedAt == nil else { return }
        if let planned = exercise.record(at: last) { context.delete(planned) }
        exercise.targetSets = last
        refreshMinutes(exercise.session, in: context)
        try? context.save()
    }

    /// Switches a movement to a different scheme for this session and works the weight out from
    /// the athlete's estimated max at the new rep range. Only before anything is logged.
    func apply(_ preset: SchemePreset, to exercise: PlannedExercise, in context: ModelContext) {
        guard exercise.completedSets.isEmpty, let movement = movement(for: exercise, in: context) else { return }
        exercise.targetSets = preset.sets
        exercise.repLower = preset.reps.lowerBound
        exercise.repUpper = preset.reps.upperBound
        exercise.isWeightFixed = false
        for set in exercise.sets { context.delete(set) }
        exercise.sets = []
        refreshMinutes(exercise.session, in: context)
        let history = history(in: context)
        let bodyweight = profile(in: context).bodyweightKg
        if let load = Progression.load(for: movement, history: history, reps: preset.reps.lowerBound, rir: exercise.targetRIR, bodyweightKg: bodyweight) {
            exercise.prescribedWeightKg = load.weightKg
            exercise.isDeload = load.isDeload
            exercise.rationale = load.isDeload
                ? "\(preset.name) today: \(preset.sets) × \(preset.reps.lowerBound) to \(preset.reps.upperBound). Still a deload week, so \(Format.weight(load.weightKg)) is 10% under where you stalled."
                : "\(preset.name) today: \(preset.sets) × \(preset.reps.lowerBound) to \(preset.reps.upperBound). \(Format.weight(load.weightKg)) is \(preset.reps.lowerBound) reps at \(exercise.targetRIR) in reserve from your estimated max."
        } else {
            exercise.rationale = "\(preset.name) today: \(preset.sets) × \(preset.reps.lowerBound) to \(preset.reps.upperBound). No history on this movement yet, so work up to a weight where \(preset.reps.lowerBound) reps leaves \(exercise.targetRIR) in reserve."
        }
        try? context.save()
    }

    /// Re-estimates a strength session's length after its sets or reps change, on the same model
    /// the generator uses, so the duration and the planned load stay honest.
    func refreshMinutes(_ session: TrainingSession?, in context: ModelContext) {
        guard let session, session.modality == .strength else { return }
        let settings = exerciseSettings(in: context)
        let work = session.exercises.compactMap { planned in
            planned.exercise.map {
                ExercisePrescription(exercise: $0.configured(with: settings[$0.id]), sets: planned.targetSets, repRange: planned.repRange, targetRIR: planned.targetRIR,
                                     weightKg: planned.prescribedWeightKg, isFocus: planned.isFocus, rationale: planned.rationale).estimatedMinutes
            }
        }
        session.plannedMinutes = (8 + work.reduce(0, +)).rounded() // 8 minutes of warm-up, as the generator assumes
    }

    // MARK: Runs

    /// Every finished run with a distance, as pacing reads it.
    private func runEfforts(in context: ModelContext) -> [RunEffort] {
        let running = Modality.running.rawValue
        let completed = SessionStatus.completed.rawValue
        let runs = (try? context.fetch(FetchDescriptor<TrainingSession>(predicate: #Predicate { $0.modalityRaw == running && $0.statusRaw == completed }))) ?? []
        return runs.compactMap(\.runEffort)
    }

    /// Pace and heart-rate targets for a run, from the eight weeks of runs before it and the
    /// athlete's heart-rate figures. A quality run's structure is sized to its planned minutes.
    /// Computed per call; the history is a few dozen rows.
    func runTarget(for session: TrainingSession, in context: ModelContext) -> RunTarget {
        let vdot = RunPacing.fitness(from: runEfforts(in: context), asOf: session.date)
        return RunPacing.target(for: session.runKind ?? .easy, vdot: vdot, zones: profile(in: context).heartRateZones,
                                workout: session.qualityWorkout ?? .threshold, plannedMinutes: session.plannedMinutes)
    }

    /// The quality run a week would get at `minutes`, shaped at today's paces: what changing a run
    /// to a quality run, or adding one, would make it.
    func qualityPreview(weekStart: Date, minutes: Double, in context: ModelContext) -> QualityStructure {
        let workout = qualityWorkout(weekStart: weekStart, goal: profile(in: context).runGoal)
        let vdot = RunPacing.fitness(from: runEfforts(in: context))
        return RunPacing.target(for: .quality, vdot: vdot, zones: nil, workout: workout, plannedMinutes: minutes).structure
            ?? QualityStructure.fitting(workout, plannedMinutes: minutes, pace: nil)
    }

    /// Predicted race times, fitness over the last half year and, with a goal, how far off it is.
    func raceOutlook(in context: ModelContext, asOf date: Date = .now) -> RaceOutlook {
        let profile = profile(in: context)
        return RaceOutlook.evaluate(runs: runEfforts(in: context), goal: profile.runGoal, goalStartVDOT: profile.raceGoalStartVDOT, asOf: date)
    }

    /// The quality workout for a week: the rotation when training for a race, threshold otherwise.
    func qualityWorkout(weekStart: Date, goal: RunGoal?) -> QualityWorkout {
        goal == nil ? .threshold : QualityWorkout.rotation(weekStart: weekStart, calendar: calendar)
    }

    /// Sets or clears the race goal. A goal turns the quality run on, and quality runs still to come
    /// take the workout the goal gives their week; finished ones keep what they were. Progress is
    /// measured from fitness today, unless only the time changed.
    func setRunGoal(_ goal: RunGoal?, in context: ModelContext) {
        let profile = profile(in: context)
        if goal?.distance != profile.runGoal?.distance || profile.raceGoalStartVDOT == nil {
            profile.raceGoalStartVDOT = goal == nil ? nil : RunPacing.fitness(from: runEfforts(in: context))
        }
        profile.runGoal = goal
        if goal != nil { profile.includeQualityRun = true }
        let running = Modality.running.rawValue
        let planned = SessionStatus.planned.rawValue
        let quality = RunKind.quality.rawValue
        let upcoming = (try? context.fetch(FetchDescriptor<TrainingSession>(predicate: #Predicate {
            $0.modalityRaw == running && $0.statusRaw == planned && $0.runKindRaw == quality
        }))) ?? []
        let today = calendar.startOfDay(for: .now)
        for session in upcoming where session.date >= today {
            session.qualityWorkout = qualityWorkout(weekStart: session.weekStart, goal: goal)
        }
        try? context.save()
    }
}
