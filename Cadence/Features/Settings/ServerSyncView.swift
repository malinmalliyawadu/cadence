import SwiftUI
import TrainingEngine

/// Settings, Send to my server: where finished training goes on its own, for an athlete who runs a
/// server to take it. The address and key apply when saved, and nothing is sent until it is turned on.
struct ServerSyncView: View {
    @Environment(ServerSyncService.self) private var server
    @State private var address = ""
    @State private var key = ""
    @State private var saveProblem: String?
    @State private var confirmRemove = false
    @FocusState private var editing: Bool

    var body: some View {
        Form {
            Group {
                serverSection
                sendingSection
                if server.isOn {
                    recoverySection
                    claudeSection
                    statusSection
                }
                if server.hasKey { removeSection }
            }
            .listRowBackground(Palette.surface)
        }
        .font(.cadence(size: 16))
        .scrollContentBackground(.hidden)
        .scrollDismissesKeyboard(.interactively)
        .background(Palette.canvas)
        .navigationTitle("Send to my server")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if hasChanges {
                ToolbarItem(placement: .confirmationAction) { Button("Save", action: save) }
            }
        }
        .onAppear { address = server.address }
    }

    // MARK: Sections

    private var serverSection: some View {
        Section {
            TextField("https://", text: $address, axis: .vertical)
                .keyboardType(.URL)
                .textContentType(.URL)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .focused($editing)
                .accessibilityLabel("Address")
            SecureField(server.hasKey ? "Key saved. Paste to replace it" : "Key", text: $key)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .focused($editing)
                .accessibilityLabel("Key")
        } header: {
            Text("Server").formHeader()
        } footer: {
            VStack(alignment: .leading, spacing: 8) {
                if let saveProblem { Text(saveProblem).foregroundStyle(Palette.rose) }
                Text("For a server you run yourself. Enter the full https address that takes your training, and its key. The key is kept in this iPhone's Keychain.")
            }
            .formFooter()
        }
    }

    private var sendingSection: some View {
        Section {
            Toggle("Send automatically", isOn: Binding(get: { server.isOn }, set: { server.setOn($0) }))
                .disabled(!server.isOn && (!server.isReady || hasChanges))
        } footer: {
            VStack(alignment: .leading, spacing: 8) {
                Text("Sends every finished session to this address: sets, effort, notes and records, with the heart rate and calories that came from Apple Health. Your whole history goes the first time, then new and changed sessions after you finish or import one.")
                Text("Your plan from today on goes too, with why each target was set and a preview of days you haven't planned yet, and so do your exercise settings and notes. They go again whenever they change.")
                Text("With no signal it waits and goes later. Whoever runs the server has a copy. Deleting a session in Cadence does not delete it from the server.")
            }
            .formFooter()
        }
    }

    private var recoverySection: some View {
        Section {
            Toggle("Send recovery", isOn: Binding(get: { server.sendsRecovery }, set: { server.setSendsRecovery($0) }))
                .disabled(server.scheduleProblem == .notSupported && !server.sendsRecovery)
        } footer: {
            VStack(alignment: .leading, spacing: 8) {
                Text("Sends today's recovery with your plan: the level, and the heart rate variability, resting heart rate and sleep averages from Apple Health behind it. Your plan also says when recovery lowered a weight. With this off, it only shows the weight was lowered.")
                Text("This is health data, so it's off until you turn it on. Only the latest is kept, and turning this off deletes it from the server.")
            }
            .formFooter()
        }
    }

    private var claudeSection: some View {
        Section {
            Toggle("Let Claude edit my schedule", isOn: Binding(get: { server.letsClaudeEdit }, set: { server.setLetsClaudeEdit($0) }))
                .disabled(server.scheduleProblem == .notSupported && !server.letsClaudeEdit)
        } footer: {
            VStack(alignment: .leading, spacing: 8) {
                Text("For a server that connects to Claude. Claude can change, move, add or skip sessions you haven't started, and each one says what changed, why, and has an Undo.")
                Text("It can't touch a finished or started session, your records or your settings, and it can't add an exercise you've set to Less often or Never. If you change a session first, yours stays.")
            }
            .formFooter()
        }
    }

    private var statusSection: some View {
        Section {
            Button {
                server.sendNow()
            } label: {
                HStack {
                    Label("Send now", systemImage: "arrow.up")
                    Spacer()
                    if server.isPreparing || (server.isWaiting && server.problem == nil) { ProgressView() }
                }
            }
            .disabled(server.isPreparing || !server.isReady || hasChanges)
            LabeledContent("Last sent", value: server.lastSuccess?.formatted(date: .abbreviated, time: .shortened) ?? "Not yet")
            LabeledContent("Schedule sent", value: scheduleSent)
        } footer: {
            Text(status).foregroundStyle(server.problem == nil ? Palette.inkSecondary : Palette.rose).formFooter()
        }
    }

    private var removeSection: some View {
        Section {
            Button("Remove key", role: .destructive) { confirmRemove = true }
                .confirmationDialog("Remove the key?", isPresented: $confirmRemove, titleVisibility: .visible) {
                    Button("Remove key", role: .destructive) { server.removeKey() }
                } message: {
                    Text("Sending stops until you enter one again. What the server already has stays there.")
                }
        }
    }

    // MARK: Pieces

    private var status: String {
        if let problem = server.problem { return problem.message }
        if server.isWaiting { return "Sending. With no signal, it goes when there is one." }
        guard let counts = server.lastCounts, server.lastSuccess != nil else { return "Nothing sent yet." }
        return "The server added \(counts.added), updated \(counts.updated) and already had \(counts.unchanged)."
    }

    private var scheduleSent: String {
        if server.scheduleProblem == .notSupported { return "Not taken by this server" }
        return server.scheduleSentAt?.formatted(date: .abbreviated, time: .shortened) ?? "Not yet"
    }

    private var hasChanges: Bool {
        address.trimmingCharacters(in: .whitespacesAndNewlines) != server.address || !key.isEmpty
    }

    private func save() {
        let typed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        switch ServerAddress.parse(address) {
        case .failure(.empty): saveProblem = "Enter the server's address."
        case .failure(.notSecure): saveProblem = "The address has to start with https, so your key and training are encrypted on the way."
        case .failure(.invalid): saveProblem = "That is not a web address Cadence can send to."
        case .success where typed.isEmpty && !server.hasKey: saveProblem = "Enter the server's key."
        case .success where !typed.isEmpty && !ServerKey.isUsable(typed): saveProblem = "That key has spaces or characters a key cannot have. Copy it again."
        case .success(let url):
            do {
                try server.save(address: url, key: typed.isEmpty ? nil : typed)
                address = server.address
                key = ""
                saveProblem = nil
                editing = false
            } catch {
                saveProblem = "The key could not be saved in the Keychain. Try again."
            }
        }
    }
}
