import Foundation

/// A single exercise prescription inside a generated session.
public struct ExercisePrescription: Codable, Sendable, Hashable, Identifiable {
    public var id: String { exercise.id }
    public let exercise: Exercise
    public let sets: Int
    public let repRange: ClosedRange<Int>
    public let targetRIR: Int
    /// Suggested working weight in kilograms. `nil` means "find your weight today":
    /// there is no history and the exercise is one where a guess would be unhelpful.
    public let weightKg: Double?
    public let isFocus: Bool
    public let rationale: String
    /// The sets and reps the slot called for. Differs from what is prescribed only when the athlete
    /// gave the movement its own, so going back to the planner's has something to go back to.
    public let plannerScheme: SetScheme
    /// A deliberately light session after a stall. Logged, it is remembered as one, so it never
    /// sets the estimate progression works from or counts toward the next stall.
    public let isDeload: Bool

    public init(exercise: Exercise, sets: Int, repRange: ClosedRange<Int>, targetRIR: Int, weightKg: Double?, isFocus: Bool, rationale: String, plannerScheme: SetScheme? = nil, isDeload: Bool = false) {
        self.exercise = exercise
        self.sets = sets
        self.repRange = repRange
        self.targetRIR = targetRIR
        self.weightKg = weightKg
        self.isFocus = isFocus
        self.rationale = rationale
        self.plannerScheme = plannerScheme ?? SetScheme(sets: sets, reps: repRange, rir: targetRIR)
        self.isDeload = isDeload
    }

    /// Estimated minutes including rest, used by the planner's load model.
    public var estimatedMinutes: Double {
        let restSeconds = RestInterval.seconds(for: exercise, repRange: repRange)
        let perSet = Double(repRange.upperBound) * exercise.secondsPerRep + restSeconds
        return perSet * Double(sets) / 60
    }
}

/// What happened last time, distilled into a decision for next time.
public enum ProgressionDecision: String, Codable, Sendable, Hashable {
    case start        // no history
    case increase     // RIR was above target: add load
    case hold         // RIR on target: repeat and chase reps
    case reduce       // RIR was below target or reps missed: back off
    case deload       // stalled across several sessions
    case resume       // back from a deload: picks up from before it
    case readinessCut // load management from the planner trimmed the session
}

/// Where a movement's progression stands, read from its history.
public struct ProgressionBasis: Sendable, Hashable {
    public enum State: Sendable, Hashable {
        /// Moving as normal: the estimate is the latest session's.
        case progressing
        /// Three sessions since the last deload without e1RM growth: due a deload. The estimate is
        /// the best of those three, where the athlete stalled, not the worst day among them.
        case stalled
        /// The latest session was a deload. The estimate is the best from the stalled sessions
        /// before it, or from the deload if that went better, since a light session undersells.
        case returning
    }

    /// The most recent session, deload or not. The step cap and the decision read from it.
    public let last: ExerciseHistoryEntry
    /// The estimated one-rep max the next prescription works from, bodyweight included for
    /// bodyweight movements.
    public let oneRepMax: Double
    public let state: State
}

public struct ProgressionResult: Sendable, Hashable {
    public let weightKg: Double?
    public let decision: ProgressionDecision
    public let rationale: String
}

/// RIR-driven autoregulated progression. The core idea: the final working set gives us
/// an estimated one-rep max (weight at reps + RIR), and the next prescription is
/// whatever load would put the target rep range at the target RIR on that final set. That makes
/// progression continuous rather than "add 2.5 kg if you hit 3x8": a great day
/// earns more, a bad day earns a smaller step back, and the athlete never has to
/// decide what to load.
public enum Progression {
    /// Epley with RIR folded in as unperformed reps.
    public static func estimatedOneRepMax(weightKg: Double, reps: Int, rir: Int) -> Double {
        let repsToFailure = Double(reps + max(0, rir))
        guard repsToFailure > 1 else { return weightKg }
        return weightKg * (1 + repsToFailure / 30)
    }

    /// Inverse of `estimatedOneRepMax`: the load that makes `reps` at `rir` land on `oneRepMax`.
    public static func load(forOneRepMax oneRepMax: Double, reps: Int, rir: Int) -> Double {
        let repsToFailure = Double(reps + max(0, rir))
        return oneRepMax / (1 + repsToFailure / 30)
    }

