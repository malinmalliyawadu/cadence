import Foundation
import SwiftData
import Testing
import TrainingEngine
@testable import Cadence

extension NetworkTests {
@MainActor
@Suite("Send to my server", .serialized)
struct ServerSyncTests {
    let folder = FileManager.default.temporaryDirectory.appending(path: "ServerSyncTests-\(UUID().uuidString)", directoryHint: .isDirectory)
    let key = ServerKey(service: "nz.malin.cadence.fitness.tests.\(UUID().uuidString)")
    let address = URL(string: "https://training.example.com/workouts")!
    let coordinator = PlanCoordinator()

    init() { FakeServer.reset() }

    func store(at url: URL? = nil) throws -> ModelContainer {
        let schema = Schema([AthleteProfile.self, TrainingSession.self, PlannedExercise.self, SetRecord.self, ForecastDay.self, ExercisePreference.self, ScheduleEditRecord.self])
        return try ModelContainer(for: schema, configurations: [url.map { ModelConfiguration(schema: schema, url: $0) } ?? ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)])
    }

    func service(_ container: ModelContainer, retryDelay: @escaping (Int) -> TimeInterval = { _ in 0 }) -> ServerSyncService {
        ServerSyncService(container: container, folder: folder, key: key, configuration: FakeServer.configuration, retryDelay: retryDelay)
    }

    @discardableResult
    func lift(daysAgo: Int, kg: Double = 80, in container: ModelContainer) -> TrainingSession {
        let date = Calendar.current.date(byAdding: .day, value: -daysAgo, to: .now)!
        let session = TrainingSession(date: date, modality: .strength, plannedMinutes: 60, weekStart: coordinator.weekStart(containing: date))
        container.mainContext.insert(session)
        let exercise = PlannedExercise(exerciseID: "bb-bench", order: 0, sets: 1, repRange: 5...8, targetRIR: 2)
        let set = SetRecord(index: 0, weightKg: kg, reps: 5)
        set.completedAt = date
        exercise.sets = [set]
        session.exercises = [exercise]
        coordinator.complete(session, at: date, rpe: 7, in: container.mainContext)
        return session
    }

    func wait(_ what: Comment, until done: () -> Bool) async {
        for _ in 0..<250 where !done() { try? await Task.sleep(for: .milliseconds(20)) }
        #expect(done(), what)
    }

    func settled(_ service: ServerSyncService) async {
        try? await Task.sleep(for: .milliseconds(300))
        await wait("The send never finished") { !service.isPreparing && !service.isWaiting }
    }

    func turnOn(_ service: ServerSyncService, key: String = "right-key") throws {
        try service.save(address: address, key: key)
        service.setOn(true)
    }

    @Test("Off until turned on, and nothing is sent before then")
    func offByDefault() async throws {
        let container = try store()
        let service = service(container)
        lift(daysAgo: 1, in: container)
        #expect(!service.isOn && service.address.isEmpty && !service.isReady)
        service.setOn(true)
        #expect(!service.isOn)
        try service.save(address: address, key: "right-key")
        service.requestSend()
        service.sendNow()
        try await Task.sleep(for: .milliseconds(300))
        #expect(FakeServer.requests.isEmpty)
    }

    @Test("Turning it on sends the whole history, and an edited old session goes again under its own ID")
    func historyThenEdit() async throws {
        let container = try store()
        let service = service(container)
        let old = lift(daysAgo: 200, kg: 100, in: container), middle = lift(daysAgo: 100, in: container), recent = lift(daysAgo: 1, in: container)
        try turnOn(service)
        await settled(service)
        #expect(Set(FakeServer.stored.keys) == Set([old, middle, recent].map(\.id.uuidString)))
        #expect(FakeServer.requests.last?.authorization == "Bearer right-key")
        #expect(service.lastCounts == .init(added: 3, updated: 0, unchanged: 0))
        #expect(service.lastSuccess != nil && service.problem == nil)

        let id = old.id
        coordinator.reopen(old, in: container.mainContext)
        old.exercises[0].sets[0].weightKg = 110
        coordinator.complete(old, rpe: 8, in: container.mainContext)
        #expect(old.id == id)
        // Finished today, so it is a recent one now; put it back to show it goes because it changed.
        old.completedAt = old.date
        service.requestSend()
        await wait("The edit was not sent") { service.lastCounts?.updated == 1 }
        #expect(FakeServer.stored.count == 3)
        let last = try #require(FakeServer.requests.last)
        #expect(Set(last.sessions.keys) == [id.uuidString, recent.id.uuidString])
        #expect(last.movements.first?["times_logged"] as? Int == 3)
    }

