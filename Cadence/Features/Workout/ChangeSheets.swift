import SwiftData
import SwiftUI
import TrainingEngine

/// The "Change" chip on a session: opens a sheet with everything the athlete can change before
/// starting it. Hidden once something has been logged, keeping its place so the row never shifts.
struct ChangeSessionButton: View {
    let session: TrainingSession
    @State private var isPresented = false

    var isAvailable: Bool { session.status == .planned && session.loggedSetCount == 0 }

    var body: some View {
        Button { isPresented = true } label: { ChangeChip() }
            .buttonStyle(.plain)
            .disabled(!isAvailable)
            .opacity(isAvailable ? 1 : 0)
            .accessibilityHidden(!isAvailable)
            .accessibilityHint("Changes what the session is, or its day")
            .sheet(isPresented: $isPresented) { ChangeSessionSheet(session: session) }
    }
}

/// The "Change" chip on a rest day from today on: opens a sheet to train instead, or to bring a
/// session over from another day.
struct RestDayButton: View {
    let date: Date
    @Environment(PlanCoordinator.self) private var coordinator
    @State private var isPresented = false

    var body: some View {
        if date >= coordinator.calendar.startOfDay(for: .now) {
            Button { isPresented = true } label: { ChangeChip() }
                .buttonStyle(.plain)
                .accessibilityHint("Adds a session to this day or moves one here")
                .sheet(isPresented: $isPresented) { RestDaySheet(date: date) }
        }
    }
}

private struct ChangeChip: View {
    var body: some View {
        Chip(symbol: "arrow.triangle.swap", text: "Change", tint: Palette.accent, glass: true)
    }
}

// MARK: A session

/// Everything about a planned session that can change before it starts, laid out with room: what
/// it is, be that another focus or another kind of training altogether, and the day, as a list of
/// the week's other days. A tap applies the change and closes the sheet.
struct ChangeSessionSheet: View {
    let session: TrainingSession
    @Environment(\.modelContext) private var context
    @Environment(PlanCoordinator.self) private var coordinator
    @Environment(RestTimerService.self) private var rest
    @Environment(LiveWorkoutService.self) private var live
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        ChangeSheetFrame(title: "Change \(session.title.lowercased())", subtitle: Format.weekday.string(from: session.date)) {
            SessionChoices(date: session.date, current: session) { choice in
                apply {
                    // A lift that becomes something else is not happening, so nothing keeps timing or recording it.
                    if session.modality == .strength, choice.modality != .strength {
                        rest.stop(for: session)
                        live.discard(session)
                    }
                    coordinator.change(session, to: choice, in: context)
                }
            }
            if !days.isEmpty {
                ChangeSection(title: "Day", footer: "Sessions you have already done stay where they are.") {
                    ForEach(days, id: \.id) { day in
                        DayOptionRow(date: day.date, other: day.other) {
                            apply {
                                if let other = day.other { coordinator.swapDays(session, other, in: context) }
                                else { coordinator.move(session, to: day.date, in: context) }
                            }
                        }
                    }
                }
            }
        }
    }

    /// Other sessions and rest days in the week, in day order. A day with no session is a move;
    /// one with a session is a swap.
    private var days: [(id: String, date: Date, other: TrainingSession?)] {
        let swaps = coordinator.swapCandidates(for: session, in: context).map { (id: "\($0.id)", date: $0.date, other: Optional($0)) }
        let moves = coordinator.restDays(forMoving: session, in: context).map { (id: "\($0)", date: $0, other: TrainingSession?.none) }
        return (swaps + moves).sorted { $0.date < $1.date }
    }

    private func apply(_ change: () -> Void) {
        withAnimation(Motion.reveal) { change() }
        UISelectionFeedbackGenerator().selectionChanged()
        dismiss()
    }
}

// MARK: A rest day

/// A free day from today on: put a lift, a run or a class on it, or bring a session over.
struct RestDaySheet: View {
    let date: Date
    @Environment(\.modelContext) private var context
    @Environment(PlanCoordinator.self) private var coordinator
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        ChangeSheetFrame(title: "Train instead", subtitle: "\(Format.weekday.string(from: date)), a rest day") {
            SessionChoices(date: date) { choice in
                apply { coordinator.add(choice, on: date, in: context) }
            }
            let candidates = coordinator.moveCandidates(to: date, in: context)
            if !candidates.isEmpty {
                ChangeSection(title: "Move a session here") {
                    ForEach(candidates) { session in
                        DayOptionRow(date: session.date, other: session, action: "Move here") {
                            apply { coordinator.move(session, to: date, in: context) }
                        }
                    }
                }
            }
        }
    }

    private func apply(_ change: () -> Void) {
        withAnimation(Motion.reveal) { change() }
        UISelectionFeedbackGenerator().selectionChanged()
        dismiss()
    }
}

