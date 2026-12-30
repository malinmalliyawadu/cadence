import Foundation
import SwiftData
import TrainingEngine

/// How far back an export's sessions go.
enum ExportRange: String, CaseIterable, Hashable {
    case fourWeeks, twelveWeeks, everything

    var title: String {
        switch self {
        case .fourWeeks: "4 weeks"
        case .twelveWeeks: "12 weeks"
        case .everything: "Everything"
        }
    }

    /// The start of the first day covered, or nil for everything.
    func start(from now: Date, calendar: Calendar) -> Date? {
        let weeks: Int
        switch self {
        case .fourWeeks: weeks = 4
        case .twelveWeeks: weeks = 12
        case .everything: return nil
        }
        return calendar.date(byAdding: .day, value: -7 * weeks, to: calendar.startOfDay(for: now))
    }
}

/// Writes the athlete's training to a JSON file for the share sheet. Nothing leaves the phone
/// from here: the file sits in the app's own temporary folder until the athlete shares it.
@MainActor
enum TrainingExportService {
    /// A file ready to share, and what is in it.
    struct File: Sendable, Equatable {
        let url: URL
        let strengthSessions: Int
        let runs: Int
        let yogaClasses: Int
        let bodyweightReadings: Int
        let bytes: Int
        /// Health was asked for bodyweight history and could not give it.
        let bodyweightFailed: Bool

        var sessions: Int { strengthSessions + runs + yogaClasses }
    }

    static func file(for range: ExportRange, in context: ModelContext, coordinator: PlanCoordinator, health: HealthKitService) async throws -> File {
        let now = Date.now
        let calendar = coordinator.calendar
        let since = range.start(from: now, calendar: calendar)
        let profile = coordinator.profile(in: context)
        let bodyweightKg = profile.bodyweightKg
        var readings: [BodyweightReading] = []
        var bodyweightFailed = false
        if health.isEnabled {
            do { readings = try await health.bodyMassHistory(since: since) } catch { bodyweightFailed = true }
        }
        // One entered by hand is not in Health. The 75 kg the app starts with was never weighed, so it is left out.
        if profile.bodyweightFromHealthAt == nil, let entered = profile.bodyweightEnteredAt, since.map({ entered >= $0 }) ?? true {
            readings.append(BodyweightReading(date: entered, kilograms: bodyweightKg))
        }

        // Save first, so a session finished a moment ago is in the file.
        try context.save()
        let container = context.container
        return try await Task.detached { [readings, bodyweightFailed] in
            let sessions = try await HistoryReader(modelContainer: container).exportSessions()
            let export = TrainingExport(sessions: sessions, bodyweight: readings, bodyweightKg: bodyweightKg, since: since, now: now, calendar: calendar)
            let data = try export.json()
            func count(_ modality: Modality) -> Int { export.sessions.count { $0.type == modality.rawValue } }
            return File(url: try write(data, range: range, day: export.to), strengthSessions: count(.strength), runs: count(.running), yogaClasses: count(.yoga),
                        bodyweightReadings: export.bodyweight.count, bytes: data.count, bodyweightFailed: bodyweightFailed)
        }.value
    }

    /// Replaces the range's last export, so copies of the athlete's training do not pile up. Each range
    /// has its own folder, so one still being made when another is picked never lands on top of it.
    nonisolated private static func write(_ data: Data, range: ExportRange, day: String) throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appending(path: "TrainingExport/\(range.rawValue)", directoryHint: .isDirectory)
        try? FileManager.default.removeItem(at: folder)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appending(path: "cadence-training-\(day).json")
        try data.write(to: url, options: .atomic)
        return url
    }
}

extension HistoryReader {
    /// Every finished session of any modality, as the export writes it.
    func exportSessions() throws -> [ExportSession] {
        let completed = SessionStatus.completed.rawValue
        var descriptor = FetchDescriptor<TrainingSession>(predicate: #Predicate { $0.statusRaw == completed })
        descriptor.relationshipKeyPathsForPrefetching = [\.exercises]
        return try modelContext.fetch(descriptor).map { session in
            ExportSession(
                id: session.id,
                date: session.completedAt ?? session.date,
                modality: session.modality,
                title: session.title,
                focus: session.focus,
                minutes: session.actualMinutes ?? session.plannedMinutes,
                effort: session.rpe,
                notes: session.notes,
                distanceKm: session.distanceKm,
                averageHeartRate: session.averageHeartRate,
                activeKilocalories: session.activeKilocalories,
                isImported: session.importKey != nil,
                lifts: session.orderedExercises.compactMap(\.historyEntry)
            )
        }
    }
}
