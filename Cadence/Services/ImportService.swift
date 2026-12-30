import Foundation
import SwiftData
import TrainingEngine

/// Turns a parsed workout export into completed sessions in the store. Reached from Settings,
/// the empty week, and the DEBUG `-importCSV <path>` launch argument.
@MainActor
enum ImportService {
    struct Summary: Sendable, Equatable {
        var strengthSessions = 0
        var runs = 0
        var skippedExisting = 0
        var unmapped: [String: Int] = [:]
        var skippedActivities: [String: Int] = [:]

        var message: String {
            var lines: [String] = []
            if strengthSessions + runs > 0 {
                lines.append("\(count(strengthSessions, "strength session")) and \(count(runs, "run")) imported.")
            } else {
                lines.append(skippedExisting > 0 ? "Nothing new to import." : "No lifts or runs in this file.")
            }
            if skippedExisting > 0 { lines.append("\(skippedExisting) already in Cadence, left alone.") }
            if !unmapped.isEmpty {
                let names = unmapped.sorted { $0.value > $1.value }.prefix(5).map { "\($0.key) (\($0.value))" }
                lines.append("Not recognised: \(names.joined(separator: ", ")).")
            }
            if !skippedActivities.isEmpty {
                lines.append("Skipped \(skippedActivities.keys.sorted().joined(separator: ", ").lowercased()).")
            }
            return lines.joined(separator: " ")
        }

        private func count(_ value: Int, _ noun: String) -> String {
            "\(value) \(noun)\(value == 1 ? "" : "s")"
        }
    }

    /// Reps in reserve is not in the export. Two is the working-set norm and keeps the first
    /// Cadence session from over- or under-shooting.
    static let assumedRIR = 2

    /// Reads and parses off the main thread, then applies the result to the store.
    static func importExport(at url: URL, replacingExisting: Bool, in context: ModelContext, coordinator: PlanCoordinator) async throws -> Summary {
        let calendar = coordinator.calendar
        let parsed = try await Task.detached {
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            let text = try String(contentsOf: url, encoding: .utf8)
            return try WorkoutExportParser.parse(text, calendar: calendar)
        }.value
        return apply(parsed, replacingExisting: replacingExisting, in: context, coordinator: coordinator)
    }

    /// Imports a file picked with `fileImporter` and replans the week. Returns the line to show.
    static func importPicked(_ result: Result<URL, any Error>, replacingExisting: Bool, in context: ModelContext, coordinator: PlanCoordinator) async -> String {
        do {
            let summary = try await importExport(at: result.get(), replacingExisting: replacingExisting, in: context, coordinator: coordinator)
            await coordinator.planWeek(in: context)
            return summary.message
        } catch {
            return "Could not import: \(error.localizedDescription)"
        }
    }

