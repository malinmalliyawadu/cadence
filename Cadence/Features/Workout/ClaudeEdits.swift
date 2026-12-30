import SwiftData
import SwiftUI
import TrainingEngine

/// Marks a session Claude changed, wherever the session is listed.
struct ClaudeEditMark: View {
    @Query private var records: [ScheduleEditRecord]

    init(session: TrainingSession) {
        _records = Query(ScheduleEditRecord.applied(to: session.id))
    }

    var body: some View {
        if !records.isEmpty {
            HStack(spacing: 5) {
                Image(systemName: "pencil.line").accessibilityHidden(true)
                Text("Edited by Claude").lineLimit(1).minimumScaleFactor(0.8)
            }
            .font(.label)
            .foregroundStyle(Palette.accent)
        }
    }
}

/// On the session: what Claude changed, why, and one tap to put it back.
struct ClaudeEditCards: View {
    let session: TrainingSession
    @Environment(ServerSyncService.self) private var server
    @Environment(\.dismiss) private var dismiss
    @Query private var records: [ScheduleEditRecord]

    init(session: TrainingSession) {
        self.session = session
        _records = Query(ScheduleEditRecord.applied(to: session.id))
    }

    var body: some View {
        ForEach(records) { record in
            Card {
                VStack(alignment: .leading, spacing: 12) {
                    Label("Edited by Claude", systemImage: "pencil.line")
                        .font(.label)
                        .foregroundStyle(Palette.accent)
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(record.changes, id: \.self) { change in
                            Text(change).font(.rowTitle).foregroundStyle(Palette.ink)
                        }
                    }
                    Text(record.reason).font(.body2).foregroundStyle(Palette.inkSecondary)
                    if session.status != .completed { undo(record) }
                }
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    @ViewBuilder
    private func undo(_ record: ScheduleEditRecord) -> some View {
        if server.schedule?.canUndo(record) == true {
            Button("Undo", systemImage: "arrow.uturn.backward") {
                // Undoing an added session deletes it, so its screen goes first.
                guard record.before == nil else { return withAnimation(Motion.reveal) { server.schedule?.undo(record) } ?? () }
                dismiss()
                Task {
                    try? await Task.sleep(for: .milliseconds(600))
                    server.schedule?.undo(record)
                }
            }
            .buttonStyle(.secondary)
        } else if record.id == records.first?.id {
            Text("Changed or started since, so this can't be undone in one tap.")
                .font(.body2).foregroundStyle(Palette.inkTertiary)
        }
    }
}

extension ScheduleEditRecord {
    /// The edits still standing on a session, newest first.
    static func applied(to id: UUID) -> FetchDescriptor<ScheduleEditRecord> {
        let applied = applied
        return FetchDescriptor(predicate: #Predicate { $0.sessionID == id && $0.statusRaw == applied }, sortBy: [SortDescriptor(\.decidedAt, order: .reverse)])
    }
}
