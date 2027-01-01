import Foundation

/// The athlete's schedule from today on, every exercise with their settings, and what became of edits,
/// as one JSON file for their own server. Always complete: the server drops whatever a new one leaves out.
public struct ScheduleExport: Encodable, Sendable, Equatable {
    public struct Lift: Encodable, Sendable, Equatable {
        public struct ByHand: Encodable, Sendable, Equatable {
            public let set: Int
            public let weightKg: Double
            public let reps: Int
        }
        public let id: String
        public let name: String
        public let sets: Int
        public let minReps: Int
        public let maxReps: Int
        public let rir: Int
        public let weightKg: Double?
        /// What the weight was before anything came off it, and what did. Only there when something has.
        public let originalWeightKg: Double?
        public let lowered: [ReasonExport.Lowered]?
        public let setsByHand: [ByHand]?
        public let why: ReasonExport.Lift
    }

    public struct Pace: Encodable, Sendable, Equatable {
        public let fastest: String
        public let slowest: String
    }

    public struct Edited: Encodable, Sendable, Equatable {
        public let editId: String
        public let reason: String
    }

    public struct Session: Encodable, Sendable, Equatable {
        public let id: String
        /// Nil on a provisional one, which nothing can be based on.
        public let version: String?
        public let provisional: Bool?
        public let date: String
        public let type: String
        public let title: String
        public let status: String
        public let final: Bool
        public let whyNotFinal: String?
        public let minutes: Int
        public let half: String?
        public let focus: String?
        public let exercises: [Lift]?
        public let runType: String?
        public let workout: String?
        public let pacePerKm: Pace?
        /// Why a run is what it is.
        public let why: ReasonExport.Run?
        public let recoveryPercentOff: Int?
        public let editedByClaude: [Edited]?
    }

    /// What days that are not planned yet would hold. Apart from `sessions`, so a server that does not know of it
    /// never takes one for real.
    public struct Preview: Encodable, Sendable, Equatable {
        public var madeAt: String
        public let to: String
        public let sessions: [Session]
    }

    public struct OwnSettings: Encodable, Sendable, Equatable {
        public let weightStepKg: Double?
        public let lightestWeightKg: Double?
        public let startingWeightKg: Double?
        public let sets: Int?
        public let minReps: Int?
        public let maxReps: Int?
        public let rir: Int?
        public let restSeconds: Int?
        public let warmUp: String?
    }

    public struct Movement: Encodable, Sendable, Equatable {
        public let id: String
        public let name: String
        public let half: String
        public let muscle: String
        public let otherMuscles: [String]?
        public let equipment: String
        public let role: String
        public let weightMeans: String
        public let weightStepKg: Double
        public let lightestWeightKg: Double
        public let suggestIt: String
        public let ownSettings: OwnSettings?
        public let note: String?
    }

    public struct Focus: Encodable, Sendable, Equatable {
        public let upper: String
        public let lower: String
    }

    public struct Settings: Encodable, Sendable, Equatable {
        public let equipmentAvailable: [String]
        public let nextFocus: Focus
        public let unavailableDays: [String]
    }

    /// What became of an edit.
    public struct Result: Codable, Sendable, Equatable {
        public enum Status: String, Codable, Sendable { case applied, rejected, undone }
        public let id: String
        public let status: Status
        public let why: String?

        public init(id: UUID, status: Status, why: String? = nil) {
            self.id = id.uuidString
            self.status = status
            self.why = why
        }
    }

    public let source = "Cadence"
    public var sentAt: String
    public let from: String
    public let editing: Bool
    public let plannedWeeks: [String]
    public let sessions: [Session]
    public let exercises: [Movement]
    public let settings: Settings
    public var results: [Result]
    public var preview: Preview?
    /// Whether the athlete sends recovery. When not, the server drops what it has.
    public let recoverySharing: Bool
    /// Nil too when sharing but Health has not been read since Cadence opened: the server keeps the last.
    public var recovery: RecoveryExport?

    /// What a session needs beside itself.
    public struct Extra: Sendable {
        public var pace: PaceRange?
        public var paceReason: PaceReason?
        public var edits: [(id: UUID, reason: String)]

        public init(pace: PaceRange? = nil, paceReason: PaceReason? = nil, edits: [(id: UUID, reason: String)] = []) {
            self.pace = pace
            self.paceReason = paceReason
            self.edits = edits
        }
    }

