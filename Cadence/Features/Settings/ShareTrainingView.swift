import SwiftData
import SwiftUI
import TrainingEngine

/// Settings, Share training data: pick how far back to go, see what the file holds, then hand it to
/// the share sheet. The file is made as soon as a range is picked, so sharing is one tap.
struct ShareTrainingView: View {
    @Environment(\.modelContext) private var context
    @Environment(PlanCoordinator.self) private var coordinator
    @Environment(HealthKitService.self) private var health
    @State private var range = ExportRange.twelveWeeks
    @State private var file: TrainingExportService.File?
    @State private var failure: String?

    var body: some View {
        ZStack {
            ScreenBackground()
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    Text("Makes a file of your training to give to a coach, or to an assistant like Claude to ask questions about.")
                        .font(.body2)
                        .foregroundStyle(Palette.inkSecondary)
                    ChipPicker(title: "How far back", selection: $range, options: ExportRange.allCases.map { ($0, $0.title) })
                    contents
                    shareButton
                    Text(note).font(.footnote2).foregroundStyle(Palette.inkSecondary)
                }
                .padding(.horizontal, Metrics.gutter)
                .padding(.vertical, 12)
            }
        }
        .navigationTitle("Share training data")
        .navigationBarTitleDisplayMode(.inline)
        .task(id: range) { await makeFile() }
    }

    private var contents: some View {
        Card {
            VStack(spacing: 14) {
                row("Strength sessions", file.map { "\($0.strengthSessions)" })
                row("Runs", file.map { "\($0.runs)" })
                row("Yoga classes", file.map { "\($0.yogaClasses)" })
                row("Bodyweight readings", file.map { "\($0.bodyweightReadings)" })
                row("File size", file.map { Int64($0.bytes).formatted(.byteCount(style: .file)) })
            }
        }
    }

    private func row(_ label: String, _ value: String?) -> some View {
        HStack {
            Text(label).foregroundStyle(Palette.ink)
            Spacer()
            Text(value ?? "–").foregroundStyle(Palette.inkSecondary).monospacedDigit()
        }
        .font(.cadence(size: 16))
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder
    private var shareButton: some View {
        if let file, file.sessions > 0 {
            ShareLink(item: file.url) { Label("Share file", systemImage: "square.and.arrow.up") }
                .buttonStyle(.primary)
        } else {
            Button {} label: { Label("Share file", systemImage: "square.and.arrow.up") }
                .buttonStyle(.primary)
                .disabled(true)
        }
    }

    private var note: String {
        if let failure { return "Could not make the file: \(failure)" }
        if let file, file.sessions == 0 {
            return range == .everything ? "Nothing to share yet. Finish a session first." : "No finished sessions in this range. Go further back."
        }
        var lines = ["Includes every set, effort, notes and your all-time records, with bodyweight, heart rate and calories from Apple Health. This file leaves your iPhone only when you share it, and then whoever you share it with has a copy."]
        if file?.bodyweightFailed == true { lines.append("Apple Health could not be read, so your bodyweight history is not in it.") }
        return lines.joined(separator: " ")
    }

    private func makeFile() async {
        file = nil
        failure = nil
        do {
            let made = try await TrainingExportService.file(for: range, in: context, coordinator: coordinator, health: health)
            // Another range was picked meanwhile, and its file is on the way.
            guard !Task.isCancelled else { return }
            file = made
        } catch {
            guard !Task.isCancelled else { return }
            failure = error.localizedDescription
        }
    }
}
