import SwiftData
import SwiftUI
import TrainingEngine

/// Everything the athlete can change about one movement: how often it is suggested, the weights it can
/// be loaded at, its sets and reps, rest, warm-up, and a note. Nothing changes until Save, since
/// saving also brings the sessions still to come into line.
struct ExerciseSettingsSheet: View {
    let exercise: Exercise
    @Environment(\.modelContext) private var context
    @Environment(PlanCoordinator.self) private var coordinator

    var body: some View {
        let preferences = (try? context.fetch(FetchDescriptor<ExercisePreference>())) ?? []
        let preference = preferences.preference(for: exercise)
        NavigationStack {
            ExerciseSettingsForm(draft: ExerciseSettingsDraft(
                exercise: exercise,
                settings: preference?.settings ?? .standard,
                notes: preference?.notes ?? "",
                inEverySession: coordinator.profile(in: context).alwaysIncluded(for: exercise.half).contains(exercise.id)
            ), lastWeightKg: coordinator.lastLoggedWeight(exercise, in: context))
        }
        .presentationBackground(Palette.canvas)
    }
}

/// How often a movement comes up: a level the planner weighs, or in every session of its half.
private enum Placement: Hashable {
    case suggested(SuggestionLevel), everySession
}

/// The form's values while they are being edited. Weights are text, as typed; empty follows the default.
private struct ExerciseSettingsDraft: Equatable {
    let exercise: Exercise
    var placement: Placement
    var step: String
    var lightest: String
    var starting: String
    var usesOwnScheme: Bool
    var sets: Int
    var repLower: Int
    var repUpper: Int
    var rir: Int
    var restSeconds: Double?
    var warmUp: WarmUpRule
    var notes: String

    init(exercise: Exercise, settings: ExerciseSettings, notes: String, inEverySession: Bool) {
        self.exercise = exercise
        placement = inEverySession ? .everySession : .suggested(settings.suggestion)
        step = settings.incrementKg.map(Format.kg) ?? ""
        lightest = settings.minimumWeightKg.map(Format.kg) ?? ""
        starting = settings.startingWeightKg.map(Format.kg) ?? ""
        usesOwnScheme = settings.scheme != nil
        let scheme = settings.scheme ?? WorkoutGenerator.addedScheme(for: exercise.role)
        sets = scheme.sets
        repLower = scheme.reps.lowerBound
        repUpper = scheme.reps.upperBound
        rir = scheme.rir
        restSeconds = settings.restSeconds
        warmUp = settings.warmUp
        self.notes = notes
    }

    static let stepRange = 0.1...50.0
    static let weightRange = 0.0...500.0

    /// A typed weight, or nil when it is empty or not one that can be used.
    private func weight(_ text: String, in range: ClosedRange<Double>) -> Double? {
        Double(text.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: ",", with: ".")).flatMap { range.contains($0) ? $0 : nil }
    }

    /// Why the form cannot be saved, or nil when it can.
    var problem: String? {
        if !step.isEmpty, weight(step, in: Self.stepRange) == nil { return "A weight step is between 0.1 and 50 kg." }
        if !lightest.isEmpty, weight(lightest, in: Self.weightRange) == nil { return "The lightest weight is between 0 and 500 kg." }
        if !starting.isEmpty, weight(starting, in: Self.weightRange) == nil { return "A starting weight is between 0 and 500 kg." }
        return nil
    }

    /// A value typed the same as the default is the default.
    var settings: ExerciseSettings {
        let suggestion: SuggestionLevel = if case .suggested(let level) = placement { level } else { .normal }
        func changed(_ value: Double?, from standard: Double) -> Double? { value == standard ? nil : value }
        return ExerciseSettings(
            incrementKg: changed(weight(step, in: Self.stepRange), from: exercise.equipment.incrementKg),
            minimumWeightKg: changed(weight(lightest, in: Self.weightRange), from: 0),
            startingWeightKg: changed(weight(starting, in: Self.weightRange), from: exercise.defaultStartingWeightKg),
            scheme: usesOwnScheme ? scheme : nil,
            restSeconds: restSeconds,
            warmUp: warmUp,
            suggestion: suggestion
        )
    }

    var scheme: SetScheme { SetScheme(sets: sets, reps: repLower...max(repLower, repUpper), rir: rir) }

    var isStandard: Bool {
        settings == .standard && placement == .suggested(.normal) && notes.isEmpty && step.isEmpty && lightest.isEmpty && starting.isEmpty
    }
}

private struct ExerciseSettingsForm: View {
    @State private var draft: ExerciseSettingsDraft
    private let original: ExerciseSettingsDraft
    /// Nil until the movement is logged. After that its loads come from what was lifted, so a
    /// starting weight has no say and is not asked for.
    let lastWeightKg: Double?
    @Environment(\.modelContext) private var context
    @Environment(PlanCoordinator.self) private var coordinator
    @Environment(\.dismiss) private var dismiss
    @FocusState private var field: Field?

