import Foundation

/// A set and rep scheme the athlete can switch a movement to for one session, to keep training
/// fresh. Progression reads the final set's actual weight, reps and RIR, so next week's
/// prescription is sound whatever scheme was used this week.
public struct SchemePreset: Sendable, Hashable, Identifiable {
    public let name: String
    public let sets: Int
    public let reps: ClosedRange<Int>
    /// Roles the scheme makes sense for: five heavy sets of lateral raises does not.
    public let roles: Set<ExerciseRole>

    public var id: String { name }

    public static let all: [SchemePreset] = [
        SchemePreset(name: "Heavy", sets: 5, reps: 4...6, roles: [.compound, .accessory]),
        SchemePreset(name: "Strength", sets: 4, reps: 6...8, roles: [.compound, .accessory]),
        SchemePreset(name: "Hypertrophy", sets: 3, reps: 8...12, roles: [.compound, .accessory, .isolation]),
        SchemePreset(name: "Volume", sets: 4, reps: 12...15, roles: [.accessory, .isolation]),
        SchemePreset(name: "Pump", sets: 2, reps: 15...20, roles: [.isolation]),
    ]

    public static func presets(for role: ExerciseRole) -> [SchemePreset] {
        all.filter { $0.roles.contains(role) }
    }
}

/// The working weight for a scheme picked for one session.
public struct SchemeLoad: Sendable, Hashable {
    public let weightKg: Double
    /// The movement is due a deload, so the weight is 10% under where the athlete stalled.
    public let isDeload: Bool
    public let reason: WeightReason
}

extension Progression {
    /// The working weight for a scheme the athlete picked this session, straight from the estimated
    /// one-rep max progression works from (`basis`). Unlike `nextLoad` there is no step cap: moving
    /// from eights to fives is a deliberate change of rep range, not a jump in fitness. A movement due
    /// a deload stays 10% lighter whatever the scheme. `nil` without history.
    public static func load(
        for exercise: Exercise,
        history: [ExerciseHistoryEntry],
        reps: Int,
        rir: Int,
        bodyweightKg: Double = 0
    ) -> SchemeLoad? {
        guard let basis = basis(for: exercise, history: history, bodyweightKg: bodyweightKg) else { return nil }
        let base = exercise.equipment == .bodyweight ? max(0, bodyweightKg) : 0
        let isDeload = basis.state == .stalled
        let total = load(forOneRepMax: basis.oneRepMax * (isDeload ? 0.9 : 1), reps: reps, rir: rir)
        let weight = exercise.loadable(total - base)
        return SchemeLoad(weightKg: weight, isDeload: isDeload,
                          reason: WeightReason(source: isDeload ? .deload : .preset, rule: isDeload ? .deloadAfterStall : .fromEstimatedMax, basis: basis, earnedKg: weight))
    }
}
