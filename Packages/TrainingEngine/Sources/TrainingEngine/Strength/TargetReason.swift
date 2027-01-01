import Foundation

/// Who or what chose a number.
public enum TargetSource: String, Codable, Sendable, Hashable {
    /// The slot the movement fills in the session.
    case slot
    /// The athlete's own sets and reps for the movement.
    case ownSettings = "own_settings"
    /// A scheme (Heavy, Pump) the athlete picked for this session.
    case preset
    /// The athlete, in this session.
    case athlete
    /// An edit that came through the athlete's server.
    case claude
    /// Chosen before Cadence kept reasons.
    case unknown
}

/// The places a strength session has to fill, in `WorkoutGenerator`'s order, and the two ways a movement comes on top.
public enum SlotName: String, Codable, Sendable, Hashable {
    case focusOpener = "focus_opener"
    case oppositeCompound = "opposite_compound"
    case focusSecond = "focus_second"
    case balance
    case focusIsolation = "focus_isolation"
    case finisher
    /// On top of the slots, with what its role gets in a slot of its own: always wanted, or added to this session.
    case addedByRole = "added_by_role"
}

/// Why a movement's sets, reps, reps in reserve and weight are what they are. Written when they are set and
/// kept beside them, never worked out afterwards: history has moved on by then.
public struct TargetReason: Codable, Sendable, Hashable {
    public struct Slot: Codable, Sendable, Hashable {
        public var name: SlotName
        /// What the slot calls for, before any sets come off for training load.
        public var scheme: SetScheme

        public init(name: SlotName, scheme: SetScheme) {
            self.name = name
            self.scheme = scheme
        }
    }

    public var slot: Slot?
    public var setsFrom: TargetSource
    public var repsFrom: TargetSource
    public var rirFrom: TargetSource
    /// Sets left out because training load is high.
    public var setsTakenOff: Int
    /// Nil when the weight was set before Cadence kept reasons.
    public var weight: WeightReason?

    public init(slot: Slot? = nil, schemeFrom source: TargetSource, setsTakenOff: Int = 0, weight: WeightReason? = nil) {
        self.slot = slot
        setsFrom = source
        repsFrom = source
        rirFrom = source
        self.setsTakenOff = setsTakenOff
        self.weight = weight
    }

    /// For a movement planned before Cadence kept reasons, so that what changes from now on can still say why.
    public static let unknown = TargetReason(schemeFrom: .unknown)

    /// The sets and reps now all come from one place.
    public mutating func takeScheme(from source: TargetSource, setsTakenOff: Int = 0) {
        setsFrom = source
        repsFrom = source
        rirFrom = source
        self.setsTakenOff = setsTakenOff
    }
}

/// Why a working weight is what it is.
public struct WeightReason: Codable, Sendable, Hashable {
    public enum Source: String, Codable, Sendable, Hashable {
        case progression
        case deload
        /// The starting weight the athlete set for the movement.
        case ownStartingWeight = "own_starting_weight"
        /// The catalogue's starting weight.
        case defaultStartingWeight = "default_starting_weight"
        /// Nothing logged and no starting weight, so there is no weight.
        case noHistory = "no_history"
        /// Worked out for a scheme the athlete picked for this session.
        case preset
        case claude
    }

    public enum Rule: String, Codable, Sendable, Hashable {
        case firstTime = "first_time"
        case deloadAfterStall = "deload_after_stall"
        case resumeAfterDeload = "resume_after_deload"
        case newRepRange = "new_rep_range"
        case easierThanTarget = "easier_than_target"
        case topOfRange = "top_of_range"
        case harderThanTarget = "harder_than_target"
        case onTarget = "on_target"
        case fromEstimatedMax = "from_estimated_max"
        case askedFor = "asked_for"
    }

    /// The session the weight was worked out from.
    public struct BasedOn: Codable, Sendable, Hashable {
        public var date: Date
        public var sets: [PerformedSet]
        public var targetReps: ClosedRange<Int>
        public var targetRIR: Int
        public var wasDeload: Bool
        /// No set was rated, so the last one is taken to have landed on the target.
        public var isRIRAssumed: Bool

        public init(_ entry: ExerciseHistoryEntry) {
            date = entry.date
            sets = entry.workingSets
            targetReps = entry.targetReps
            targetRIR = entry.targetRIR
            wasDeload = entry.isDeload
            isRIRAssumed = entry.workingSets.allSatisfy { $0.rir == nil }
        }

        public var heaviestKg: Double? { sets.map(\.weightKg).max() }
    }

    /// Weight taken off what was earned. Only there when the weight did come down.
    public struct Cut: Codable, Sendable, Hashable {
        public enum Cause: String, Codable, Sendable, Hashable {
            case recovery
            case trainingLoad = "training_load"
        }
        public var cause: Cause
        /// What the rule takes off. Rounding to what can be loaded, and the cap on one session's step, can make it less.
        public var percent: Int
        public var fromKg: Double
        public var toKg: Double
        /// What was off, for recovery.
        public var detail: String?

        public init(cause: Cause, percent: Int, fromKg: Double, toKg: Double, detail: String? = nil) {
            self.cause = cause
            self.percent = percent
            self.fromKg = fromKg
            self.toKg = toKg
            self.detail = detail
        }
    }

    public var source: Source
    public var rule: Rule
    public var basedOn: BasedOn?
    /// The estimated one-rep max worked from, bodyweight included for bodyweight movements.
    public var oneRepMaxKg: Double?
    /// The session that estimate is from. Around a deload it is not always the last one.
    public var oneRepMaxDate: Date?
    /// The weight before any cut. Nil when there is no weight, or it was asked for.
    public var earnedKg: Double?
    /// In the order they apply: training load, then recovery where it asks for more.
    public var cuts: [Cut]
    /// The edit that asked for this weight.
    public var editID: UUID?

    public init(source: Source, rule: Rule, basis: ProgressionBasis? = nil, earnedKg: Double? = nil, cuts: [Cut] = [], editID: UUID? = nil) {
        self.source = source
        self.rule = rule
        basedOn = basis.map { BasedOn($0.last) }
        oneRepMaxKg = basis?.oneRepMax
        oneRepMaxDate = basis?.oneRepMaxDate
        self.earnedKg = earnedKg
        self.cuts = cuts
        self.editID = editID
    }

    public static func claude(editID: UUID) -> WeightReason { WeightReason(source: .claude, rule: .askedFor, editID: editID) }
}
