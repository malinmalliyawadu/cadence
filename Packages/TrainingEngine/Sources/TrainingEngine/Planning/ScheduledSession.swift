import Foundation

/// A saved session from today on, as the schedule sent to the athlete's server and the edit rules read it.
public struct ScheduledSession: Codable, Sendable, Hashable, Identifiable {
    public enum Status: String, Codable, Sendable {
        case planned, inProgress = "in_progress", completed, skipped
    }

    public struct SetByHand: Codable, Sendable, Hashable {
        /// From 0.
        public var index: Int
        public var weightKg: Double
        public var reps: Int

        public init(index: Int, weightKg: Double, reps: Int) {
            self.index = index
            self.weightKg = weightKg
            self.reps = reps
        }
    }

    public struct Lift: Codable, Sendable, Hashable {
        public var exerciseID: String
        public var sets: Int
        public var repLower: Int
        public var repUpper: Int
        public var rir: Int
        public var weightKg: Double?
        /// The weight was asked for, so recovery does not change it.
        public var isWeightFixed: Bool
        /// Sets the athlete planned themselves.
        public var setsByHand: [SetByHand]
        /// Why the targets are what they are. Nil when they were set before Cadence kept reasons.
        public var reason: TargetReason?

        public init(exerciseID: String, sets: Int, reps: ClosedRange<Int>, rir: Int, weightKg: Double?, isWeightFixed: Bool = false, setsByHand: [SetByHand] = [], reason: TargetReason? = nil) {
            self.exerciseID = exerciseID
            self.sets = sets
            repLower = reps.lowerBound
            repUpper = reps.upperBound
            self.rir = rir
            self.weightKg = weightKg
            self.isWeightFixed = isWeightFixed
            self.setsByHand = setsByHand
            self.reason = reason
        }
    }

    public var id: UUID
    public var date: Date
    public var modality: Modality
    public var title: String
    public var status: Status
    public var minutes: Double
    public var half: BodyHalf?
    public var focus: FocusArea?
    public var runKind: RunKind?
    public var workout: QualityWorkout?
    /// In order.
    public var lifts: [Lift]
    /// Why a run is the type and length it is. Nil when it was planned before Cadence kept reasons.
    public var runReason: RunReason?
    /// What today's recovery takes off the lifts it may change. 0 when nothing.
    public var recoveryPercentOff = 0

    public init(id: UUID, date: Date, modality: Modality, title: String, status: Status = .planned, minutes: Double, half: BodyHalf? = nil, focus: FocusArea? = nil,
                runKind: RunKind? = nil, workout: QualityWorkout? = nil, lifts: [Lift] = [], runReason: RunReason? = nil, recoveryPercentOff: Int = 0) {
        self.id = id
        self.date = date
        self.modality = modality
        self.title = title
        self.status = status
        self.minutes = minutes
        self.half = half
        self.focus = focus
        self.runKind = runKind
        self.workout = workout
        self.lifts = lifts
        self.runReason = runReason
        self.recoveryPercentOff = recoveryPercentOff
    }

    /// Changes whenever the athlete changes the session. Worked out from what the session is, so nothing
    /// that edits one can forget to move it on. Weights Cadence works out are left out: recovery and
    /// progression move those by themselves, and that is not the athlete changing their mind. So are the reasons.
    public func version(calendar: Calendar) -> String {
        func text(_ value: Any?) -> String { value.map { "\($0)" } ?? "-" }
        var parts = [ScheduleDay.string(date, in: calendar), modality.rawValue, status.rawValue, text(half?.rawValue), text(focus?.rawValue), text(runKind?.rawValue), text(workout?.rawValue)]
        if modality != .strength { parts.append(text(Int(minutes.rounded()))) }
        for lift in lifts {
            parts.append("\(lift.exerciseID):\(lift.sets)x\(lift.repLower)-\(lift.repUpper)@\(lift.rir)")
            if lift.isWeightFixed { parts.append(text(lift.weightKg)) }
            parts += lift.setsByHand.sorted { $0.index < $1.index }.map { "\($0.index)=\($0.weightKg)x\($0.reps)" }
        }
        return ServerSync.fingerprint(of: Data(parts.joined(separator: "|").utf8))
    }
}

/// Days as the server writes them, 2026-12-31, on the athlete's calendar. Never worked out by adding
/// 24 hours, which goes wrong the day the clocks change.
public enum ScheduleDay {
    public static func string(_ date: Date, in calendar: Calendar) -> String {
        let parts = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
    }

    /// The start of a day, or nil when there is no such day.
    public static func date(_ text: String, in calendar: Calendar) -> Date? {
        let parts = text.split(separator: "-", omittingEmptySubsequences: false).map { Int($0) }
        guard parts.count == 3, let year = parts[0], let month = parts[1], let day = parts[2],
              let date = calendar.date(from: DateComponents(year: year, month: month, day: day)), string(date, in: calendar) == text else { return nil }
        return calendar.startOfDay(for: date)
    }
}
