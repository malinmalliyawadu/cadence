import Foundation

/// The reasons kept with a session, as the schedule sends them. Facts only: what was not kept is said to be unknown.
public enum ReasonExport {
    public struct SchemeTarget: Encodable, Sendable, Equatable {
        public let sets: Int?
        public let minReps: Int
        public let maxReps: Int
        public let rir: Int

        init(sets: Int?, reps: ClosedRange<Int>, rir: Int) {
            self.sets = sets
            minReps = reps.lowerBound
            maxReps = reps.upperBound
            self.rir = rir
        }
    }

    public struct Slot: Encodable, Sendable, Equatable {
        public let name: String
        public let target: SchemeTarget
    }

    public struct LoggedSet: Encodable, Sendable, Equatable {
        public let weightKg: Double
        public let reps: Int
        public let rir: Int?
    }

    public struct BasedOn: Encodable, Sendable, Equatable {
        public let date: String
        public let sets: [LoggedSet]
        public let target: SchemeTarget
        public let wasDeload: Bool?
        public let rirAssumed: Bool?
    }

    /// The target now less what was done then.
    public struct Change: Encodable, Sendable, Equatable {
        public let weightKg: Double?
        public let sets: Int
        public let minReps: Int
        public let maxReps: Int
        public let rir: Int
    }

    public struct Lift: Encodable, Sendable, Equatable {
        /// False when the targets were set before Cadence kept reasons, and there is nothing else here.
        public let known: Bool
        public var setsFrom: String?
        public var repsFrom: String?
        public var rirFrom: String?
        public var slot: Slot?
        public var setsTakenOffForTrainingLoad: Int?
        public var weightFrom: String?
        public var rule: String?
        public var basedOn: BasedOn?
        public var changeSinceThen: Change?
        public var estimatedMaxKg: Double?
        public var estimatedMaxDate: String?
        public var editId: String?
    }

    public struct Lowered: Encodable, Sendable, Equatable {
        public let because: String
        public let percent: Int
        public let fromKg: Double
        public let toKg: Double
        public let why: String?
    }

    static func lift(_ lift: ScheduledSession.Lift, calendar: Calendar) -> Lift {
        guard let reason = lift.reason else { return Lift(known: false) }
        var why = Lift(known: true)
        why.setsFrom = reason.setsFrom.rawValue
        why.repsFrom = reason.repsFrom.rawValue
        why.rirFrom = reason.rirFrom.rawValue
        why.slot = reason.slot.map { Slot(name: $0.name.rawValue, target: .init(sets: $0.scheme.sets, reps: $0.scheme.reps, rir: $0.scheme.rir)) }
        why.setsTakenOffForTrainingLoad = reason.setsTakenOff > 0 ? reason.setsTakenOff : nil
        guard let weight = reason.weight else {
            why.weightFrom = TargetSource.unknown.rawValue
            return why
        }
        why.weightFrom = weight.source.rawValue
        why.rule = weight.rule.rawValue
        why.editId = weight.editID?.uuidString
        why.estimatedMaxKg = weight.oneRepMaxKg.map { ($0 * 10).rounded() / 10 }
        why.estimatedMaxDate = weight.oneRepMaxDate.map { ScheduleDay.string($0, in: calendar) }
        if let last = weight.basedOn {
            why.basedOn = BasedOn(date: ScheduleDay.string(last.date, in: calendar), sets: last.sets.map { LoggedSet(weightKg: $0.weightKg, reps: $0.reps, rir: $0.rir) },
                                  target: .init(sets: nil, reps: last.targetReps, rir: last.targetRIR), wasDeload: last.wasDeload ? true : nil, rirAssumed: last.isRIRAssumed ? true : nil)
            why.changeSinceThen = Change(weightKg: lift.weightKg.flatMap { now in last.heaviestKg.map { ((now - $0) * 1000).rounded() / 1000 } }, sets: lift.sets - last.sets.count,
                                         minReps: lift.repLower - last.targetReps.lowerBound, maxReps: lift.repUpper - last.targetReps.upperBound, rir: lift.rir - last.targetRIR)
        }
        return why
    }

    /// What came off the weight. Without the athlete's say, a cut for recovery does not say that it was: that is health data.
    static func lowered(_ lift: ScheduledSession.Lift, sharesRecovery: Bool) -> [Lowered]? {
        guard let cuts = lift.reason?.weight?.cuts, !cuts.isEmpty else { return nil }
        return cuts.map { cut in
            let isPrivate = cut.cause == .recovery && !sharesRecovery
            return Lowered(because: isPrivate ? "not_shared" : cut.cause.rawValue, percent: cut.percent, fromKg: cut.fromKg, toKg: cut.toKg, why: isPrivate ? nil : cut.detail)
        }
    }

    public struct Budget: Encodable, Sendable, Equatable {
        public let weekLoad: Int
        public let usualWeekLoad: Int?
        public let factor: Double?
        public let liftingAndYogaLoad: Int
        public let thisRunLoad: Int
        public let minutesBeforeLimits: Int
        public let shortestMinutes: Int
        public let longestMinutes: Int
    }

    public struct FastestRun: Encodable, Sendable, Equatable {
        public let date: String
        public let distanceKm: Double
        public let minutes: Double
    }

    public struct Pace: Encodable, Sendable, Equatable {
        public let from: String
        public let run: FastestRun?
        public let fitnessVdot: Double?
        public let percentOfFitness: [Int]?
    }

    public struct Run: Encodable, Sendable, Equatable {
        public let known: Bool
        public var typeFrom: String?
        public var minutesFrom: String?
        public var budget: Budget?
        public var workoutFrom: String?
        /// Worked out each time it is sent, so it is always known.
        public var pace: Pace?
    }

    static func run(_ reason: RunReason?, pace: PaceReason?, calendar: Calendar) -> Run {
        var why = Run(known: reason != nil)
        why.typeFrom = reason?.typeFrom.rawValue
        why.minutesFrom = reason?.minutesFrom.rawValue
        why.workoutFrom = reason?.workoutFrom?.rawValue
        why.budget = reason?.budget.map {
            Budget(weekLoad: Int($0.weekLoad.rounded()), usualWeekLoad: $0.usualWeekLoad.map { Int($0.rounded()) }, factor: $0.factor, liftingAndYogaLoad: Int($0.otherSessionsLoad.rounded()),
                   thisRunLoad: Int($0.runLoad.rounded()), minutesBeforeLimits: Int($0.minutesBeforeLimits.rounded()), shortestMinutes: Int($0.shortestMinutes), longestMinutes: Int($0.longestMinutes))
        }
        why.pace = pace.map { pace in
            Pace(from: pace.run == nil ? "no_recent_run" : pace.share == nil ? "predicted_mile_from_best_recent_run" : "best_recent_run",
                 run: pace.run.map { FastestRun(date: ScheduleDay.string($0.date, in: calendar), distanceKm: ($0.distanceKm * 100).rounded() / 100, minutes: ($0.minutes * 10).rounded() / 10) },
                 fitnessVdot: pace.fitness.map { ($0 * 10).rounded() / 10 }, percentOfFitness: pace.run == nil ? nil : pace.share.map { [Int(($0.lowerBound * 100).rounded()), Int(($0.upperBound * 100).rounded())] })
        }
        return why
    }
}
