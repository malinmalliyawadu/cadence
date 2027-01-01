import Foundation
import Testing
@testable import TrainingEngine

@Suite("Exercise settings")
struct ExerciseSettingsTests {
    let press = ExerciseLibrary.exercise(id: "hs-chest-press")!
    let curl = ExerciseLibrary.exercise(id: "db-curl")!

    func entry(_ id: String, weight: Double, reps: Int, rir: Int, targetReps: ClosedRange<Int> = 6...8, targetRIR: Int = 2) -> ExerciseHistoryEntry {
        ExerciseHistoryEntry(exerciseID: id, date: .now.addingTimeInterval(-7 * 86_400), targetReps: targetReps, targetRIR: targetRIR,
                             sets: Array(repeating: PerformedSet(weightKg: weight, reps: reps, rir: rir), count: 3))
    }

    @Test("With nothing changed, every movement follows the catalogue", arguments: ExerciseLibrary.all)
    func defaults(exercise: Exercise) {
        #expect(exercise.configured(with: nil) == exercise)
        #expect(exercise.incrementKg == exercise.equipment.incrementKg)
        #expect(exercise.minimumWeightKg == 0)
        #expect(exercise.startingWeightKg == exercise.defaultStartingWeightKg)
        #expect(exercise.loadable(-5) == 0)
    }

    @Test("Loads step up from the lightest weight")
    func loadable() {
        let stack = press.configured(with: ExerciseSettings(incrementKg: 5, minimumWeightKg: 7))
        #expect(stack.loadable(3) == 7)
        #expect(stack.loadable(11.9) == 7)
        #expect(stack.loadable(12) == 12)
        #expect(stack.loadable(30) == 27)
    }

    @Test("Steps binary cannot hold exactly land on every step", arguments: [0.1, 0.3, 1.1, 2.3, 4.6])
    func awkwardSteps(step: Double) {
        let movement = press.configured(with: ExerciseSettings(incrementKg: step))
        for count in 1...100 {
            let weight = (Double(count) * step * 1000).rounded() / 1000
            #expect(movement.loadable(weight) == weight)
        }
    }

    @Test("Progression moves in the movement's own steps, two at most")
    func progressionSteps() {
        let history = [entry(press.id, weight: 40, reps: 8, rir: 5)]
        let micro = Progression.nextLoad(for: press.configured(with: ExerciseSettings(incrementKg: 1.25)), history: history, repRange: 6...8, targetRIR: 2)
        #expect(micro.weightKg == 42.5)
        let coarse = Progression.nextLoad(for: press.configured(with: ExerciseSettings(incrementKg: 5)), history: history, repRange: 6...8, targetRIR: 2)
        #expect(coarse.weightKg == 50 || coarse.weightKg == 45)
        #expect(coarse.weightKg!.truncatingRemainder(dividingBy: 5) == 0)
    }

    @Test("A load never goes under the lightest weight, even on a bad day")
    func minimum() {
        let bar = press.configured(with: ExerciseSettings(minimumWeightKg: 20))
        let result = Progression.nextLoad(for: bar, history: [entry(press.id, weight: 20, reps: 3, rir: 0)], repRange: 6...8, targetRIR: 2)
        #expect(result.weightKg == 20)
    }

    @Test("The starting weight is the athlete's, and applies only without history")
    func startingWeight() {
        let movement = press.configured(with: ExerciseSettings(startingWeightKg: 35))
        #expect(Progression.nextLoad(for: movement, history: [], repRange: 6...8, targetRIR: 2).weightKg == 35)
        #expect(Progression.nextLoad(for: movement, history: [entry(press.id, weight: 60, reps: 7, rir: 2)], repRange: 6...8, targetRIR: 2).weightKg == 60)
    }