    /// Where progression stands on a movement, or `nil` without history.
    ///
    /// A stall is three sessions without e1RM growth, counted only since the last deload: a deload is
    /// light on purpose, so its estimate comes out lower, and counting it would deload again every week.
    /// For the same reason the session after a deload works from the estimate before it.
    public static func basis(for exercise: Exercise, history: [ExerciseHistoryEntry], bodyweightKg: Double = 0) -> ProgressionBasis? {
        let base = exercise.equipment == .bodyweight ? max(0, bodyweightKg) : 0
        let sessions = history
            .filter { $0.exerciseID == exercise.id && !$0.workingSets.isEmpty }
            .sorted { $0.date > $1.date }
        guard let last = sessions.first, let lastE1RM = last.sessionOneRepMax(bodyweightKg: base) else { return nil }

        if last.isDeload {
            let deloads = sessions.prefix { $0.isDeload }
            let stalled = sessions.dropFirst(deloads.count).prefix { !$0.isDeload }.prefix(3)
            let best = (Array(deloads) + Array(stalled)).compactMap { $0.sessionOneRepMax(bodyweightKg: base) }.max() ?? lastE1RM
            return ProgressionBasis(last: last, oneRepMax: best, state: .returning)
        }

        let window = sessions.prefix { !$0.isDeload }.prefix(3).compactMap { $0.sessionOneRepMax(bodyweightKg: base) }
        if window.count == 3, window[0] <= window[1] * 1.005, window[1] <= window[2] * 1.005 {
            return ProgressionBasis(last: last, oneRepMax: window.max() ?? lastE1RM, state: .stalled)
        }
        return ProgressionBasis(last: last, oneRepMax: lastE1RM, state: .progressing)
    }

