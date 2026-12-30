import Foundation

/// One finished session as the export reads it.
public struct ExportSession: Sendable, Hashable {
    /// The stored session's own ID, which never changes, so a reader can tell an edited session from a new one.
    public var id: UUID
    public var date: Date
    public var modality: Modality
    /// What the app calls it: "Upper body", "Long run", "Hot yoga".
    public var title: String
    public var focus: FocusArea?
    public var minutes: Double
    /// The athlete's 1 to 10 rating, or the estimate standing in for it.
    public var effort: Double?
    public var notes: String
    public var distanceKm: Double?
    public var averageHeartRate: Double?
    public var activeKilocalories: Double?
    /// From a CSV import, which records neither effort nor reps in reserve nor a target.
    public var isImported: Bool
    /// The movements lifted, in the order they were done.
    public var lifts: [ExerciseHistoryEntry]

    public init(id: UUID, date: Date, modality: Modality, title: String, focus: FocusArea? = nil, minutes: Double, effort: Double? = nil, notes: String = "",
                distanceKm: Double? = nil, averageHeartRate: Double? = nil, activeKilocalories: Double? = nil, isImported: Bool = false,
                lifts: [ExerciseHistoryEntry] = []) {
        self.id = id
        self.date = date
        self.modality = modality
        self.title = title
        self.focus = focus
        self.minutes = minutes
        self.effort = effort
        self.notes = notes
        self.distanceKm = distanceKm
        self.averageHeartRate = averageHeartRate
        self.activeKilocalories = activeKilocalories
        self.isImported = isImported
        self.lifts = lifts
    }
}

public struct BodyweightReading: Sendable, Hashable {
    public var date: Date
    public var kilograms: Double

    public init(date: Date, kilograms: Double) {
        self.date = date
        self.kilograms = kilograms
    }
}

/// The athlete's training as one JSON file, written to be read by someone (or something) that has
/// never seen Cadence: ISO dates, a unit in every measured key, movement names rather than IDs,
/// and notes on what the numbers mean. Absent keys mean not recorded.
public struct TrainingExport: Encodable, Sendable, Equatable {
    public struct Movement: Encodable, Sendable, Equatable {
        public let name: String
        public let muscle: String
        public let equipment: String
        public let weightMeans: String
        public let timesLogged: Int
        public let records: Records
    }

    /// All-time bests, whatever dates the sessions in the file cover.
    public struct Records: Encodable, Sendable, Equatable {
        public let bestEstimatedOneRepMax: Estimate
        public let heaviestSet: DatedSet
        /// The most reps at each weight, heaviest first, leaving out any weight that a heavier one matched for reps.
        public let bestRepsAtWeight: [DatedSet]
    }

    public struct Estimate: Encodable, Sendable, Equatable {
        public let date: String
        public let weightKg: Double
    }

    public struct DatedSet: Encodable, Sendable, Equatable {
        public let date: String
        public let weightKg: Double
        public let reps: Int
    }

    public struct Session: Encodable, Sendable, Equatable {
        /// The same in every export, however the session is edited.
        public let id: String
        public let date: String
        public let type: String
        public let title: String
        public let focus: String?
        public let durationMinutes: Int
        public let effortRpe: Double?
        public let notes: String?
        public let distanceKm: Double?
        public let paceSecondsPerKm: Int?
        public let averageHeartRateBpm: Int?
        public let activeEnergyKcal: Int?
        public let imported: Bool?
        public let exercises: [Lift]?
    }

    public struct Lift: Encodable, Sendable, Equatable {
        public let name: String
        public let targetReps: String?
        public let targetRir: Int?
        public let deload: Bool?
        public let sets: [LoggedSet]
    }

    public struct LoggedSet: Encodable, Sendable, Equatable {
        public let weightKg: Double
        public let reps: Int
        public let rir: Int?
    }

    public struct Bodyweight: Encodable, Sendable, Equatable {
        public let date: String
        public let weightKg: Double
    }

    public let source = "Cadence"
    public let exportedAt: String
    /// The first day covered, or `nil` for everything.
    public private(set) var from: String?
    public let to: String
    public let notes: [String]
    public let bodyweight: [Bodyweight]
    public let movements: [Movement]
    /// Oldest first.
    public private(set) var sessions: [Session]

    /// `sessions` is the whole history, since records are all-time; `since` narrows only the sessions
    /// and bodyweight readings written out. `bodyweightKg` is today's, which estimates for bodyweight
    /// movements are worked out at, as everywhere else in Cadence.
    public init(sessions history: [ExportSession], bodyweight readings: [BodyweightReading], bodyweightKg: Double, since: Date?, now: Date, calendar: Calendar) {
        let day = { (date: Date) in Self.day(date, in: calendar) }
        let ordered = history.sorted { $0.date < $1.date }

        exportedAt = now.formatted(Date.ISO8601FormatStyle(timeZone: calendar.timeZone).year().month().day().dateTimeSeparator(.standard).time(includingFractionalSeconds: false).timeZone(separator: .colon))
        from = since.map(day)
        to = day(now)
        notes = Self.notes(bodyweightKg: bodyweightKg)

        // The last reading of each day: a second weigh-in the same day adds length, not information.
        let shown = readings.filter { reading in since.map { reading.date >= $0 } ?? true }
        bodyweight = Dictionary(grouping: shown) { day($0.date) }
            .compactMap { date, readings in
                readings.max { $0.date < $1.date }.map { Bodyweight(date: date, weightKg: Self.rounded($0.kilograms, places: 1)) }
            }
            .sorted { $0.date < $1.date }

        movements = Dictionary(grouping: ordered.flatMap(\.lifts), by: \.exerciseID)
            .compactMap { id, entries in
                ExerciseLibrary.exercise(id: id).flatMap { Self.movement($0, entries: entries, bodyweightKg: bodyweightKg, day: day) }
            }
            .sorted { $0.name < $1.name }

        sessions = ordered.filter { session in since.map { session.date >= $0 } ?? true }.map { Self.session($0, day: day) }
    }