    private enum Field { case note, step, lightest, starting }

    init(draft: ExerciseSettingsDraft, lastWeightKg: Double?) {
        _draft = State(initialValue: draft)
        original = draft
        self.lastWeightKg = lastWeightKg
    }

    private static let rests: [Double] = [30, 45, 60, 75, 90, 105, 120, 135, 150, 180, 210, 240, 300]

    private var exercise: Exercise { draft.exercise }
    private var half: String { exercise.half.displayName.lowercased() }

    var body: some View {
        ScrollViewReader { proxy in
            Form {
                Group {
                    Section {
                        HStack(spacing: 12) {
                            MovementThumbnail(exercise: exercise, size: 52)
                            VStack(alignment: .leading, spacing: 4) {
                                Text(exercise.name).font(.rowTitle).foregroundStyle(Palette.ink)
                                Text("\(exercise.primary.displayName) \(exercise.role.rawValue), \(exercise.equipment.rawValue)")
                                    .font(.body2).foregroundStyle(Palette.inkSecondary)
                            }
                        }
                        .accessibilityElement(children: .combine)
                        Picker("Suggest it", selection: $draft.placement) {
                            Text("Every \(half) session").tag(Placement.everySession)
                            Text("More often").tag(Placement.suggested(.more))
                            Text("Normally").tag(Placement.suggested(.normal))
                            Text("Less often").tag(Placement.suggested(.less))
                            Text("Never").tag(Placement.suggested(.never))
                        }
                    } footer: {
                        Text(placementNote).formFooter()
                    }

                    // Near the top, where the keyboard does not cover it.
                    Section {
                        TextField("Seat 4, narrow grip", text: $draft.notes, axis: .vertical)
                            .lineLimit(1...5)
                            .focused($field, equals: .note)
                            .id(Field.note)
                            .accessibilityLabel("Note")
                    } header: {
                        Text("Note").formHeader()
                    } footer: {
                        Text("Shown with the movement in every session.").formFooter()
                    }

                    Section {
                        weightField("Weight step", .step, text: $draft.step, standard: exercise.equipment.incrementKg)
                        weightField("Lightest weight", .lightest, text: $draft.lightest, standard: 0)
                        if lastWeightKg == nil {
                            weightField("Starting weight", .starting, text: $draft.starting, standard: exercise.defaultStartingWeightKg)
                        }
                    } header: {
                        Text("Weight").formHeader()
                    } footer: {
                        if let problem = draft.problem {
                            Text(problem).foregroundStyle(Palette.amber).formFooter()
                        } else {
                            Text(weightNote).formFooter()
                        }
                    }

                    Section {
                        Toggle("Use my own", isOn: $draft.usesOwnScheme.animation(Motion.reveal))
                        if draft.usesOwnScheme {
                            Stepper(value: $draft.sets, in: 1...10) { LabeledContent("Sets", value: "\(draft.sets)") }
                            Stepper(value: $draft.repLower, in: 1...30) { LabeledContent("Reps from", value: "\(draft.repLower)") }
                            Stepper(value: $draft.repUpper, in: draft.repLower...40) { LabeledContent("Reps to", value: "\(draft.repUpper)") }
                            Stepper(value: $draft.rir, in: 0...4) { LabeledContent("Reps in reserve", value: "\(draft.rir)") }
                        }
                    } header: {
                        Text("Sets and reps").formHeader()
                    } footer: {
                        Text(schemeNote).formFooter()
                    }

                    Section {
                        Picker("Rest between sets", selection: $draft.restSeconds) {
                            Text("Automatic").tag(Double?.none)
                            ForEach(Self.rests, id: \.self) { Text(Format.countdown($0)).tag(Double?.some($0)) }
                        }
                        Picker("Warm-up sets", selection: $draft.warmUp) {
                            Text("Automatic").tag(WarmUpRule.automatic)
                            Text("Always").tag(WarmUpRule.always)
                            Text("Never").tag(WarmUpRule.never)
                        }
                    } header: {
                        Text("Rest and warm-up").formHeader()
                    } footer: {
                        Text(restNote).formFooter()
                    }

                    if !draft.isStandard {
                        Section {
                            Button("Reset to defaults", role: .destructive) {
                                field = nil
                                withAnimation(Motion.reveal) {
                                    draft = ExerciseSettingsDraft(exercise: exercise, settings: .standard, notes: "", inEverySession: false)
                                }
                            }
                        }
                    }
                }
                .listRowBackground(Palette.surface)
            }
            // Clear of the keyboard and its Done button, with what the footer says about the number in
            // view. The form's own scroll leaves the field under Done, and overrides one made before
            // the keyboard is up.
            .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardDidShowNotification)) { _ in reveal(field, in: proxy) }
            .onChange(of: field) { _, field in reveal(field, in: proxy) }
        }
        .font(.cadence(size: 16))
        .scrollContentBackground(.hidden)
        .background(Palette.canvas)
        .scrollDismissesKeyboard(.interactively)
        .onChange(of: draft.repLower) { _, lower in draft.repUpper = max(lower, draft.repUpper) }
        .navigationTitle("Movement settings")
        .navigationBarTitleDisplayMode(.inline)
        .interactiveDismissDisabled(draft != original)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
            ToolbarItem(placement: .confirmationAction) { Button("Save", action: save).disabled(draft.problem != nil) }
            ToolbarItemGroup(placement: .keyboard) {
                Spacer()
                Button("Done") { field = nil }.fontWeight(.semibold)
            }
        }
    }

    private func reveal(_ field: Field?, in proxy: ScrollViewProxy) {
        guard let field else { return }
        withAnimation(Motion.settle) { proxy.scrollTo(field, anchor: UnitPoint(x: 0.5, y: 0.2)) }
    }

    /// A weight typed in kilograms, with the default showing until one is.
    private func weightField(_ title: String, _ id: Field, text: Binding<String>, standard: Double) -> some View {
        LabeledContent(title) {
            HStack(spacing: 4) {
                TextField(Format.kg(standard), text: text)
                    .keyboardType(.decimalPad)
                    .multilineTextAlignment(.trailing)
                    .monospacedDigit()
                    .foregroundStyle(Palette.ink)
                    .focused($field, equals: id)
                    .accessibilityLabel("\(title) in kilograms")
                Text("kg")
            }
        }
        .id(id)
    }

    private func save() {
        field = nil
        if draft != original {
            coordinator.configure(exercise, settings: draft.settings, notes: draft.notes, inEverySession: draft.placement == .everySession, in: context)
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
        }
        dismiss()
    }

    // MARK: Notes under each section, worked out from what is set

    private var placementNote: String {
        switch draft.placement {
        case .suggested(.normal): "The planner picks it when it suits the session's focus."
        case .suggested(.more): "Picked ahead of similar movements and offered sooner in swaps. It still rotates with the others. Starts with the next week you plan."
        case .suggested(.less): "Picked only when nothing similar fits, and offered later in swaps. Starts with the next week you plan."
        case .everySession: "Added to every \(half) session, on top of the six movements the planner picks."
        case .suggested(.never): "Left out of your plans, and swapped for the closest match in sessions still to come. You can still swap it in yourself."
        }
    }

    private var weightNote: String {
        let movement = exercise.configured(with: draft.settings)
        let first = movement.loadable(lastWeightKg ?? movement.startingWeightKg)
        let loads = (0..<3).map { Format.kg(first + Double($0) * movement.incrementKg) }.joined(separator: ", ")
        let unit = switch exercise.equipment {
        case .dumbbell, .kettlebell: " Weights are per hand."
        case .bodyweight: " Weights are what you add to bodyweight."
        default: ""
        }
        return "Loads go \(loads) kg and so on, changing by two steps at most between sessions.\(unit) Clear a number to go back to the default."
    }

    private var schemeNote: String {
        draft.usesOwnScheme
            ? "Used wherever the movement lands in a session. A high-load week can still take a set off compounds and accessories."
            : "The planner sets these by where the movement lands in the session."
    }

    private var restNote: String {
        let reps = draft.usesOwnScheme ? draft.scheme.reps : WorkoutGenerator.addedScheme(for: exercise.role).reps
        let rest = Format.countdown(RestInterval.seconds(for: exercise.role, repRange: reps))
        let warmUp = WarmUp.needsWarmUpByDefault(exercise) ? "a warm-up" : "no warm-up"
        return "Automatic gives this movement \(rest) at \(reps.lowerBound) to \(reps.upperBound) reps, and \(warmUp)."
    }
}

extension ExercisePreference {
    /// What is changed, in a line: "1.25 kg steps, 5 × 3 to 5, 3:00 rest".
    var summary: String {
        let settings = settings
        var parts: [String] = []
        switch settings.suggestion {
        case .more: parts.append("suggested more")
        case .normal: break
        case .less: parts.append("suggested less")
        case .never: parts.append("never suggested")
        }
        if let step = settings.incrementKg { parts.append("\(Format.kg(step)) kg steps") }
        if let lightest = settings.minimumWeightKg { parts.append("from \(Format.kg(lightest)) kg") }
        if let starting = settings.startingWeightKg { parts.append("starts at \(Format.kg(starting)) kg") }
        if let scheme = settings.scheme { parts.append("\(scheme.sets) × \(scheme.reps.lowerBound) to \(scheme.reps.upperBound)") }
        if let rest = settings.restSeconds { parts.append("\(Format.countdown(rest)) rest") }
        switch settings.warmUp {
        case .automatic: break
        case .always: parts.append("always warms up")
        case .never: parts.append("no warm-up")
        }
        if !notes.isEmpty { parts.append("note") }
        let text = parts.joined(separator: ", ")
        return text.prefix(1).uppercased() + text.dropFirst()
    }
}