    public init(sessions: [ScheduledSession], extras: [UUID: Extra] = [:], settings: [String: ExerciseSettings], notes: [String: String], alwaysIncluded: Set<String>, equipment: Set<Equipment>,
                nextUpper: FocusArea, nextLower: FocusArea, unavailableDays: Set<Int>, plannedWeeks: Set<Date>, editing: Bool, results: [Result],
                preview: SchedulePreview? = nil, sharesRecovery: Bool = false, recovery: RecoveryStatus? = nil, now: Date, calendar: Calendar) {
        let today = calendar.startOfDay(for: now)
        sentAt = Self.moment(now)
        from = ScheduleDay.string(today, in: calendar)
        self.editing = editing
        self.plannedWeeks = plannedWeeks.sorted().map { ScheduleDay.string($0, in: calendar) }
        self.sessions = sessions.filter { $0.date >= today }.sorted { ($0.date, $0.id.uuidString) < ($1.date, $1.id.uuidString) }
            .map { Self.session($0, extra: extras[$0.id] ?? Extra(), sharesRecovery: sharesRecovery, calendar: calendar) }
        exercises = ExerciseLibrary.all.map { Self.movement($0.configured(with: settings[$0.id]), note: notes[$0.id], isAlwaysIncluded: alwaysIncluded.contains($0.id)) }
        let days = ["Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday", "Sunday"]
        self.settings = Settings(equipmentAvailable: equipment.map(\.rawValue).sorted(), nextFocus: Focus(upper: nextUpper.rawValue, lower: nextLower.rawValue),
                                 unavailableDays: unavailableDays.sorted().filter(days.indices.contains).map { days[$0] })
        self.results = results
        // One made before a week was planned, or yesterday, may still hold days that are real or gone by now.
        self.preview = preview.map { preview in
            Preview(madeAt: Self.moment(preview.madeAt), to: ScheduleDay.string(preview.through, in: calendar),
                    sessions: preview.sessions.filter { !plannedWeeks.contains($0.weekStart) && $0.draft.day >= today }.map { Self.provisional($0, calendar: calendar) })
        }
        recoverySharing = sharesRecovery
        self.recovery = sharesRecovery ? recovery.map { RecoveryExport($0, calendar: calendar) } : nil
    }