    public func json() throws -> Data { try Self.encoder.encode(self) }

    /// The same export with only some of its sessions, oldest first. Records stay whole.
    func keeping(_ kept: [Session]) -> TrainingExport {
        var export = self
        export.sessions = kept
        export.from = kept.first?.date ?? to
        return export
    }

    static var encoder: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        // Sorted so the same training always writes the same file. Not indented: whoever reads a
        // year of sets pays for every space.
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return encoder
    }

    // MARK: Pieces

    private static func movement(_ exercise: Exercise, entries: [ExerciseHistoryEntry], bodyweightKg: Double, day: (Date) -> String) -> Movement? {
        let points = ExerciseTrend.points(for: exercise, history: entries, bodyweightKg: bodyweightKg)
        let records = ExerciseTrend.records(of: points)
        guard let best = records.bestOneRepMax, let heaviest = records.heaviestSet else { return nil }

        var mostReps: [Double: (reps: Int, date: Date)] = [:]
        for entry in entries.sorted(by: { $0.date < $1.date }) {
            for set in entry.workingSets where set.reps > mostReps[set.weightKg]?.reps ?? 0 {
                mostReps[set.weightKg] = (set.reps, entry.date)
            }
        }
        var repsBeaten = 0
        let bestReps = mostReps.sorted { $0.key > $1.key }.compactMap { weight, best -> DatedSet? in
            guard best.reps > repsBeaten else { return nil }
            repsBeaten = best.reps
            return DatedSet(date: day(best.date), weightKg: rounded(weight, places: 2), reps: best.reps)
        }

        return Movement(
            name: exercise.name,
            muscle: exercise.primary.rawValue,
            equipment: exercise.equipment.rawValue,
            weightMeans: weightMeaning(for: exercise.equipment),
            timesLogged: points.count,
            records: Records(
                bestEstimatedOneRepMax: Estimate(date: day(best.date), weightKg: rounded(best.oneRepMax, places: 1)),
                heaviestSet: DatedSet(date: day(heaviest.date), weightKg: rounded(heaviest.topSet.weightKg, places: 2), reps: heaviest.topSet.reps),
                bestRepsAtWeight: bestReps
            )
        )
    }

    private static func session(_ session: ExportSession, day: (Date) -> String) -> Session {
        let lifts = session.lifts.filter { !$0.workingSets.isEmpty }.map { entry in
            Lift(
                name: ExerciseLibrary.exercise(id: entry.exerciseID)?.name ?? entry.exerciseID,
                targetReps: session.isImported ? nil : "\(entry.targetReps.lowerBound)-\(entry.targetReps.upperBound)",
                targetRir: session.isImported ? nil : entry.targetRIR,
                deload: entry.isDeload ? true : nil,
                sets: entry.workingSets.map { LoggedSet(weightKg: rounded($0.weightKg, places: 2), reps: $0.reps, rir: $0.rir) }
            )
        }
        let pace = session.distanceKm.flatMap { $0 > 0 ? Int((session.minutes * 60 / $0).rounded()) : nil }
        return Session(
            id: session.id.uuidString,
            date: day(session.date),
            type: session.modality.rawValue,
            title: session.title,
            focus: session.focus?.displayName,
            durationMinutes: Int(session.minutes.rounded()),
            effortRpe: session.effort.map { rounded($0, places: 1) },
            notes: session.notes.isEmpty ? nil : session.notes,
            distanceKm: session.distanceKm.map { rounded($0, places: 2) },
            paceSecondsPerKm: pace,
            averageHeartRateBpm: session.averageHeartRate.map { Int($0.rounded()) },
            activeEnergyKcal: session.activeKilocalories.map { Int($0.rounded()) },
            imported: session.isImported ? true : nil,
            exercises: session.modality == .strength ? lifts : nil
        )
    }

    private static func weightMeaning(for equipment: Equipment) -> String {
        switch equipment {
        case .dumbbell: "per hand"
        case .bodyweight: "added to bodyweight"
        case .barbell, .cable, .machine, .kettlebell, .smith: "as logged"
        }
    }

    private static func notes(bodyweightKg: Double) -> [String] {
        [
            "Finished sessions only. A key that is missing was not recorded. A session keeps its id in every export, even after it is edited.",
            "All weights are kilograms. Each movement's weight_means says what its weight counts: dumbbells are per hand, and bodyweight movements show only the load added, so 0 is bodyweight alone.",
            "Sets are working sets in the order done. Warm-ups are not logged.",
            "rir is reps in reserve, asked only on a movement's last set.",
            "effort_rpe is the whole session from 1 to 10. It may be an estimate where the session was never rated.",
            "Sessions marked imported came from another app's log, with no reps in reserve or targets. Their effort and duration may be estimates.",
            "Movement records are all-time, even when the sessions here start later. Estimated one-rep maxes use the Epley formula with reps in reserve counted as reps. Where no set was rated, the last set is taken to have met its target.",
            "Estimated one-rep maxes for bodyweight movements include a bodyweight of \(rounded(bodyweightKg, places: 1)) kg.",
        ]
    }

    private static func day(_ date: Date, in calendar: Calendar) -> String {
        date.formatted(Date.ISO8601FormatStyle(timeZone: calendar.timeZone).year().month().day())
    }

    private static func rounded(_ value: Double, places: Int) -> Double {
        let scale = pow(10, Double(places))
        return (value * scale).rounded() / scale
    }
}