    @Test("Finishing a session returns at once and sends by itself")
    func finishing() async throws {
        let container = try store()
        let service = service(container)
        try turnOn(service)
        await settled(service)
        coordinator.onTrainingChange = { service.requestSend() }
        let session = lift(daysAgo: 0, in: container)
        #expect(FakeServer.stored.isEmpty)
        await wait("The finished session was not sent") { FakeServer.stored[session.id.uuidString] != nil }
    }

    @Test("With no signal, or a server that is down, it keeps trying until it goes")
    func retries() async throws {
        let container = try store()
        var failures: [Int] = []
        let service = service(container) { failures.append($0); return 0 }
        lift(daysAgo: 1, in: container)
        FakeServer.become(.offline)
        try turnOn(service)
        await wait("It did not try again offline") { failures.count >= 2 }
        #expect(service.isWaiting && service.lastSuccess == nil)
        #expect(service.problem == .unreachable(code: NSURLErrorNotConnectedToInternet))
        FakeServer.become(.broken(status: 502))
        await wait("A broken server was not noticed") { service.problem == .serverBusy(status: 502) }
        FakeServer.become(.working)
        await wait("It never got through") { service.lastSuccess != nil }
        #expect(FakeServer.stored.count == 1 && service.problem == nil && !service.isWaiting)
        #expect(failures == Array(1...failures.count))
    }

    @Test("A refused key stops everything until there is another")
    func refusedKey() async throws {
        let container = try store()
        let service = service(container)
        lift(daysAgo: 1, in: container)
        try turnOn(service, key: "wrong-key")
        await wait("The refusal was not noticed") { service.problem == .keyRefused }
        let tries = FakeServer.requests.count
        service.requestSend()
        service.catchUp()
        await service.refresh()
        try await Task.sleep(for: .milliseconds(1300))
        #expect(FakeServer.requests.count == tries && !service.isWaiting)
        // Still stopped after Cadence is opened again.
        let reopened = self.service(container)
        #expect(reopened.problem == .keyRefused && reopened.isOn)
        reopened.requestSend()
        try await Task.sleep(for: .milliseconds(1300))
        #expect(FakeServer.requests.count == tries)

        try reopened.save(address: address, key: "right-key")
        await wait("The new key was not tried") { reopened.lastSuccess != nil }
        #expect(reopened.problem == nil && FakeServer.stored.count == 1)
    }

    @Test("A page that is not the server counts as nothing sent")
    func wrongSite() async throws {
        let container = try store()
        let service = service(container)
        lift(daysAgo: 1, in: container)
        FakeServer.become(.wrongSite)
        try turnOn(service)
        await wait("The wrong site was not noticed") { service.problem == .notUnderstood }
        #expect(service.lastSuccess == nil)
        FakeServer.become(.working)
        service.sendNow()
        await wait("It did not go after all") { FakeServer.stored.count == 1 }
    }