    /// Decides the next working weight for an exercise.
    /// - Parameters:
    ///   - history: past exposures, any order. The sessions since the last deload matter, three at most.
    ///   - repRange: the rep range the next session will prescribe.
    ///   - targetRIR: the RIR the next session will prescribe.
    ///   - readiness: multiplier from load management, 1.0 when fresh. Values below 1 cut load.
    ///   - readinessReason: why a cut applies, as a clause ("HRV is below your normal range"). Defaults to load.
    ///   - bodyweightKg: the athlete's bodyweight. For bodyweight movements (dips, pull-ups) the
    ///     logged weight is the *added* load, so the e1RM is computed on bodyweight plus added load
    ///     and the prescription is converted back to added load. Ignored for everything else.
    public static func nextLoad(
        for exercise: Exercise,
        history: [ExerciseHistoryEntry],
        repRange: ClosedRange<Int>,
        targetRIR: Int,
        readiness: Double = 1.0,
        readinessReason: String? = nil,
        bodyweightKg: Double = 0
    ) -> ProgressionResult {
        let increment = exercise.incrementKg
        let base = exercise.equipment == .bodyweight ? max(0, bodyweightKg) : 0

        guard let basis = basis(for: exercise, history: history, bodyweightKg: bodyweightKg) else {
            let start = exercise.startingWeightKg > 0 ? exercise.loadable(exercise.startingWeightKg * readiness) : nil
            let rationale: String
            if start == nil {
                rationale = "First time on this movement. Work up to a weight where \(repRange.lowerBound) reps leaves \(targetRIR) in reserve."
            } else if readiness < 0.97 {
                let reason = clause(readinessReason ?? "Training load is running high this week")
                rationale = "First time on this movement, and \(reason), so this starts \(Int(((1 - readiness) * 100).rounded()))% lighter. Log honest RIR and the load will self-correct next week."
            } else {
                rationale = "First time on this movement. Starting conservatively; log honest RIR and the load will self-correct next week."
            }
            return ProgressionResult(weightKg: start, decision: .start, rationale: rationale)
        }

        // Stalled: fatigue is masking fitness. Ten percent off the estimate where the athlete
        // stalled, not off the worst day of the three, which would cut far more than ten percent.
        if basis.state == .stalled {
            let deload = exercise.loadable(load(forOneRepMax: basis.oneRepMax * 0.9, reps: repRange.lowerBound, rir: targetRIR) - base)
            return ProgressionResult(weightKg: deload, decision: .deload, rationale: "No progress across three sessions. Dropping 10% for a week so you come back stronger.")
        }

        // The load that puts the bottom of the rep range at the target RIR. Using the
        // bottom of the range means the athlete can grow into the top before the weight moves.
        // For bodyweight movements this is the added load, which can legitimately be zero.
        let last = basis.last
        let ideal = load(forOneRepMax: basis.oneRepMax, reps: repRange.lowerBound, rir: targetRIR) * readiness - base
        let lastWeight = last.workingSets.map(\.weightKg).max() ?? ideal
        let lastMeanRIR = last.meanRIR ?? Double(targetRIR)
        let hitTopOfRange = last.workingSets.allSatisfy { $0.reps >= last.targetReps.upperBound }

        // The athlete gave the movement its own rep range since last time. That is a change of work,
        // not of fitness, so the load goes straight to the new range rather than two steps toward it.
        if exercise.settings.scheme != nil, last.targetReps != repRange {
            let weight = exercise.loadable(ideal)
            let decision: ProgressionDecision = readiness < 0.97 ? .readinessCut : weight > lastWeight ? .increase : weight < lastWeight ? .reduce : .hold
            var rationale = "New rep range since last time. This is \(repRange.lowerBound) reps at \(targetRIR) in reserve from your estimated max."
            if readiness < 0.97 {
                rationale += " \(readinessReason ?? "Training load is running high this week"), so it is \(Int(((1 - readiness) * 100).rounded()))% lighter."
            }
            return ProgressionResult(weightKg: weight, decision: decision, rationale: rationale)
        }

        // Never jump more than two increments in one go: the e1RM estimate gets noisy
        // when RIR is high and we would rather be right over four weeks than bold once.
        let maxUp = lastWeight + increment * 2
        let maxDown = lastWeight - increment * 2
        var next = exercise.loadable(min(max(ideal, max(maxDown, 0)), maxUp))

        let decision: ProgressionDecision
        let rationale: String
        if readiness < 0.97 {
            decision = .readinessCut
            let reason = readinessReason ?? "Training load is running high this week"
            rationale = "\(reason), so this is \(Int(((1 - readiness) * 100).rounded()))% lighter than you have earned. Keep the RIR honest."
        } else if basis.state == .returning {
            // The deload's RIR says how light it was, not how fit the athlete is, so it decides nothing.
            decision = .resume
            rationale = "Back from the deload, so this picks up from your best before it."
        } else if lastMeanRIR >= Double(last.targetRIR) + 1 {
            next = max(next, exercise.loadable(lastWeight + increment))
            decision = .increase
            rationale = "Last time finished \(formatRIR(lastMeanRIR)) in reserve against a target of \(last.targetRIR). Adding load."
        } else if hitTopOfRange && lastMeanRIR >= Double(last.targetRIR) {
            next = max(next, exercise.loadable(lastWeight + increment))
            decision = .increase
            rationale = "Every set reached \(last.targetReps.upperBound) reps with \(formatRIR(lastMeanRIR)) in reserve. Adding load."
        } else if lastMeanRIR <= Double(last.targetRIR) - 1 {
            next = min(next, lastWeight)
            decision = .reduce
            rationale = "Last time finished \(formatRIR(lastMeanRIR)) in reserve, below the \(last.targetRIR) target. Easing back so every set stays clean."
        } else {
            next = exercise.loadable(lastWeight)
            decision = .hold
            rationale = "Right on target last time. Same weight; aim for one more rep per set."
        }

        return ProgressionResult(weightKg: next, decision: decision, rationale: rationale)
    }

    /// A sentence opening as a mid-sentence clause: "Training load" becomes "training load", "HRV" stays.
    private static func clause(_ text: String) -> String {
        guard let first = text.first, let second = text.dropFirst().first, second.isLowercase else { return text }
        return first.lowercased() + text.dropFirst()
    }

    private static func formatRIR(_ value: Double) -> String {
        value.rounded() == value ? String(Int(value)) : String(format: "%.1f", value)
    }
}
