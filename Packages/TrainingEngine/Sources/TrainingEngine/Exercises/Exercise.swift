import Foundation

public enum MuscleGroup: String, Codable, Sendable, CaseIterable, Hashable {
    case chest, back, shoulders, biceps, triceps, forearms
    case quads, hamstrings, glutes, calves, core

    public var half: BodyHalf {
        switch self {
        case .chest, .back, .shoulders, .biceps, .triceps, .forearms: .upper
        case .quads, .hamstrings, .glutes, .calves, .core: .lower
        }
    }

    public var displayName: String { rawValue.capitalized }
}

public enum MovementPattern: String, Codable, Sendable, CaseIterable, Hashable {
    case horizontalPush, horizontalPull, verticalPush, verticalPull
    case squat, hinge, lunge, hipExtension, kneeFlexion, kneeExtension
    case elbowFlexion, elbowExtension, lateralRaise, wristFlexion
    case calfRaise, coreBrace
}

public enum Equipment: String, Codable, Sendable, CaseIterable, Hashable {
    case barbell, dumbbell, cable, machine, bodyweight, kettlebell, smith

    /// Smallest sensible jump in load for this equipment, in kilograms. A movement's own step is
    /// `Exercise.incrementKg`, which the athlete can change.
    public var incrementKg: Double {
        switch self {
        case .barbell: 2.5
        case .dumbbell: 2.0      // per hand, so 1 kg plates each side
        case .cable, .machine: 2.5
        case .smith: 2.5
        case .kettlebell: 4.0
        case .bodyweight: 2.5    // added weight via belt or vest
        }
    }
}

/// How much of the session an exercise carries.
public enum ExerciseRole: String, Codable, Sendable, CaseIterable, Hashable {
    case compound     // multi-joint, heavy, first in the session
    case accessory    // multi-joint but lighter or unilateral
    case isolation    // single joint, pump work
}

public struct Exercise: Codable, Sendable, Hashable, Identifiable {
    public let id: String
    public let name: String
    public let pattern: MovementPattern
    public let primary: MuscleGroup
    public let secondary: [MuscleGroup]
    public let equipment: Equipment
    public let role: ExerciseRole
    public let unilateral: Bool
    /// The catalogue's conservative load for an athlete with no history on this movement, in kilograms.
    public let defaultStartingWeightKg: Double
    /// Seconds for one rep at working tempo, used to estimate session duration.
    public let secondsPerRep: Double
    /// What the athlete has changed about the movement. The catalogue's own movements have none.
    public private(set) var settings = ExerciseSettings.standard

    public init(
        id: String,
        name: String,
        pattern: MovementPattern,
        primary: MuscleGroup,
        secondary: [MuscleGroup] = [],
        equipment: Equipment,
        role: ExerciseRole,
        unilateral: Bool = false,
        startingWeightKg: Double,
        secondsPerRep: Double = 3
    ) {
        self.id = id
        self.name = name
        self.pattern = pattern
        self.primary = primary
        self.secondary = secondary
        self.equipment = equipment
        self.role = role
        self.unilateral = unilateral
        defaultStartingWeightKg = startingWeightKg
        self.secondsPerRep = secondsPerRep
    }

    public var half: BodyHalf { primary.half }
    public var muscles: [MuscleGroup] { [primary] + secondary }

    public func trains(_ group: MuscleGroup) -> Bool { muscles.contains(group) }

    // MARK: As the athlete has set it up

    /// The movement with the athlete's settings, or as the catalogue has it when there are none.
    public func configured(with settings: ExerciseSettings?) -> Exercise {
        var copy = self
        copy.settings = settings ?? .standard
        return copy
    }

    /// The jump between one load and the next, in kilograms.
    public var incrementKg: Double { settings.incrementKg ?? equipment.incrementKg }

    /// The lightest load that can be set up, in kilograms.
    public var minimumWeightKg: Double { settings.minimumWeightKg ?? 0 }

    /// Load for an athlete with no history on this movement, in kilograms.
    public var startingWeightKg: Double { settings.startingWeightKg ?? defaultStartingWeightKg }

    /// The load closest to `weight` that can be set up, the lighter of two as close.
    public func nearestLoadable(_ weight: Double) -> Double {
        let under = loadable(weight)
        guard weight > under else { return under }
        let over = loadable(under + incrementKg)
        return over - weight < weight - under ? over : under
    }

    /// The heaviest load at or under `weight` that can be set up: whole steps up from the lightest.
    public func loadable(_ weight: Double) -> Double {
        guard weight > minimumWeightKg else { return minimumWeightKg }
        let load = minimumWeightKg + roundToIncrement(weight - minimumWeightKg, increment: incrementKg)
        return (load * 1000).rounded() / 1000
    }
}
