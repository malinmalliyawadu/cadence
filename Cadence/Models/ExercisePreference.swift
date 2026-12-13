import Foundation
import SwiftData
import TrainingEngine

/// What the athlete has changed about one movement, with a note for setting it up. Only movements
/// with something changed have a row; the rest follow the catalogue.
@Model
final class ExercisePreference {
    @Attribute(.unique) var exerciseID: String
    var incrementKg: Double?
    var minimumWeightKg: Double?
    var startingWeightKg: Double?
    // The athlete's own scheme: all four, or none when the planner decides.
    var sets: Int?
    var repLower: Int?
    var repUpper: Int?
    var targetRIR: Int?
    var restSeconds: Double?
    var warmUpRaw: String
    var suggestionRaw: String = SuggestionLevel.normal.rawValue
    /// Seat height, grip, pin: whatever makes the machine right. Shown on the movement in a session.
    var notes: String

    init(exerciseID: String) {
        self.exerciseID = exerciseID
        warmUpRaw = WarmUpRule.automatic.rawValue
        notes = ""
    }

    var settings: ExerciseSettings {
        get {
            var scheme: SetScheme?
            if let sets, let repLower, let repUpper, let targetRIR, repLower <= repUpper {
                scheme = SetScheme(sets: sets, reps: repLower...repUpper, rir: targetRIR)
            }
            return ExerciseSettings(
                incrementKg: incrementKg,
                minimumWeightKg: minimumWeightKg,
                startingWeightKg: startingWeightKg,
                scheme: scheme,
                restSeconds: restSeconds,
                warmUp: WarmUpRule(rawValue: warmUpRaw) ?? .automatic,
                suggestion: SuggestionLevel(rawValue: suggestionRaw) ?? .normal
            )
        }
        set {
            incrementKg = newValue.incrementKg
            minimumWeightKg = newValue.minimumWeightKg
            startingWeightKg = newValue.startingWeightKg
            sets = newValue.scheme?.sets
            repLower = newValue.scheme?.reps.lowerBound
            repUpper = newValue.scheme?.reps.upperBound
            targetRIR = newValue.scheme?.rir
            restSeconds = newValue.restSeconds
            warmUpRaw = newValue.warmUp.rawValue
            suggestionRaw = newValue.suggestion.rawValue
        }
    }

    /// Nothing left to remember, so the row can go.
    var isEmpty: Bool { settings == .standard && notes.isEmpty }
}

extension [ExercisePreference] {
    /// A movement as the athlete has set it up.
    func configured(_ exercise: Exercise) -> Exercise {
        exercise.configured(with: preference(for: exercise)?.settings)
    }

    func preference(for exercise: Exercise) -> ExercisePreference? {
        first { $0.exerciseID == exercise.id }
    }
}
