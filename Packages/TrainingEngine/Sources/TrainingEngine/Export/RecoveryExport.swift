import Foundation

/// Today's recovery for the athlete's own server: what Cadence worked out, what from, what was missing, and the
/// rule that lowers weights. Only what Cadence uses itself, and only sent if the athlete turned it on.
public struct RecoveryExport: Encodable, Sendable, Equatable {
    public struct Days: Encodable, Sendable, Equatable {
        public let from: String
        public let to: String
        /// Days between them, both included, that had a reading.
        public let daysWithReadings: Int
    }

    public struct HRV: Encodable, Sendable, Equatable {
        public let sevenDayAverageMs: Double
        public let measured: Days
        public let usualMs: Double?
        public let usualRangeLowMs: Double?
        public let usualRangeHighMs: Double?
        public let usualFrom: Days?
        public let points: Int
    }

    public struct RestingHeartRate: Encodable, Sendable, Equatable {
        public let threeDayAverageBpm: Double
        public let measured: Days
        public let usualBpm: Double?
        public let usualFrom: Days?
        public let points: Int
    }

    public struct Sleep: Encodable, Sendable, Equatable {
        public let lastNightHours: Double
        public let threeNightAverageHours: Double?
        /// Nights, by the day they ended on.
        public let measured: Days
        public let usualHours: Double?
        public let usualFrom: Days?
        public let points: Int
    }

    public struct Missing: Encodable, Sendable, Equatable {
        public let input: String
        public let needs: String
    }

    public struct Rule: Encodable, Sendable, Equatable {
        public struct Level: Encodable, Sendable, Equatable {
            public let level: String
            public let minPoints: Int
            public let maxPoints: Int
            public let percentOff: Int
        }
        public let levels = RecoveryLevel.allCases.map { Level(level: $0.rawValue, minPoints: $0.points.lowerBound, maxPoints: $0.points.upperBound, percentOff: percentOff($0)) }
        public let howPointsAdd = [
            "HRV: 2 when the 7-day average is under the usual range, which is the mean of the 54 days before, plus or minus half a standard deviation, on a log scale.",
            "Resting heart rate: 1 when the 3-day average is 3 bpm or more over the 31 days before, 2 when it is 5 or more.",
            "Sleep: 1 when last night was under 6 hours, or the last three nights averaged over an hour less than the 29 before.",
        ]
        public let appliesTo = "Every exercise in today's strength sessions that have no set logged yet. Only weights change, never sets, reps or reps in reserve. Runs, yoga and later days are left alone."
        public let notAppliedTo = ["A weight Claude asked for", "An exercise with sets the person planned by hand", "An exercise on a deload, which is light already", "An exercise with no weight"]
        public let howMuch = "The percentage comes off the weight that was earned, to the nearest weight that can be loaded, and never further than two weight steps under the last session. So on a light weight it can come to more than that, or to nothing. If training load is high too, only the larger of the two cuts counts."
    }

    public let day: String
    public var workedOutAt: String
    /// Nil when there was nothing to judge it from.
    public let level: String?
    public let points: Int
    /// What the rule takes off today's weights.
    public let percentOff: Int
    public let why: String?
    public let hrv: HRV?
    public let restingHeartRate: RestingHeartRate?
    public let sleep: Sleep?
    public let missing: [Missing]
    public let rule = Rule()

    public init(_ status: RecoveryStatus, calendar: Calendar) {
        func days(_ window: RecoverySignal.Window) -> Days {
            Days(from: ScheduleDay.string(window.first, in: calendar), to: ScheduleDay.string(window.last, in: calendar), daysWithReadings: window.count)
        }
        func tenth(_ value: Double) -> Double { (value * 10).rounded() / 10 }
        day = ScheduleDay.string(status.asOf, in: calendar)
        workedOutAt = ScheduleExport.moment(status.asOf)
        level = status.level?.rawValue
        points = status.points
        percentOff = status.level.map(Self.percentOff) ?? 0
        why = status.reason
        hrv = status.hrv.map {
            HRV(sevenDayAverageMs: tenth($0.current), measured: days($0.days), usualMs: $0.baseline.map(tenth), usualRangeLowMs: $0.normalRange.map { tenth($0.lowerBound) },
                usualRangeHighMs: $0.normalRange.map { tenth($0.upperBound) }, usualFrom: $0.baselineDays.map(days), points: $0.points)
        }
        restingHeartRate = status.restingHeartRate.map {
            RestingHeartRate(threeDayAverageBpm: tenth($0.current), measured: days($0.days), usualBpm: $0.baseline.map(tenth), usualFrom: $0.baselineDays.map(days), points: $0.points)
        }
        sleep = status.sleep.map {
            Sleep(lastNightHours: tenth($0.current), threeNightAverageHours: $0.recentAverage.map(tenth), measured: days($0.days), usualHours: $0.baseline.map(tenth),
                  usualFrom: $0.baselineDays.map(days), points: $0.points)
        }
        missing = status.missing.map { Missing(input: $0.input.rawValue, needs: $0.needs) }
    }

    static func percentOff(_ level: RecoveryLevel) -> Int { Int(((1 - level.loadMultiplier) * 100).rounded()) }
}