    @Test("A new rep range of the athlete's own takes its load from the estimated max, not two steps at a time")
    func newRepRange() {
        let scheme = SetScheme(sets: 3, reps: 15...20, rir: 2)
        let movement = press.configured(with: ExerciseSettings(scheme: scheme))
        let history = [entry(press.id, weight: 100, reps: 6, rir: 2)]
        let result = Progression.nextLoad(for: movement, history: history, repRange: scheme.reps, targetRIR: scheme.rir)
        // 126.7 kg estimated max, over 1 + 17/30.
        #expect(result.weightKg == 80)
        #expect(result.decision == .reduce)

        // Once it has been trained in that range, it progresses as anything else does.
        let after = [entry(press.id, weight: 80, reps: 15, rir: 2, targetReps: 15...20)]
        #expect(Progression.nextLoad(for: movement, history: after, repRange: scheme.reps, targetRIR: scheme.rir).decision == .hold)
    }

    @Test("Warm-up rules override what the movement would get, and ramp onto loadable weights")
    func warmUps() {
        #expect(WarmUp.sets(for: press.configured(with: ExerciseSettings(warmUp: .never)), workingWeightKg: 60).isEmpty)
        #expect(WarmUp.sets(for: curl, workingWeightKg: 20).isEmpty)
        #expect(WarmUp.sets(for: curl.configured(with: ExerciseSettings(warmUp: .always)), workingWeightKg: 20) == [WarmUpSet(weightKg: 12, reps: 8)])
        // 60% of 30 is under the bar, so the bar is the warm-up; at the bar itself there is none.
        let bar = press.configured(with: ExerciseSettings(minimumWeightKg: 20))
        #expect(WarmUp.sets(for: bar, workingWeightKg: 30) == [WarmUpSet(weightKg: 20, reps: 8)])
        #expect(WarmUp.sets(for: bar, workingWeightKg: 20).isEmpty)
    }

    @Test("Rest is the athlete's when set, in the clock and in the session's minutes")
    func rest() {
        let movement = press.configured(with: ExerciseSettings(restSeconds: 240))
        #expect(RestInterval.seconds(for: movement, repRange: 6...8) == 240)
        #expect(RestInterval.seconds(for: press, repRange: 6...8) == 150)
        func minutes(_ exercise: Exercise) -> Double {
            ExercisePrescription(exercise: exercise, sets: 3, repRange: 6...8, targetRIR: 2, weightKg: 60, isFocus: false, rationale: "").estimatedMinutes
        }
        #expect(abs(minutes(movement) - minutes(press) - 4.5) < 0.001)
    }

    @Test("Load management takes sets off, never below two or below what was asked for")
    func reducedScheme() {
        func sets(_ count: Int, by reduction: Int, _ role: ExerciseRole = .compound) -> Int {
            SetScheme(sets: count, reps: 6...8, rir: 2).reduced(by: reduction, for: role).sets
        }
        #expect(sets(4, by: 1) == 3)
        #expect(sets(3, by: 2) == 2)
        #expect(sets(1, by: 1) == 1)
        #expect(sets(3, by: 1, .isolation) == 3)
    }

    @Test("A movement's own sets and reps hold in whichever slot it fills, and the slot's are kept beside them")
    func schemeInSession() throws {
        let opener = WorkoutGenerator.generate(StrengthSessionRequest(half: .upper, focus: .chest)).prescriptions[0]
        let own = SetScheme(sets: 5, reps: 3...5, rir: 1)
        let session = WorkoutGenerator.generate(StrengthSessionRequest(half: .upper, focus: .chest, settings: [opener.exercise.id: ExerciseSettings(scheme: own)]))
        let changed = session.prescriptions[0]
        #expect(changed.exercise.id == opener.exercise.id)
        #expect(changed.sets == 5 && changed.repRange == 3...5 && changed.targetRIR == 1)
        #expect(changed.plannerScheme == WorkoutGenerator.openerScheme)
        #expect(Array(session.prescriptions.dropFirst()) == Array(WorkoutGenerator.generate(StrengthSessionRequest(half: .upper, focus: .chest)).prescriptions.dropFirst()))
    }

