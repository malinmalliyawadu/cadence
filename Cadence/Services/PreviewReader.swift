import Foundation
import SwiftData
import TrainingEngine

extension PlanState {
    /// What planning goes by, as the store has it. Reads only, so it can run on any context.
    init(_ profile: AthleteProfile, weekStart: Date, in context: ModelContext) throws {
        let completed = SessionStatus.completed.rawValue
        var descriptor = FetchDescriptor<TrainingSession>(predicate: #Predicate { $0.statusRaw == completed })
        descriptor.relationshipKeyPathsForPrefetching = [\.exercises]
        let finished = try context.fetch(descriptor)
        let lifts = finished.filter { $0.modality == .strength }
        func last(_ half: BodyHalf? = nil) -> TrainingSession? {
            lifts.filter { half == nil || $0.half == half }.max { $0.completedAt ?? .distantPast < $1.completedAt ?? .distantPast }
        }
        let preferences = try context.fetch(FetchDescriptor<ExercisePreference>())
        self.init(
            preferences: profile.plannerPreferences(weekStart: weekStart),
            equipment: profile.equipment,
            bodyweightKg: profile.bodyweightKg,
            alwaysUpper: profile.alwaysIncludedUpper,
            alwaysLower: profile.alwaysIncludedLower,
            settings: Dictionary(preferences.map { ($0.exerciseID, $0.settings) }, uniquingKeysWith: { first, _ in first }),
            hasRaceGoal: profile.runGoal != nil,
            lastHalf: last()?.half,
            upperFocus: profile.nextUpperFocus,
            lowerFocus: profile.nextLowerFocus,
            recentUpper: Set(last(.upper)?.exercises.map(\.exerciseID) ?? []),
            recentLower: Set(last(.lower)?.exercises.map(\.exerciseID) ?? []),
            history: finished.flatMap { $0.exercises.compactMap(\.historyEntry) },
            load: finished.compactMap(\.loadEntry),
            runs: finished.compactMap(\.runEffort),
            forecasts: try context.fetch(FetchDescriptor<ForecastDay>(sortBy: [SortDescriptor(\.date)])).map(\.forecast)
        )
    }
}

/// What a preview was made from, so it is made again only when that changes.
struct PreviewInputs: Hashable, Sendable {
    let state: PlanState
    let saved: [SchedulePreview.Saved]
    let thisWeek: Date
    let today: Date
}

extension HistoryReader {
    /// What the days that are not planned yet would hold, read and worked out on this reader's own context, which is
    /// never saved. Nil when nothing it goes by has changed since `current`, or there is no athlete yet.
    func preview(thisWeek: Date, now: Date, calendar: Calendar, unless current: PreviewInputs?) throws -> (inputs: PreviewInputs, preview: SchedulePreview)? {
        guard let profile = try modelContext.fetch(FetchDescriptor<AthleteProfile>()).first else { return nil }
        let today = calendar.startOfDay(for: now)
        let sessions = try modelContext.fetch(FetchDescriptor<TrainingSession>(predicate: #Predicate { $0.date >= thisWeek }, sortBy: [SortDescriptor(\.date)]))
        let saved = sessions.map { session in
            SchedulePreview.Saved(date: session.date, weekStart: session.weekStart, modality: session.modality, half: session.half, focus: session.focus,
                                  exerciseIDs: Set(session.exercises.map(\.exerciseID)), load: session.load, isStillToCome: session.status == .planned && session.date >= today)
        }
        let inputs = PreviewInputs(state: try PlanState(profile, weekStart: thisWeek, in: modelContext), saved: saved, thisWeek: thisWeek, today: today)
        guard inputs != current else { return nil }
        return (inputs, SchedulePreview.make(from: inputs.state, saved: saved, thisWeek: thisWeek, now: now, calendar: calendar))
    }
}