    public static func moment(_ date: Date) -> String {
        date.formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true))
    }

    public func json() throws -> Data { try TrainingExport.encoder.encode(self) }

    /// The same for the same schedule, whenever it is sent, so nothing goes twice for no reason.
    public func fingerprint() throws -> String {
        var still = self
        still.sentAt = ""
        still.results = []
        still.preview?.madeAt = ""
        // Worked out again at every Health sync, mostly to the same answer.
        still.recovery?.workedOutAt = ""
        return ServerSync.fingerprint(of: try still.json())
    }

    private static func session(_ session: ScheduledSession, extra: Extra, sharesRecovery: Bool, calendar: Calendar) -> Session {
        // Recovery can lower weights on the day, except those asked for or planned by hand.
        let canMove = session.modality == .strength && session.status == .planned && session.lifts.contains { !$0.isWeightFixed && $0.setsByHand.isEmpty }
        let isPlanned = session.status == .planned
        return Session(
            id: session.id.uuidString, version: session.version(calendar: calendar), provisional: nil, date: ScheduleDay.string(session.date, in: calendar), type: session.modality.rawValue,
            title: session.title, status: session.status.rawValue, final: !canMove,
            whyNotFinal: canMove ? "Cadence may lower the weights on the day if recovery is low." : nil,
            minutes: Int(session.minutes.rounded()), half: session.half?.rawValue, focus: session.focus?.rawValue,
            exercises: session.modality != .strength ? nil : session.lifts.map { lift($0, sharesRecovery: sharesRecovery, calendar: calendar) },
            runType: session.runKind?.rawValue, workout: session.runKind == .quality ? session.workout?.rawValue : nil,
            pacePerKm: isPlanned ? extra.pace.map(pace) : nil,
            why: session.modality == .running ? ReasonExport.run(session.runReason, pace: isPlanned ? extra.paceReason : nil, calendar: calendar) : nil,
            recoveryPercentOff: sharesRecovery && session.recoveryPercentOff > 0 ? session.recoveryPercentOff : nil,
            editedByClaude: extra.edits.isEmpty ? nil : extra.edits.map { Edited(editId: $0.id.uuidString, reason: $0.reason) }
        )
    }

    private static func lift(_ lift: ScheduledSession.Lift, sharesRecovery: Bool, calendar: Calendar) -> Lift {
        let lowered = ReasonExport.lowered(lift, sharesRecovery: sharesRecovery)
        return Lift(id: lift.exerciseID, name: ExerciseLibrary.exercise(id: lift.exerciseID)?.name ?? lift.exerciseID, sets: lift.sets, minReps: lift.repLower, maxReps: lift.repUpper, rir: lift.rir,
                    weightKg: lift.weightKg, originalWeightKg: lowered == nil ? nil : lift.reason?.weight?.earnedKg, lowered: lowered,
                    setsByHand: lift.setsByHand.isEmpty ? nil : lift.setsByHand.map { .init(set: $0.index + 1, weightKg: $0.weightKg, reps: $0.reps) },
                    why: ReasonExport.lift(lift, calendar: calendar))
    }

    private static func pace(_ range: PaceRange) -> Pace { Pace(fastest: minutesAndSeconds(range.fastest), slowest: minutesAndSeconds(range.slowest)) }

    private static func provisional(_ session: SchedulePreview.Session, calendar: Calendar) -> Session {
        let draft = session.draft, day = ScheduleDay.string(draft.day, in: calendar)
        let title = switch draft.planned.kind {
        case .strength(_, let half, _): "\(half.displayName) body"
        case .run(let kind): kind == .quality ? draft.workout?.displayName ?? kind.displayName : kind.displayName
        case .yoga: "Hot yoga"
        }
        return Session(
            id: "provisional-\(day)-\(draft.order + 1)", version: nil, provisional: true, date: day, type: draft.planned.modality.rawValue, title: title, status: ScheduledSession.Status.planned.rawValue,
            final: false, whyNotFinal: "Provisional. That week isn't planned yet, and planning it may give something else.",
            minutes: Int(draft.planned.plannedMinutes.rounded()), half: draft.strength?.half.rawValue, focus: draft.strength?.focus.rawValue,
            exercises: draft.strength?.prescriptions.map {
                lift(.init(exerciseID: $0.exercise.id, sets: $0.sets, reps: $0.repRange, rir: $0.targetRIR, weightKg: $0.weightKg, reason: $0.reason), sharesRecovery: false, calendar: calendar)
            },
            runType: draft.runKind?.rawValue, workout: draft.workout?.rawValue, pacePerKm: session.pace.map(pace),
            why: draft.runKind == nil ? nil : ReasonExport.run(draft.runReason, pace: session.paceReason, calendar: calendar), recoveryPercentOff: nil, editedByClaude: nil
        )
    }

    private static func minutesAndSeconds(_ seconds: Double) -> String {
        let whole = Int(seconds.rounded())
        return String(format: "%d:%02d", whole / 60, whole % 60)
    }

    private static func movement(_ exercise: Exercise, note: String?, isAlwaysIncluded: Bool) -> Movement {
        let own = exercise.settings
        let level = switch own.suggestion {
        case .more: "more_often"
        case .normal: "normally"
        case .less: "less_often"
        case .never: "never"
        }
        var changed = own
        changed.suggestion = .normal
        return Movement(
            id: exercise.id, name: exercise.name, half: exercise.half.rawValue, muscle: exercise.primary.rawValue,
            otherMuscles: exercise.secondary.isEmpty ? nil : exercise.secondary.map(\.rawValue), equipment: exercise.equipment.rawValue, role: exercise.role.rawValue,
            weightMeans: TrainingExport.weightMeaning(for: exercise.equipment), weightStepKg: exercise.incrementKg, lightestWeightKg: exercise.minimumWeightKg, suggestIt: isAlwaysIncluded ? "every_session" : level,
            ownSettings: changed == .standard ? nil : OwnSettings(
                weightStepKg: own.incrementKg, lightestWeightKg: own.minimumWeightKg, startingWeightKg: own.startingWeightKg, sets: own.scheme?.sets, minReps: own.scheme?.reps.lowerBound,
                maxReps: own.scheme?.reps.upperBound, rir: own.scheme?.rir, restSeconds: own.restSeconds.map { Int($0.rounded()) }, warmUp: own.warmUp == .automatic ? nil : own.warmUp.rawValue),
            note: note.flatMap { $0.isEmpty ? nil : $0 }
        )
    }
}

/// What the server's answer to a schedule means.
public enum ScheduleReply: Equatable, Sendable {
    case accepted
    case keyRefused
    case tryLater(status: Int)
    /// The server takes workouts but not the schedule.
    case notSupported
    case rejected(status: Int)

    private struct Answer: Decodable { let stored: Bool }

    public init(status: Int, body: Data) {
        switch ServerReply(status: status, body: body) {
        case .accepted, .notUnderstood: self = (try? JSONDecoder().decode(Answer.self, from: body)) == nil ? .notSupported : .accepted
        case .keyRefused: self = .keyRefused
        case .tryLater(let status): self = .tryLater(status: status)
        case .rejected(let status): self = status == 404 || status == 405 ? .notSupported : .rejected(status: status)
        }
    }
}