    @Test("An excluded movement is never picked, and the session is still six movements", arguments: FocusArea.allCases)
    func excluded(focus: FocusArea) {
        let plain = WorkoutGenerator.generate(StrengthSessionRequest(half: focus.half, focus: focus))
        for id in plain.prescriptions.map(\.exercise.id) {
            let session = WorkoutGenerator.generate(StrengthSessionRequest(half: focus.half, focus: focus, settings: [id: ExerciseSettings(suggestion: .never)]))
            #expect(!session.prescriptions.contains { $0.exercise.id == id })
            #expect(session.prescriptions.count == 6)
        }
    }

    @Test("Suggesting a movement more brings it into sessions it would have missed", arguments: FocusArea.allCases)
    func suggestedMore(focus: FocusArea) throws {
        let request = StrengthSessionRequest(half: focus.half, focus: focus)
        let plain = Set(WorkoutGenerator.generate(request).prescriptions.map(\.exercise.id))
        let missed = try #require(ExerciseLibrary.exercises(for: focus.half).first {
            !plain.contains($0.id) && focus.muscles.contains($0.primary) && $0.role == .compound
        })
        var asked = request
        asked.settings = [missed.id: ExerciseSettings(suggestion: .more)]
        let session = WorkoutGenerator.generate(asked)
        #expect(session.prescriptions.first?.exercise.id == missed.id, "a focus compound asked for more of opens the session")
        #expect(session.prescriptions.count == 6)
    }

    @Test("Suggesting a movement less keeps it out while something else fits, however familiar it is", arguments: FocusArea.allCases)
    func suggestedLess(focus: FocusArea) {
        let opener = WorkoutGenerator.generate(StrengthSessionRequest(half: focus.half, focus: focus)).prescriptions[0].exercise
        let history = (1...20).map { week in
            ExerciseHistoryEntry(exerciseID: opener.id, date: .now.addingTimeInterval(-Double(week) * 7 * 86_400), targetReps: 5...8, targetRIR: 2,
                                 sets: [PerformedSet(weightKg: 50, reps: 6, rir: 2)])
        }
        let session = WorkoutGenerator.generate(StrengthSessionRequest(half: focus.half, focus: focus, history: history, settings: [opener.id: ExerciseSettings(suggestion: .less)]))
        #expect(session.prescriptions.first?.exercise.id != opener.id)
    }

    @Test("A movement suggested less is still picked when nothing else can do the job")
    func suggestedLessAsLastResort() {
        let session = WorkoutGenerator.generate(StrengthSessionRequest(half: .lower, focus: .quads, settings: ["leg-extension": ExerciseSettings(suggestion: .less)]))
        #expect(session.prescriptions.contains { $0.exercise.id == "leg-extension" })
    }

    @Test("An accessory suggested more still rotates out after the session it was in")
    func suggestedMoreRotates() throws {
        let settings = ["cable-curl": ExerciseSettings(suggestion: .more)]
        let first = WorkoutGenerator.generate(StrengthSessionRequest(half: .upper, focus: .arms, settings: settings))
        #expect(first.prescriptions.contains { $0.exercise.id == "cable-curl" })
        let second = WorkoutGenerator.generate(StrengthSessionRequest(half: .upper, focus: .arms, recentExerciseIDs: ["cable-curl"], settings: settings))
        #expect(!second.prescriptions.contains { $0.exercise.id == "cable-curl" })
    }

    @Test("Swaps offer what is suggested more sooner and what is suggested less later")
    func swapSuggestion() throws {
        func position(_ level: SuggestionLevel) throws -> Int {
            let options = SwapRanking.options(replacing: press, focus: .chest, settings: ["smith-bench": ExerciseSettings(suggestion: level)])
            return try #require(options.firstIndex { $0.id == "smith-bench" })
        }
        #expect(try position(.more) == 0)
        #expect(try position(.less) > position(.normal))
        #expect(try position(.never) > position(.less))
    }

    @Test("Being in every session wins over never being suggested, and added movements take their settings too")
    func addedSettings() {
        let settings = ExerciseSettings(incrementKg: 1, startingWeightKg: 13, suggestion: .never)
        let session = WorkoutGenerator.generate(StrengthSessionRequest(half: .upper, focus: .chest, alwaysIncluded: ["wrist-curl"], settings: ["wrist-curl": settings]))
        #expect(session.prescriptions.filter { $0.exercise.id == "wrist-curl" }.map(\.weightKg) == [13])
    }

    @Test("Excluded movements can still be swapped in, after everything else")
    func swapOrder() {
        let best = SwapRanking.options(replacing: press, focus: .chest).first!
        let options = SwapRanking.options(replacing: press, focus: .chest, settings: [best.id: ExerciseSettings(suggestion: .never)])
        #expect(options.last?.id == best.id)
        #expect(options.last?.reason == "Never suggested")
    }

    @Test("Only settings that bear on the load call for a new prescription")
    func changesLoad() {
        #expect(!ExerciseSettings(restSeconds: 90, warmUp: .never, suggestion: .never).changesLoad(from: .standard))
        #expect(ExerciseSettings(incrementKg: 1).changesLoad(from: .standard))
        #expect(ExerciseSettings(minimumWeightKg: 20).changesLoad(from: .standard))
        #expect(ExerciseSettings(startingWeightKg: 20).changesLoad(from: .standard))
        #expect(ExerciseSettings(scheme: SetScheme(sets: 3, reps: 8...12, rir: 2)).changesLoad(from: .standard))
    }

    /// Three flat weeks at 100 kg for 8 with 2 in reserve: an estimated max of 133.3 kg that has stalled.
    var stall: [ExerciseHistoryEntry] {
        (2...4).map { weeks in
            var week = entry(press.id, weight: 100, reps: 8, rir: 2)
            week.date = .now.addingTimeInterval(-Double(weeks) * 7 * 86_400)
            return week
        }
    }

    @Test("A deload, and the session back from it, land on the movement's own steps")
    func deloadSteps() {
        let stack = press.configured(with: ExerciseSettings(incrementKg: 5, minimumWeightKg: 7))
        let deload = Progression.nextLoad(for: stack, history: stall, repRange: 6...8, targetRIR: 2)
        #expect(deload.decision == .deload)
        // 94.7 kg is 10% off, and the stack goes 7, 12 ... 92, 97.
        #expect(deload.weightKg == 92)
        let heavy = Progression.load(for: stack, history: stall, reps: 4, rir: 2)
        #expect(heavy?.weightKg == 97 && heavy?.isDeload == true && heavy?.reason.source == .deload)

        var light = entry(press.id, weight: 92, reps: 6, rir: 4)
        light.isDeload = true
        let back = Progression.nextLoad(for: stack, history: stall + [light], repRange: 6...8, targetRIR: 2)
        #expect(back.decision == .resume)
        #expect(back.weightKg == 102)
    }

    @Test("A new rep range straight after a deload works from before it, not from the light session")
    func newRepRangeAfterDeload() {
        let scheme = SetScheme(sets: 3, reps: 15...20, rir: 2)
        var light = entry(press.id, weight: 90, reps: 6, rir: 2)
        light.isDeload = true
        let result = Progression.nextLoad(for: press.configured(with: ExerciseSettings(incrementKg: 1, scheme: scheme)), history: stall + [light], repRange: scheme.reps, targetRIR: scheme.rir)
        // 133.3 over 1 + 17/30. From the deload's own 114 it would be 72.
        #expect(result.weightKg == 85)
    }

    @Test("A stalled movement with its own sets and reps is still planned, and remembered, as a deload")
    func deloadWithOwnScheme() throws {
        let scheme = SetScheme(sets: 5, reps: 10...12, rir: 1)
        let session = WorkoutGenerator.generate(StrengthSessionRequest(half: .upper, focus: .chest, history: stall, alwaysIncluded: [press.id], settings: [press.id: ExerciseSettings(scheme: scheme)]))
        let planned = try #require(session.prescriptions.first { $0.exercise.id == press.id })
        #expect(planned.isDeload)
        #expect(planned.repRange == scheme.reps)
        #expect(planned.plannerScheme != scheme)
    }
}
