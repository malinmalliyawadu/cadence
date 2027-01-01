import Foundation
import SwiftData
import TrainingEngine

/// What became of an edit that came through the athlete's server. Saved together with the change it made,
/// so an edit that arrives twice is recognised, and with what the session was before, so it can be undone.
@Model
final class ScheduleEditRecord {
    /// The server's ID for it.
    @Attribute(.unique) var id: UUID
    var sessionID: UUID
    var statusRaw: String
    /// Why it was turned down.
    var why: String?
    /// The reason that came with it.
    var reason: String
    /// What changed, a line each.
    var changes: [String]
    /// A `SessionSnapshot` of the session before. Nil when the edit added it.
    var before: Data?
    /// The session's version straight after. Any other means the athlete has changed it since.
    var versionAfter: String?
    var decidedAt: Date
    /// Whether the server has heard how it stands now.
    var isReported = false

    init(id: UUID, sessionID: UUID, status: ScheduleExport.Result.Status, reason: String, why: String? = nil) {
        self.id = id
        self.sessionID = sessionID
        statusRaw = status.rawValue
        self.reason = reason
        self.why = why
        changes = []
        decidedAt = .now
    }

    var status: ScheduleExport.Result.Status {
        get { ScheduleExport.Result.Status(rawValue: statusRaw) ?? .rejected }
        set { statusRaw = newValue.rawValue }
    }

    static let applied = ScheduleExport.Result.Status.applied.rawValue
}

/// Everything about a session still to do, enough to put it back.
struct SessionSnapshot: Codable {
    struct Planned: Codable {
        var index: Int
        var weightKg: Double
        var reps: Int
    }

    struct Lift: Codable {
        var exerciseID: String
        var scheme: SetScheme
        var plannerScheme: SetScheme?
        var weightKg: Double?
        var isFocus: Bool
        var rationale: String
        var isDeload: Bool
        var isWeightFixed: Bool
        var planned: [Planned]
        // Optional, since an edit made by the version before kept none.
        var reason: TargetReason?
    }

    var date: Date
    var weekStart: Date
    var status: String
    var minutes: Double
    var runKind: String?
    var workout: String?
    var recoveryFactor: Double
    var lifts: [Lift]
    var runReason: RunReason?

    init(_ session: TrainingSession) {
        date = session.date
        weekStart = session.weekStart
        status = session.statusRaw
        minutes = session.plannedMinutes
        runKind = session.runKindRaw
        workout = session.qualityWorkoutRaw
        recoveryFactor = session.recoveryFactor
        runReason = session.runReason
        lifts = session.orderedExercises.map { exercise in
            Lift(exerciseID: exercise.exerciseID, scheme: exercise.scheme, plannerScheme: exercise.plannerScheme, weightKg: exercise.prescribedWeightKg, isFocus: exercise.isFocus,
                 rationale: exercise.rationale, isDeload: exercise.isDeload, isWeightFixed: exercise.isWeightFixed,
                 planned: exercise.orderedSets.map { Planned(index: $0.index, weightKg: $0.weightKg, reps: $0.reps) }, reason: exercise.reason)
        }
    }

    func restore(_ session: TrainingSession, in context: ModelContext) {
        session.date = date
        session.weekStart = weekStart
        session.statusRaw = status
        session.plannedMinutes = minutes
        session.runKindRaw = runKind
        session.qualityWorkoutRaw = workout
        session.recoveryFactor = recoveryFactor
        session.runReason = runReason
        for exercise in session.exercises { context.delete(exercise) }
        session.exercises = lifts.enumerated().map { order, lift in
            let exercise = PlannedExercise(exerciseID: lift.exerciseID, order: order, sets: lift.scheme.sets, repRange: lift.scheme.reps, targetRIR: lift.scheme.rir)
            exercise.plannerScheme = lift.plannerScheme
            exercise.prescribedWeightKg = lift.weightKg
            exercise.isFocus = lift.isFocus
            exercise.rationale = lift.rationale
            exercise.isDeload = lift.isDeload
            exercise.isWeightFixed = lift.isWeightFixed
            exercise.reason = lift.reason
            exercise.sets = lift.planned.map { SetRecord(index: $0.index, weightKg: $0.weightKg, reps: $0.reps) }
            return exercise
        }
    }
}
