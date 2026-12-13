import SwiftData
import SwiftUI
import TrainingEngine

/// Every movement in the catalogue, each opening its settings. The ones the athlete has changed
/// sit at the top with what is different; the rest are grouped by muscle below.
struct MovementsView: View {
    @Query private var preferences: [ExercisePreference]
    @State private var search = ""
    @State private var editing: Exercise?

    private var matches: [Exercise] {
        let query = search.trimmingCharacters(in: .whitespaces)
        guard !query.isEmpty else { return ExerciseLibrary.all }
        return ExerciseLibrary.all.filter { exercise in
            [exercise.name, exercise.primary.displayName, exercise.equipment.rawValue].contains { $0.localizedCaseInsensitiveContains(query) }
        }
    }

    var body: some View {
        let matches = matches
        let changed = matches.filter { preferences.preference(for: $0) != nil }
        ZStack {
            ScreenBackground()
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 10) {
                    if !changed.isEmpty {
                        SectionHeader(title: "Changed").padding(.top, 8)
                        // Its own identity: the same movement leaves its muscle's section for this one.
                        ForEach(changed) { row($0).id("changed-\($0.id)") }
                    }
                    ForEach(MuscleGroup.allCases, id: \.self) { group in
                        let items = matches.filter { $0.primary == group && !changed.contains($0) }
                        if !items.isEmpty {
                            SectionHeader(title: group.displayName).padding(.top, changed.isEmpty && group == .chest ? 8 : 18)
                            ForEach(items) { row($0) }
                        }
                    }
                    if matches.isEmpty {
                        Text("No movement matches “\(search)”.")
                            .font(.body2).foregroundStyle(Palette.inkSecondary)
                            .padding(.top, 8)
                    }
                }
                .padding(.horizontal, Metrics.gutter)
                .padding(.bottom, 32)
            }
            .scrollDismissesKeyboard(.interactively)
        }
        .navigationTitle("Movements")
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text: $search, placement: .navigationBarDrawer(displayMode: .always), prompt: "Movement, muscle or equipment")
        .sheet(item: $editing) { ExerciseSettingsSheet(exercise: $0) }
    }

    private func row(_ exercise: Exercise) -> some View {
        Button { editing = exercise } label: {
            HStack(alignment: .center, spacing: 12) {
                MovementThumbnail(exercise: exercise, size: 52)
                VStack(alignment: .leading, spacing: 4) {
                    Text(exercise.name).font(.rowTitle).foregroundStyle(Palette.ink)
                    Text("\(exercise.primary.displayName), \(exercise.equipment.rawValue)")
                        .font(.body2).foregroundStyle(Palette.inkSecondary)
                    if let preference = preferences.preference(for: exercise) {
                        Text(preference.summary).font(.label).foregroundStyle(Palette.accent)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .multilineTextAlignment(.leading)
                Spacer(minLength: 8)
                Image(systemName: "chevron.right").font(.system(size: 12, weight: .semibold)).foregroundStyle(Palette.inkTertiary)
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .surface(cornerRadius: 18)
        }
        .buttonStyle(.pressable)
        .accessibilityHint("Opens its weight step, sets, rest and note")
    }
}