// MARK: Pieces

/// Everything a day's session can be: a lift for any focus, any type of run, or a class. One
/// picker holds them all, so whatever the session is now, the rest are in sight at half height.
/// It opens on the session's own kind, with what it is now checked.
private struct SessionChoices: View {
    let date: Date
    let current: TrainingSession?
    let onPick: (SessionChoice) -> Void
    @Environment(\.modelContext) private var context
    @Environment(PlanCoordinator.self) private var coordinator
    @State private var group: Group

    private enum Group: Hashable {
        case lift(BodyHalf), runOrClass
    }

    init(date: Date, current: TrainingSession? = nil, onPick: @escaping (SessionChoice) -> Void) {
        self.date = date
        self.current = current
        self.onPick = onPick
        let isLift = current.map { $0.modality == .strength } ?? true
        _group = State(initialValue: isLift ? .lift(current?.half ?? .upper) : .runOrClass)
    }

    var body: some View {
        ChangeSection(title: "Session") {
            ChipPicker(title: "Session", selection: $group,
                       options: BodyHalf.allCases.map { (.lift($0), "\($0.displayName) body") } + [(.runOrClass, "Run or class")])
            switch group {
            case .lift(let half):
                FocusGrid(half: half, current: current?.focus) { onPick(.lift($0)) }
            case .runOrClass:
                runsAndClass.transition(.opacity.animation(Motion.settle))
            }
        }
    }

    private var runsAndClass: some View {
        VStack(spacing: 10) {
            ForEach(RunKind.allCases, id: \.self) { kind in
                // The current type at the minutes it is planned for; another at its own default.
                let isCurrent = kind == current?.runKind
                let minutes = isCurrent ? current?.plannedMinutes ?? kind.defaultMinutes : kind.defaultMinutes
                let quality = quality(kind, minutes: minutes, isCurrent: isCurrent)
                OptionRow(symbol: Modality.running.symbolName, tint: Palette.sky, title: quality?.workout.displayName ?? kind.displayName,
                          detail: kind.changeDetail(minutes: minutes, quality: quality), isCurrent: isCurrent) {
                    onPick(.run(kind))
                }
            }
            let isYoga = current?.modality == .yoga
            let yogaMinutes = isYoga ? current?.plannedMinutes : nil
            OptionRow(symbol: Modality.yoga.symbolName, tint: Palette.orchid, title: "Hot yoga",
                      detail: "\(Int(yogaMinutes ?? coordinator.profile(in: context).yogaMinutes)) min, counts as recovery", isCurrent: isYoga) {
                onPick(.yoga)
            }
        }
    }

    /// What a quality run's hard part is: the session's own when it is one, else the week's.
    private func quality(_ kind: RunKind, minutes: Double, isCurrent: Bool) -> QualityStructure? {
        guard kind == .quality else { return nil }
        if isCurrent, let current { return coordinator.runTarget(for: current, in: context).structure }
        return coordinator.qualityPreview(weekStart: coordinator.weekStart(containing: date), minutes: minutes, in: context)
    }
}

/// The sheet both changes share: a title and the day under it, a close button, and sections that
/// scroll. Opens at half height, which holds the common choice, and pulls up for the rest.
private struct ChangeSheetFrame<Content: View>: View {
    let title: String
    let subtitle: String
    @ViewBuilder var content: Content
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 28) { content }
                    .padding(.horizontal, Metrics.gutter)
                    .padding(.top, 8)
                    .padding(.bottom, 32)
            }
            .background(Palette.canvas)
            .navigationTitle(title)
            .navigationSubtitle(subtitle)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close", systemImage: "xmark") { dismiss() }.tint(Palette.ink)
                }
            }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
        .presentationBackground(Palette.canvas)
    }
}

private struct ChangeSection<Content: View>: View {
    let title: String
    var footer: String?
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            SectionHeader(title: title)
            content
            if let footer {
                Text(footer).font(.label).foregroundStyle(Palette.inkTertiary)
                    .padding(.top, 2)
            }
        }
    }
}

/// A half's focus areas as large glass tiles, two to a row, each with the figure showing the
/// muscles it builds. The session's current focus is lit.
private struct FocusGrid: View {
    let half: BodyHalf
    let current: FocusArea?
    let onPick: (FocusArea) -> Void