    @Test("What the server has is remembered between launches, and the key is only in the Keychain")
    func remembered() async throws {
        let container = try store()
        let first = service(container)
        lift(daysAgo: 100, in: container)
        try turnOn(first)
        await settled(first)
        let second = service(container)
        #expect(second.isOn && second.isReady && second.lastSuccess == first.lastSuccess)
        let tries = FakeServer.requests.count
        await second.refresh()
        #expect(FakeServer.requests.count == tries)
        for file in try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) {
            #expect(!String(decoding: try Data(contentsOf: file), as: UTF8.self).contains("right-key"))
        }
        // Only the state is left: training that was sent is not kept twice.
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path) == ["state.json"])
        second.removeKey()
        #expect(key.read() == nil && !second.isOn && !second.hasKey)
    }

    @Test("Another address gets the whole history")
    func anotherServer() async throws {
        let container = try store()
        let service = service(container)
        lift(daysAgo: 100, in: container)
        try turnOn(service)
        await settled(service)
        let tries = FakeServer.requests.count
        try service.save(address: URL(string: "https://other.example.com")!, key: nil)
        await wait("Nothing went to the new address") { service.lastSuccess != nil }
        #expect(FakeServer.requests.count == tries + 1 && FakeServer.requests.last?.sessions.count == 1)
    }

    @Test("Session IDs survive the store being closed and opened again")
    func idsPersist() throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appending(path: "store.sqlite")
        var ids: Set<UUID> = []
        do {
            let container = try store(at: url)
            ids = [lift(daysAgo: 3, in: container).id, lift(daysAgo: 1, in: container).id]
        }
        let again = try store(at: url)
        #expect(try Set(again.mainContext.fetch(FetchDescriptor<TrainingSession>()).map(\.id)) == ids)
    }

    static let csv = """
    Date,Exercise,Reps,Weight(kg),Duration(s),Distance(m),Incline,Resistance,isWarmup,Note,multiplier
    2026-03-02 07:00:00 +0000,Hammerstrength Shoulder Press,5,80,0,0,0,0,false,,1
    2026-03-04 07:00:00 +0000,Hammerstrength Shoulder Press,5,82.5,0,0,0,0,false,,1
    """

    @Test("Replacing history with an import keeps the IDs of the days it brings back")
    func importKeepsIDs() throws {
        let container = try store()
        let context = container.mainContext
        let parsed = try WorkoutExportParser.parse(Self.csv, calendar: coordinator.calendar)
        try #require(parsed.strength.count == 2)
        func ids() throws -> [Date: UUID] {
            Dictionary(uniqueKeysWithValues: try context.fetch(FetchDescriptor<TrainingSession>()).map { ($0.date, $0.id) })
        }
        _ = ImportService.apply(parsed, replacingExisting: false, in: context, coordinator: coordinator)
        let before = try ids()
        #expect(before.count == 2)
        _ = ImportService.apply(parsed, replacingExisting: false, in: context, coordinator: coordinator)
        #expect(try ids() == before)
        for _ in 1...2 {
            _ = ImportService.apply(parsed, replacingExisting: true, in: context, coordinator: coordinator)
            #expect(try ids() == before)
            #expect(try context.fetch(FetchDescriptor<TrainingSession>()).allSatisfy { $0.loggedSetCount == 1 })
        }
    }

    @Test("An import that fills in a finished lift with no sets keeps its ID")
    func importFillsIn() throws {
        let container = try store()
        let context = container.mainContext
        let parsed = try WorkoutExportParser.parse(Self.csv, calendar: coordinator.calendar)
        let date = try #require(parsed.strength.first?.date)
        let watch = TrainingSession(date: date, modality: .strength, plannedMinutes: 45, weekStart: coordinator.weekStart(containing: date))
        watch.healthWorkoutID = "watch"
        context.insert(watch)
        coordinator.complete(watch, at: date, rpe: 6, in: context)
        let id = watch.id
        _ = ImportService.apply(parsed, replacingExisting: false, in: context, coordinator: coordinator)
        let sessions = try context.fetch(FetchDescriptor<TrainingSession>())
        #expect(sessions.count == 2)
        let filled = try #require(sessions.first { $0.id == id })
        #expect(filled.loggedSetCount == 1 && filled.healthWorkoutID == "watch" && filled.importKey != nil)
    }
}
}
