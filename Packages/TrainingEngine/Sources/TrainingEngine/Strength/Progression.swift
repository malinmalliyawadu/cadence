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
    /// Where each of the numbers came from.
    public let reason: TargetReason

    public init(exercise: Exercise, sets: Int, repRange: ClosedRange<Int>, targetRIR: Int, weightKg: Double?, isFocus: Bool, rationale: String, plannerScheme: SetScheme? = nil, isDeload: Bool = false, reason: TargetReason = .unknown) {
        self.exercise = exercise
        self.sets = sets
        self.repRange = repRange
        self.targetRIR = targetRIR
        self.weightKg = weightKg
        self.isFocus = isFocus
        self.rationale = rationale
        self.plannerScheme = plannerScheme ?? SetScheme(sets: sets, reps: repRange, rir: targetRIR)
        self.isDeload = isDeload
        self.reason = reason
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
    /// The session that estimate is from.
    public let oneRepMaxDate: Date
    public let state: State
}

public struct ProgressionResult: Sendable, Hashable {
    public let weightKg: Double?
    public let decision: ProgressionDecision
    public let rationale: String
    /// The same decision as facts: the rule, the session behind it, and any cut.
    public let reason: WeightReason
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
            let best = best(of: Array(deloads) + Array(stalled), bodyweightKg: base)
            return ProgressionBasis(last: last, oneRepMax: best?.kg ?? lastE1RM, oneRepMaxDate: best?.date ?? last.date, state: .returning)
        }

        let recent = Array(sessions.prefix { !$0.isDeload }.prefix(3))
        let window = recent.compactMap { $0.sessionOneRepMax(bodyweightKg: base) }
        if window.count == 3, window[0] <= window[1] * 1.005, window[1] <= window[2] * 1.005 {
            let best = best(of: recent, bodyweightKg: base)
            return ProgressionBasis(last: last, oneRepMax: best?.kg ?? lastE1RM, oneRepMaxDate: best?.date ?? last.date, state: .stalled)
        }
        return ProgressionBasis(last: last, oneRepMax: lastE1RM, oneRepMaxDate: last.date, state: .progressing)
    }

    /// The best estimate among `sessions`, newest first, and when it was. The newest wins a tie.
    private static func best(of sessions: [ExerciseHistoryEntry], bodyweightKg: Double) -> (kg: Double, date: Date)? {
        sessions.reduce(nil) { best, session in
            guard let kg = session.sessionOneRepMax(bodyweightKg: bodyweightKg), kg > best?.kg ?? -.infinity else { return best }
            return (kg, session.date)
        }
    }

    /// Decides the next working weight for an exercise: what the athlete has earned, less any cut.
    /// - Parameters:
    ///   - history: past exposures, any order. The sessions since the last deload matter, three at most.
    ///   - repRange: the rep range the next session will prescribe.
    ///   - targetRIR: the RIR the next session will prescribe.
    ///   - readiness: multiplier from load management, 1.0 when fresh. Values below 1 cut load.
    ///   - readinessReason: why a cut applies, as a clause ("HRV is below your normal range"). Defaults to load.
    ///   - loadReadiness: the multiplier training load alone calls for, where recovery may ask for more. Left out,
    ///     the cut is all recovery's when there is a `readinessReason`, and all training load's when there is not.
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
        loadReadiness: Double? = nil,
        bodyweightKg: Double = 0
    ) -> ProgressionResult {
        let basis = basis(for: exercise, history: history, bodyweightKg: bodyweightKg)
        let earned = earned(for: exercise, basis: basis, repRange: repRange, targetRIR: targetRIR, bodyweightKg: bodyweightKg)
        // A deload is light already, and with no weight there is nothing to take off.
        guard readiness < 0.97, earned.decision != .deload, let weight = earned.weightKg else {
            return ProgressionResult(weightKg: earned.weightKg, decision: earned.decision, rationale: earned.rationale,
                                     reason: WeightReason(source: earned.source, rule: earned.rule, basis: basis, earnedKg: earned.weightKg))
        }

        // The cut comes off the weight the athlete would otherwise lift, so a low day can never ask for more.
        // As when progressing, one session moves two increments at most, or the way back would take weeks.
        let base = exercise.equipment == .bodyweight ? max(0, bodyweightKg) : 0
        func lowered(to factor: Double) -> Double {
            guard factor < 0.97 else { return weight }
            return min(weight, max(exercise.nearestLoadable((weight + base) * factor - base), earned.lightestKg))
        }
        func percent(_ factor: Double) -> Int { Int(((1 - factor) * 100).rounded()) }
        let loadFactor = max(readiness, loadReadiness ?? (readinessReason == nil ? readiness : 1))
        let afterLoad = lowered(to: loadFactor)
        let final = lowered(to: readiness)
        var cuts: [WeightReason.Cut] = []
        if afterLoad < weight { cuts.append(.init(cause: .trainingLoad, percent: percent(loadFactor), fromKg: weight, toKg: afterLoad)) }
        if final < afterLoad { cuts.append(.init(cause: .recovery, percent: percent(readiness), fromKg: afterLoad, toKg: final, detail: readinessReason)) }

        let why = readinessReason ?? "Training load is running high this week"
        let less = "\(formatKg(weight - final)) kg lighter"
        let rationale = switch (earned.rule, final < weight) {
        case (.firstTime, true): "First time on this movement, and \(clause(why)), so this starts \(less). Log honest RIR and the load will self-correct next week."
        case (.firstTime, false): earned.rationale
        case (.newRepRange, true): "\(earned.rationale) \(why), so it is \(less)."
        case (_, true): "\(why), so this is \(less) than you have earned. Keep the RIR honest."
        case (_, false): "\(why), but no lighter weight is close enough to \(percent(readiness))% off, so this is what you have earned. Ease off if it feels heavy."
        }
        return ProgressionResult(weightKg: final, decision: earned.rule == .firstTime ? .start : .readinessCut, rationale: rationale,
                                 reason: WeightReason(source: earned.source, rule: earned.rule, basis: basis, earnedKg: weight, cuts: cuts))
    }

    /// What the athlete has earned, before anything is taken off.
    private struct Earned {
        var weightKg: Double?
        var decision: ProgressionDecision
        var source: WeightReason.Source = .progression
        var rule: WeightReason.Rule
        var rationale: String
        /// As far down as a cut may go.
        var lightestKg = 0.0
    }

    private static func earned(for exercise: Exercise, basis: ProgressionBasis?, repRange: ClosedRange<Int>, targetRIR: Int, bodyweightKg: Double) -> Earned {
        let increment = exercise.incrementKg
        let base = exercise.equipment == .bodyweight ? max(0, bodyweightKg) : 0

        guard let basis else {
            guard exercise.startingWeightKg > 0 else {
                return Earned(decision: .start, source: .noHistory, rule: .firstTime,
                              rationale: "First time on this movement. Work up to a weight where \(repRange.lowerBound) reps leaves \(targetRIR) in reserve.")
            }
            return Earned(weightKg: exercise.loadable(exercise.startingWeightKg), decision: .start,
                          source: exercise.settings.startingWeightKg == nil ? .defaultStartingWeight : .ownStartingWeight, rule: .firstTime,
                          rationale: "First time on this movement. Starting conservatively; log honest RIR and the load will self-correct next week.")
        }

        // Stalled: fatigue is masking fitness. Ten percent off the estimate where the athlete
        // stalled, not off the worst day of the three, which would cut far more than ten percent.
        if basis.state == .stalled {
            let deload = exercise.loadable(load(forOneRepMax: basis.oneRepMax * 0.9, reps: repRange.lowerBound, rir: targetRIR) - base)
            return Earned(weightKg: deload, decision: .deload, source: .deload, rule: .deloadAfterStall,
                          rationale: "No progress across three sessions. Dropping 10% for a week so you come back stronger.")
        }

        // The load that puts the bottom of the rep range at the target RIR. Using the
        // bottom of the range means the athlete can grow into the top before the weight moves.
        // For bodyweight movements this is the added load, which can legitimately be zero.
        let last = basis.last
        let ideal = load(forOneRepMax: basis.oneRepMax, reps: repRange.lowerBound, rir: targetRIR) - base
        let lastWeight = last.workingSets.map(\.weightKg).max() ?? ideal
        let lastMeanRIR = last.meanRIR ?? Double(targetRIR)
        let hitTopOfRange = last.workingSets.allSatisfy { $0.reps >= last.targetReps.upperBound }

        // The athlete gave the movement its own rep range since last time. That is a change of work,
        // not of fitness, so the load goes straight to the new range rather than two steps toward it.
        if exercise.settings.scheme != nil, last.targetReps != repRange {
            let weight = exercise.loadable(ideal)
            return Earned(weightKg: weight, decision: weight > lastWeight ? .increase : weight < lastWeight ? .reduce : .hold, rule: .newRepRange,
                          rationale: "New rep range since last time. This is \(repRange.lowerBound) reps at \(targetRIR) in reserve from your estimated max.")
        }

        // Never jump more than two increments in one go: the e1RM estimate gets noisy
        // when RIR is high and we would rather be right over four weeks than bold once.
        let maxUp = lastWeight + increment * 2
        let maxDown = max(lastWeight - increment * 2, 0)
        var next = exercise.loadable(min(max(ideal, maxDown), maxUp))

        let decision: ProgressionDecision
        let rule: WeightReason.Rule
        let rationale: String
        if basis.state == .returning {
            // The deload's RIR says how light it was, not how fit the athlete is, so it decides nothing.
            decision = .resume
            rule = .resumeAfterDeload
            rationale = "Back from the deload, so this picks up from your best before it."
        } else if lastMeanRIR >= Double(last.targetRIR) + 1 {
            next = max(next, exercise.loadable(lastWeight + increment))
            decision = .increase
            rule = .easierThanTarget
            rationale = "Last time finished \(formatRIR(lastMeanRIR)) in reserve against a target of \(last.targetRIR). Adding load."
        } else if hitTopOfRange && lastMeanRIR >= Double(last.targetRIR) {
            next = max(next, exercise.loadable(lastWeight + increment))
            decision = .increase
            rule = .topOfRange
            rationale = "Every set reached \(last.targetReps.upperBound) reps with \(formatRIR(lastMeanRIR)) in reserve. Adding load."
        } else if lastMeanRIR <= Double(last.targetRIR) - 1 {
            next = min(next, lastWeight)
            decision = .reduce
            rule = .harderThanTarget
            rationale = "Last time finished \(formatRIR(lastMeanRIR)) in reserve, below the \(last.targetRIR) target. Easing back so every set stays clean."
        } else {
            next = exercise.loadable(lastWeight)
            decision = .hold
            rule = .onTarget
            rationale = "Right on target last time. Same weight; aim for one more rep per set."
        }
        return Earned(weightKg: next, decision: decision, rule: rule, rationale: rationale, lightestKg: maxDown)
    }

    /// A sentence opening as a mid-sentence clause: "Training load" becomes "training load", "HRV" stays.
    private static func clause(_ text: String) -> String {
        guard let first = text.first, let second = text.dropFirst().first, second.isLowercase else { return text }
        return first.lowercased() + text.dropFirst()
    }

    private static func formatKg(_ value: Double) -> String { value.formatted(.number.precision(.fractionLength(0...2)).grouping(.never)) }

    private static func formatRIR(_ value: Double) -> String {
        value.rounded() == value ? String(Int(value)) : String(format: "%.1f", value)
    }
}
