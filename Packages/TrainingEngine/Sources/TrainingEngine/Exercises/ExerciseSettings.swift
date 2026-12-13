import Foundation

/// Sets, a rep range and how many reps to leave in reserve on the last set.
public struct SetScheme: Codable, Sendable, Hashable {
    public let sets: Int
    public let reps: ClosedRange<Int>
    public let rir: Int

    public init(sets: Int, reps: ClosedRange<Int>, rir: Int) {
        self.sets = sets
        self.reps = reps
        self.rir = rir
    }

    /// The scheme with sets taken off for load management. Isolation work is left alone, and
    /// nothing is cut below two sets, or below what was asked for when that is fewer.
    public func reduced(by setReduction: Int, for role: ExerciseRole) -> SetScheme {
        guard role != .isolation, setReduction > 0 else { return self }
        return SetScheme(sets: max(min(2, sets), sets - setReduction), reps: reps, rir: rir)
    }
}

/// Whether a movement gets a warm-up ramp before its working sets.
public enum WarmUpRule: String, Codable, Sendable, CaseIterable, Hashable {
    /// By movement and equipment, as `WarmUp` works it out.
    case automatic
    case always
    case never
}

/// How often the athlete wants a movement to come up, against what the planner would do by itself.
public enum SuggestionLevel: String, Codable, Sendable, CaseIterable, Hashable {
    case more
    case normal
    case less
    /// Never picked by the generator, though it can still be swapped in by hand.
    case never
}

/// What the athlete has changed about a movement. Anything left nil follows the catalogue, the
/// equipment or the planner, so a default that improves later still reaches the movement.
///
/// What a movement is (its muscles, pattern, role and equipment) is not here: the generator
/// balances sessions on those, so they stay with the catalogue.
public struct ExerciseSettings: Codable, Sendable, Hashable {
    /// The smallest jump in load this movement can make at the athlete's gym.
    public var incrementKg: Double?
    /// The lightest it can be loaded: an empty bar, or a stack's first plate. Steps count up from it.
    public var minimumWeightKg: Double?
    /// Where to start with no history.
    public var startingWeightKg: Double?
    /// Sets and reps to use whichever slot the movement fills.
    public var scheme: SetScheme?
    public var restSeconds: Double?
    public var warmUp: WarmUpRule
    /// How readily the generator picks it and a swap offers it. Being in every session wins over it.
    public var suggestion: SuggestionLevel

    public init(
        incrementKg: Double? = nil,
        minimumWeightKg: Double? = nil,
        startingWeightKg: Double? = nil,
        scheme: SetScheme? = nil,
        restSeconds: Double? = nil,
        warmUp: WarmUpRule = .automatic,
        suggestion: SuggestionLevel = .normal
    ) {
        self.incrementKg = incrementKg
        self.minimumWeightKg = minimumWeightKg
        self.startingWeightKg = startingWeightKg
        self.scheme = scheme
        self.restSeconds = restSeconds
        self.warmUp = warmUp
        self.suggestion = suggestion
    }

    public static let standard = ExerciseSettings()

    /// Whether going from `other` to these settings changes the load a movement is prescribed.
    public func changesLoad(from other: ExerciseSettings) -> Bool {
        incrementKg != other.incrementKg || minimumWeightKg != other.minimumWeightKg
            || startingWeightKg != other.startingWeightKg || scheme != other.scheme
    }
}
