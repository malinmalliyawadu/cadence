import SwiftUI

/// A session on its own screen. The tab bar stays: hiding it here made it reappear with a jump
/// once the zoom back to Home had finished, and it minimises on scroll anyway.
struct SessionDetailView: View {
    let session: TrainingSession
    @Environment(ServerSyncService.self) private var server

    var body: some View {
        content
            // A last look for Claude's edits, for a moment. Touching the session settles it: it won't change underfoot
            // until this screen is left, and going to the Home Screen and back is not leaving it.
            .task { await server.opened(session) }
            .simultaneousGesture(TapGesture().onEnded { server.touched(session) })
            .onScrollPhaseChange { _, phase in if phase == .interacting { server.touched(session) } }
            .onDisappear { server.closed(session) }
    }

    @ViewBuilder
    private var content: some View {
        switch session.modality {
        case .strength: StrengthSessionView(session: session)
        case .running, .yoga: SimpleSessionView(session: session)
        }
    }
}