    var body: some View {
        LazyVGrid(columns: [GridItem(.flexible(), spacing: 10), GridItem(.flexible(), spacing: 10)], spacing: 10) {
            ForEach(FocusArea.areas(for: half)) { focus in
                Button { onPick(focus) } label: {
                    // The name sits centred under the figure; the current focus's check takes the corner.
                    VStack(spacing: 10) {
                        FocusFigure(focus: focus)
                            .frame(height: 88)
                        Text(focus.displayName)
                            .font(.rowTitle)
                            .foregroundStyle(Palette.ink)
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)
                    }
                    .padding(14)
                    .frame(maxWidth: .infinity)
                    .overlay(alignment: .topTrailing) {
                        if focus == current {
                            Image(systemName: "checkmark").font(.system(size: 13, weight: .bold)).foregroundStyle(Palette.accent)
                                .padding(14)
                        }
                    }
                }
                .buttonStyle(.option(isCurrent: focus == current))
                .disabled(focus == current)
                .accessibilityLabel("\(focus.displayName) focus")
                .accessibilityAddTraits(focus == current ? .isSelected : [])
            }
        }
        // Switching halves swaps the tiles in place.
        .id(half)
        .transition(.opacity.animation(Motion.settle))
    }
}

/// The figure for a focus, cropped to the half of the body it trains (head to hips, or hips to
/// feet) so the muscles read at tile size. Arms show both sides, for biceps and triceps.
private struct FocusFigure: View {
    let focus: FocusArea

    var body: some View {
        let showsLegs = focus.half == .lower
        GeometryReader { proxy in
            MuscleMap(primaries: focus.muscles, sides: MuscleMap.sides(showing: focus.muscles))
                // 1.9 times the frame shows head to hips; legs take 1.65, from the waist, so the glutes are whole.
                .frame(height: proxy.size.height * (showsLegs ? 1.65 : 1.9))
                .frame(width: proxy.size.width, height: proxy.size.height, alignment: showsLegs ? .bottom : .top)
        }
        .clipped()
        .accessibilityHidden(true)
    }
}

/// One choice as a full-width row: a tile, what it is, a line on what it means, and a check on
/// the current one.
private struct OptionRow: View {
    let symbol: String
    let tint: Color
    let title: String
    let detail: String
    var isCurrent = false
    let onPick: () -> Void

    var body: some View {
        Button(action: onPick) {
            HStack(spacing: 14) {
                SessionTile(symbol: symbol, tint: tint, size: 42)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.rowTitle).foregroundStyle(Palette.ink)
                    Text(detail).font(.body2.monospacedDigit()).foregroundStyle(Palette.inkSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 8)
                if isCurrent {
                    Image(systemName: "checkmark").font(.system(size: 13, weight: .bold)).foregroundStyle(Palette.accent)
                }
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .buttonStyle(.option(isCurrent: isCurrent))
        .disabled(isCurrent)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(isCurrent ? .isSelected : [])
    }
}

/// Another day of the week as a row, the way the Week tab draws it: the day, what is on it, and
/// what tapping does, a swap with its session or a move to an empty day.
private struct DayOptionRow: View {
    let date: Date
    let other: TrainingSession?
    var action: String?
    let onPick: () -> Void

    var body: some View {
        Button(action: onPick) {
            HStack(spacing: 14) {
                VStack(spacing: 0) {
                    Text(Format.shortWeekday.string(from: date)).font(.label).foregroundStyle(Palette.inkSecondary)
                    Text(Format.dayNumber.string(from: date)).font(.numeralSmall).foregroundStyle(Palette.ink)
                }
                .frame(width: 40)
                if let other {
                    SessionTile(symbol: other.modality.symbolName, tint: other.modality.tint, size: 36)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(other.title).font(.rowTitle).foregroundStyle(Palette.ink).lineLimit(1)
                        Text(other.subtitle).font(.body2).foregroundStyle(Palette.inkSecondary).lineLimit(1)
                    }
                } else {
                    Text("Rest").font(.rowTitle).foregroundStyle(Palette.inkTertiary)
                }
                Spacer(minLength: 8)
                Text(action ?? (other == nil ? "Move here" : "Swap"))
                    .font(.label)
                    .foregroundStyle(Palette.accent)
            }
            .padding(.horizontal, 14)
            .frame(maxWidth: .infinity, minHeight: 64, alignment: .leading)
        }
        .buttonStyle(.option)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(Format.weekday.string(from: date)), \(other?.title ?? "rest")")
        .accessibilityHint(action ?? (other == nil ? "Moves the session to this day" : "Swaps the two sessions' days"))
    }
}

private extension RunKind {
    /// What the run is, in a line, with its minutes. A quality run names its hard part.
    func changeDetail(minutes: Double, quality: QualityStructure?) -> String {
        switch self {
        case .easy: "\(Int(minutes)) min you could talk through"
        case .long: "\(Int(minutes)) min steady, the week's longest"
        case .quality: "\(Int(minutes)) min with \(quality?.hardPart ?? "a hard part in the middle")"
        }
    }
}
