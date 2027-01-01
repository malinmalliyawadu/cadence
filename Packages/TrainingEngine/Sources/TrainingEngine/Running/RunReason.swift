import Foundation

/// Why a run is the type and length it is. Written when it is planned or changed, and kept with it.
public struct RunReason: Codable, Sendable, Hashable {
    public enum Chooser: String, Codable, Sendable, Hashable {
        /// Cadence, planning the week from the athlete's weekly counts.
        case weekPlan = "week_plan"
        case athlete
        case claude
        /// Chosen before Cadence kept reasons.
        case unknown
    }

    public enum MinutesSource: String, Codable, Sendable, Hashable {
        /// This run's share of what the week's load leaves for running.
        case weekLoad = "week_load"
        /// The length a run of its type starts at when it is not planned with the week.
        case standardLength = "standard_length"
        case claude
        case unknown
    }

    public enum WorkoutSource: String, Codable, Sendable, Hashable {
        /// The week's turn in the rotation a race goal brings.
        case raceGoalRotation = "race_goal_rotation"
        /// Threshold, which every quality run is without a race goal.
        case standard
        case claude
        case unknown
    }

    /// How a week's training load became minutes. Loads are effort from 1 to 10 times minutes.
    public struct Budget: Codable, Sendable, Hashable {
        /// What the whole week aims for.
        public var weekLoad: Double
        /// A usual week lately. Nil without enough history, when the week is sized from standard lengths.
        public var usualWeekLoad: Double?
        /// What the usual week was multiplied by, from how the last week compares with the last month.
        public var factor: Double?
        /// What lifting and yoga take of it.
        public var otherSessionsLoad: Double
        /// This run's share of what is left.
        public var runLoad: Double
        /// What the share comes to before the limits and rounding to five minutes.
        public var minutesBeforeLimits: Double
        public var shortestMinutes: Double
        public var longestMinutes: Double
    }

    public var typeFrom: Chooser
    public var minutesFrom: MinutesSource
    public var budget: Budget?
    /// Quality runs only.
    public var workoutFrom: WorkoutSource?

    public init(typeFrom: Chooser, minutesFrom: MinutesSource, budget: Budget? = nil, workoutFrom: WorkoutSource? = nil) {
        self.typeFrom = typeFrom
        self.minutesFrom = minutesFrom
        self.budget = budget
        self.workoutFrom = workoutFrom
    }

    public static let unknown = RunReason(typeFrom: .unknown, minutesFrom: .unknown)
}

/// What a run's pace was worked out from, at the same moment as the pace.
public struct PaceReason: Sendable, Hashable {
    /// The run that showed the most fitness in the window. Nil when none counted, and there is no pace.
    public var run: RunEffort?
    /// Fitness from that run, as a Daniels VDOT.
    public var fitness: Double?
    /// The share of that fitness the pace asks for. Nil for speed reps, which go by the predicted mile.
    public var share: ClosedRange<Double>?
}

extension RunPacing {
    public static let windowDays = 56

    /// The run current fitness comes from: the best of the last eight weeks.
    public static func best(from runs: [RunEffort], asOf now: Date = .now, windowDays: Int = windowDays) -> (vdot: Double, run: RunEffort)? {
        let start = now.addingTimeInterval(-Double(windowDays) * 86_400)
        return runs.filter { $0.date >= start && $0.date <= now }
            .compactMap { run in vdot(distanceKm: run.distanceKm, minutes: run.minutes).map { (vdot: $0, run: run) } }
            .max { $0.vdot < $1.vdot }
    }

    /// The share of VDOT each kind of run is held at.
    static func share(for kind: RunKind, workout: QualityWorkout) -> ClosedRange<Double>? {
        switch kind {
        case .easy: 0.65...0.74
        case .long: 0.62...0.72
        case .quality:
            switch workout {
            case .threshold: 0.86...0.88
            case .intervals: 0.97...1.0
            case .speed: nil
            }
        }
    }

    public static func paceReason(for kind: RunKind, workout: QualityWorkout?, runs: [RunEffort], asOf date: Date) -> PaceReason {
        let best = best(from: runs, asOf: date)
        return PaceReason(run: best?.run, fitness: best?.vdot, share: share(for: kind, workout: workout ?? .threshold))
    }
}