    /// Adds the export's sessions to the store. A day that already holds the work keeps it (a
    /// lift with logged sets, a completed run, say from Health), so importing on top of real use
    /// never duplicates. Anything else of that modality on the day, planned, skipped or marked
    /// done without sets (a watch-recorded lift), gives way to what the export shows was done,
    /// keeping its Health link so the next sync enriches the import rather than recreating it. `replacingExisting`
    /// wipes every session first, for reseeding a simulator after the parser changes.
    static func apply(_ parsed: WorkoutExportParser.Result, replacingExisting: Bool, in context: ModelContext, coordinator: PlanCoordinator) -> Summary {
        let calendar = coordinator.calendar
        // A session keeps its ID when the import brings the same day's back, so whatever was sent an
        // export before sees an edited session rather than a second one.
        var replacedIDs: [Modality: [Date: UUID]] = [:]
        if replacingExisting {
            for session in ((try? context.fetch(FetchDescriptor<TrainingSession>())) ?? []) where session.status == .completed {
                let day = calendar.startOfDay(for: session.date)
                if replacedIDs[session.modality]?[day] == nil { replacedIDs[session.modality, default: [:]][day] = session.id }
            }
            coordinator.deleteAllSessions(in: context)
        }
        /// A session to fill in from the import: the finished one it replaces, or a new one.
        func sessionToFill(replacing replaced: TrainingSession?, date: Date, modality: Modality, minutes: Double) -> TrainingSession {
            if let replaced {
                for exercise in replaced.exercises { context.delete(exercise) }
                replaced.become(modality)
                replaced.date = date
                replaced.plannedMinutes = minutes
                replaced.weekStart = coordinator.weekStart(containing: date)
                return replaced
            }
            let session = TrainingSession(date: date, modality: modality, plannedMinutes: minutes, weekStart: coordinator.weekStart(containing: date))
            if let id = replacedIDs[modality]?.removeValue(forKey: calendar.startOfDay(for: date)) { session.id = id }
            context.insert(session)
            return session
        }
        let existing = (try? context.fetch(FetchDescriptor<TrainingSession>())) ?? []
        let existingKeys = Set(existing.compactMap(\.importKey))
        var summary = Summary(unmapped: parsed.unmapped, skippedActivities: parsed.skippedActivities)
        let dayFormatter = DateFormatter()
        dayFormatter.calendar = calendar
        dayFormatter.dateFormat = "yyyy-MM-dd"

        /// Whether the day already holds the work. If not, clears the way for the import and hands
        /// over the Health workout linked to what it cleared (a watch-recorded lift has no sets), and
        /// the session itself if it was finished, for the import to fill in.
        func clearDay(_ modality: Modality, on date: Date) -> (alreadyLogged: Bool, healthWorkoutID: String?, replaced: TrainingSession?) {
            let sameDay = existing.filter { !$0.isDeleted && $0.modality == modality && calendar.isDate($0.date, inSameDayAs: date) }
            if sameDay.contains(where: { $0.status == .completed && (modality != .strength || $0.loggedSetCount > 0) }) { return (true, nil, nil) }
            let linked = sameDay.lazy.compactMap(\.healthWorkoutID).first
            let finished = sameDay.first { $0.status == .completed }
            for session in sameDay where session !== finished { context.delete(session) }
            return (false, linked, finished)
        }

        var equipment = Set<Equipment>()
        var lastImported: [BodyHalf: (date: Date, focus: FocusArea)] = [:]

        for imported in parsed.strength {
            let key = "csv:strength:\(dayFormatter.string(from: imported.date))"
            if existingKeys.contains(key) { summary.skippedExisting += 1; continue }
            let day = clearDay(.strength, on: imported.date)
            if day.alreadyLogged { summary.skippedExisting += 1; continue }
            let minutes = imported.estimatedMinutes.rounded()
            let session = sessionToFill(replacing: day.replaced, date: imported.date, modality: .strength, minutes: minutes)
            session.importKey = key
            session.healthWorkoutID = day.healthWorkoutID
            session.half = imported.half
            session.focus = imported.focus
            session.status = .completed
            session.completedAt = imported.date.addingTimeInterval(minutes * 60)
            session.actualMinutes = minutes
            for (order, exercise) in imported.exercises.enumerated() {
                let working = exercise.workingSets
                guard !working.isEmpty else { continue }
                let reps = working.map(\.reps)
                let planned = PlannedExercise(exerciseID: exercise.exerciseID, order: order, sets: working.count, repRange: (reps.min() ?? 8)...(reps.max() ?? 12), targetRIR: assumedRIR)
                planned.sets = working.enumerated().map { index, set in
                    // Unrated: progression assumes the last set landed on the target RIR.
                    let record = SetRecord(index: index, weightKg: set.weightKg, reps: set.reps)
                    record.completedAt = session.completedAt
                    return record
                }
                session.exercises.append(planned)
                if let catalogued = ExerciseLibrary.exercise(id: exercise.exerciseID) { equipment.insert(catalogued.equipment) }
            }
            session.rpe = TrainingLoad.strengthSessionRPE(meanRIR: Double(assumedRIR))
            if let focus = imported.focus, imported.date >= lastImported[imported.half]?.date ?? .distantPast {
                lastImported[imported.half] = (imported.date, focus)
            }
            summary.strengthSessions += 1
        }

        for run in parsed.runs {
            let key = "csv:run:\(dayFormatter.string(from: run.date))"
            if existingKeys.contains(key) { summary.skippedExisting += 1; continue }
            let day = clearDay(.running, on: run.date)
            if day.alreadyLogged { summary.skippedExisting += 1; continue }
            let minutes = (run.minutes).rounded()
            let session = sessionToFill(replacing: day.replaced, date: run.date, modality: .running, minutes: minutes)
            session.importKey = key
            session.healthWorkoutID = day.healthWorkoutID
            session.runKind = run.kind
            session.status = .completed
            session.completedAt = run.date.addingTimeInterval(run.seconds)
            session.actualMinutes = minutes
            session.distanceKm = (run.kilometres * 10).rounded() / 10
            session.rpe = run.kind.defaultRPE
            summary.runs += 1
        }

        let profile = coordinator.profile(in: context)
        if !equipment.isEmpty {
            equipment.insert(.bodyweight)
            profile.equipment = replacingExisting ? equipment : profile.equipment.union(equipment)
        }
        // Advance the focus rotation only where the import holds the latest session of that half.
        for (half, last) in lastImported {
            let later = existing.contains { !$0.isDeleted && $0.modality == .strength && $0.status == .completed && $0.half == half && $0.date > last.date }
            guard !later else { continue }
            switch half {
            case .upper: profile.nextUpperFocus = last.focus.next
            case .lower: profile.nextLowerFocus = last.focus.next
            }
        }
        try? context.save()
        coordinator.onTrainingChange()
        return summary
    }
}

extension WorkoutExportParser.ParseError: @retroactive LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .missingHeader: "The file is empty."
        case .missingColumns(let columns):
            "This is not a workout export. It has no \(columns.joined(separator: ", ")) \(columns.count == 1 ? "column" : "columns")."
        }
    }
}
