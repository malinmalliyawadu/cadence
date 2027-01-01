import BackgroundTasks
import Foundation
import Observation
import SwiftData
import TrainingEngine
import UIKit

/// Sends finished training to a server of the athlete's own, if they set one up in Settings. Off until
/// then, and Cadence ships with no address.
///
/// Nothing waits on it. A finished, edited or imported session asks for a send; the export is read and
/// written to a file away from the main thread, and handed to a background `URLSession`, which iOS
/// carries on with when the phone is locked or Cadence is gone, and holds until there is a signal.
/// What to send is worked out against what the server has accepted (`ServerSync`), so anything missed
/// goes with the next send. Nothing here logs the key or the training.
///
/// The schedule and exercise settings go the same way, whole, whenever a save changes them (`ScheduleEditor`
/// makes them up). If the athlete lets Claude edit the schedule, edits are fetched when Cadence opens, when a
/// session is opened and on the background refresh, and what became of them goes with the next schedule.
@MainActor
@Observable
final class ServerSyncService {
    static let sessionIdentifier = "nz.malin.cadence.fitness.server"
    static let refreshIdentifier = "nz.malin.cadence.fitness.refresh"

    enum Problem: Codable, Equatable {
        case keyRefused, notUnderstood
        case serverBusy(status: Int)
        case rejected(status: Int)
        case unreachable(code: Int)
        case couldNotPrepare

        var message: String {
            switch self {
            case .keyRefused: "The server refused the key, so sending has stopped. Enter the right key, or tap Send now to try this one again."
            case .notUnderstood: "That address answered, but not like a server that takes Cadence's training. Check the address."
            case .serverBusy(let status): "The server had a problem (error \(status)). Cadence will try again."
            case .rejected(413): "The server says there is too much to take at once (error 413)."
            case .rejected(404): "There is nothing at that address (error 404). Check the address."
            case .rejected(let status): "The server would not take your training (error \(status))."
            case .unreachable(NSURLErrorCannotFindHost), .unreachable(NSURLErrorDNSLookupFailed): "Could not find that server. Check the address. Cadence will try again."
            case .unreachable(let code) where (NSURLErrorClientCertificateRequired...NSURLErrorSecureConnectionFailed).contains(code):
                "Could not make a secure connection to the server. Cadence will try again."
            case .unreachable: "Could not reach the server. Cadence will try again."
            case .couldNotPrepare: "Could not get your training ready to send. Cadence will try again."
            }
        }
    }

    /// One request handed to iOS and not yet answered.
    private struct Upload: Codable {
        var fingerprints: [String: String]
        var failures = 0
        /// Set when it holds the schedule rather than finished training.
        var schedule: SentSchedule?
    }

    private struct SentSchedule: Codable {
        var fingerprint: String
        var results: [ScheduleExport.Result]
    }

    /// Everything but the key, kept between launches.
    private struct Saved: Codable {
        var isOn = false
        var address = ""
        var sent = SentSessions()
        var uploads: [String: Upload] = [:]
        var lastSuccess: Date?
        var lastCounts: ServerReply.Counts?
        var problem: Problem?
        var lastAttempt: Date?
        // Optional, since a phone that set this up before the schedule was sent has none of them.
        var letsClaudeEdit: Bool?
        var scheduleAccepted: String?
        var scheduleSentAt: Date?
        /// When the latest schedule was written, so each is later than the one before whatever the clock does.
        var scheduleWrittenAt: Date?
        var scheduleProblem: ScheduleProblem?
        var scheduleRefusedAt: Date?
        var sendsRecovery: Bool?
    }

    enum ScheduleProblem: String, Codable {
        /// The server has nowhere to put it.
        case notSupported
        case failed
    }

    private var saved: Saved
    private(set) var hasKey: Bool
    private(set) var isPreparing = false

    var isOn: Bool { saved.isOn }
    var address: String { saved.address }
    var lastSuccess: Date? { saved.lastSuccess }
    var lastCounts: ServerReply.Counts? { saved.lastCounts }
    var problem: Problem? { saved.problem }
    /// Handed to iOS and not answered yet, which with no signal can be a while.
    var isWaiting: Bool { !saved.uploads.isEmpty }
    /// Whether edits from the server are fetched and made. Off until the athlete turns it on.
    var letsClaudeEdit: Bool { saved.letsClaudeEdit ?? false }
    /// Whether recovery goes with the schedule. It is health data, so it has a switch of its own, off until turned on.
    var sendsRecovery: Bool { saved.sendsRecovery ?? false }
    var scheduleSentAt: Date? { saved.scheduleSentAt }
    var scheduleProblem: ScheduleProblem? { saved.scheduleProblem }
    var isReady: Bool { hasKey && (try? ServerAddress.parse(saved.address).get()) != nil }

    @ObservationIgnored private let container: ModelContainer
    @ObservationIgnored private let folder: URL
    @ObservationIgnored private let key: ServerKey
    @ObservationIgnored private let calendar: Calendar
    @ObservationIgnored private let retryDelay: (Int) -> TimeInterval
    @ObservationIgnored private let receiver = Receiver()
    @ObservationIgnored private let session: URLSession
    @ObservationIgnored private var pending: Task<Void, Never>?
    @ObservationIgnored private var askedAgain = false
    @ObservationIgnored private var askedToForce = false
    @ObservationIgnored private var eventsDelivered: (() -> Void)?
    /// Nil only in tests of finished training alone.
    @ObservationIgnored let schedule: ScheduleEditor?
    /// For edits, which are only worth having while Cadence is running to make them.
    @ObservationIgnored private let fetcher: URLSession
    @ObservationIgnored private var fetching: Task<Void, Never>?
    @ObservationIgnored private var pendingSchedule: Task<Void, Never>?
    @ObservationIgnored private var sendingSchedule: Task<Void, Never>?
    @ObservationIgnored private var scheduleAskedAgain = false
    @ObservationIgnored private var scheduleAskedToForce = false
    @ObservationIgnored private var onScreen: Set<UUID> = []
    @ObservationIgnored private var saves: (any NSObjectProtocol)?

    init(container: ModelContainer, calendar: Calendar = .current, folder: URL = .applicationSupportDirectory.appending(path: "ServerSync", directoryHint: .isDirectory),
         key: ServerKey = ServerKey(), configuration: URLSessionConfiguration = ServerSyncService.backgroundConfiguration,
         fetchConfiguration: URLSessionConfiguration = ServerSyncService.fetchConfiguration,
         schedule: ScheduleEditor? = nil, retryDelay: @escaping (Int) -> TimeInterval = ServerSync.retryDelay(afterFailures:)) {
        self.container = container
        self.schedule = schedule
        fetcher = URLSession(configuration: fetchConfiguration)
        self.calendar = calendar
        self.folder = folder
        self.key = key
        self.retryDelay = retryDelay
        saved = (try? Data(contentsOf: folder.appending(path: "state.json"))).flatMap { try? JSONDecoder().decode(Saved.self, from: $0) } ?? Saved()
        hasKey = key.read() != nil
        // The delegate runs on the main queue, so answers are handled in order beside everything else here.
        session = URLSession(configuration: configuration, delegate: receiver, delegateQueue: .main)
        receiver.service = self
        guard schedule != nil else { return }
        // Every change to the plan or a setting ends in a save, so none can be forgotten.
        saves = NotificationCenter.default.addObserver(forName: ModelContext.didSave, object: container.mainContext, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.requestSchedule() }
        }
    }

    static var fetchConfiguration: URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 15
        configuration.timeoutIntervalForResource = 20
        configuration.tlsMinimumSupportedProtocolVersion = .TLSv12
        return configuration
    }

    static var backgroundConfiguration: URLSessionConfiguration {
        let configuration = URLSessionConfiguration.background(withIdentifier: sessionIdentifier)
        configuration.isDiscretionary = false
        configuration.sessionSendsLaunchEvents = true
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        configuration.tlsMinimumSupportedProtocolVersion = .TLSv12
        return configuration
    }

    // MARK: Setting it up

    /// Saves the address, and the key if a new one was typed. Another address is another server, which
    /// has none of the history yet.
    func save(address: URL, key newKey: String?) throws {
        if let newKey {
            try key.save(newKey)
            hasKey = true
        }
        let text = address.absoluteString
        if text != saved.address {
            saved.address = text
            saved.sent = SentSessions()
            saved.lastSuccess = nil
            saved.lastCounts = nil
            saved.scheduleAccepted = nil
            saved.scheduleSentAt = nil
        }
        saved.problem = nil
        saved.scheduleProblem = nil
        // Anything on its way carries the old address or key.
        cancelUploads()
        store()
        // Even with nothing new, so a new key or address is tried straight away.
        send(force: true)
        sendSchedule(force: true)
    }

    func setOn(_ on: Bool) {
        guard on != saved.isOn, !on || isReady else { return }
        saved.isOn = on
        saved.problem = nil
        if on {
            store()
            send(force: true)
            sendSchedule(force: true)
            scheduleRefresh()
        } else {
            pending?.cancel()
            pendingSchedule?.cancel()
            pendingSchedule = nil
            sendingSchedule?.cancel()
            cancelUploads()
            store()
            BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: Self.refreshIdentifier)
        }
    }

    /// Forgets the key, which also turns sending off.
    func removeKey() {
        setOn(false)
        key.delete()
        hasKey = false
    }

    // MARK: Sending

    /// Asked for when a session is finished or imported. Returns at once.
    func requestSend() { send(after: .seconds(1)) }

    /// Send now: goes even when nothing changed, and tries a refused key once more.
    func sendNow() {
        if saved.problem == .keyRefused { saved.problem = nil }
        send(force: true)
        sendSchedule(force: true)
    }

    /// When Cadence opens. It comes to the front between every set, so a server that is down or up to
    /// date is not asked each time.
    func catchUp() {
        Task {
            // One iOS lost track of would otherwise look as if it were still on its way.
            let live = Set(await session.allTasks.compactMap(\.taskDescription))
            for (id, upload) in saved.uploads where upload.schedule != nil && !live.contains(id) { remove(id) }
            requestSchedule()
        }
        if let last = saved.lastAttempt, abs(last.timeIntervalSinceNow) < 5 * 60 { return }
        send()
    }

    /// The background refresh: the same, but iOS is told when it is done.
    func refresh() async {
        scheduleRefresh()
        send()
        await fetchEdits()
        sendSchedule()
        await pending?.value
        await sendingSchedule?.value
    }

    /// Asks iOS for a turn in the background later. It decides when, if ever.
    func scheduleRefresh() {
        guard isOn else { return }
        let request = BGAppRefreshTaskRequest(identifier: Self.refreshIdentifier)
        request.earliestBeginDate = .now.addingTimeInterval(4 * 60 * 60)
        try? BGTaskScheduler.shared.submit(request)
    }

    private func send(after delay: Duration = .zero, force: Bool = false) {
        guard isOn, saved.problem != .keyRefused else { return }
        // Looked for again, since it cannot be read before the phone's first unlock.
        hasKey = key.read() != nil
        guard isReady else { return }
        askedToForce = askedToForce || force
        guard pending == nil else { askedAgain = true; return }
        // Time to finish getting the file ready if the phone is locked straight after the last set.
        let time = BackgroundTime()
        pending = Task {
            // Several changes at once, an import or a Health sync, go together.
            try? await Task.sleep(for: delay)
            repeat {
                askedAgain = false
                let force = askedToForce
                askedToForce = false
                if !Task.isCancelled { await prepare(force: force) }
            } while askedAgain && !Task.isCancelled
            pending = nil
            time.end()
            // Turned off and on again while this was finishing.
            if askedAgain { askedAgain = false; requestSend() }
        }
    }

    /// Works out what the server is missing and hands it to iOS.
    private func prepare(force: Bool) async {
        guard isOn, let url = try? ServerAddress.parse(saved.address).get(), let secret = key.read() else {
            return
        }
        isPreparing = true
        defer { isPreparing = false }
        // A send already waiting is replaced below, by one that holds everything it did and what changed since.
        let live = Set(await session.allTasks.filter { $0.state == .running || $0.state == .suspended }.compactMap(\.taskDescription))
        do {
            // Saved first, so a session finished a moment ago is in it.
            try container.mainContext.save()
            let bodyweightKg = (try container.mainContext.fetch(FetchDescriptor<AthleteProfile>()).first)?.bodyweightKg ?? 75
            let container = container, calendar = calendar, sent = saved.sent, folder = folder
            let ready = try await Task.detached(priority: .utility) {
                try await Self.write(from: container, sent: sent, bodyweightKg: bodyweightKg, calendar: calendar, force: force, to: folder)
            }.value
            // Turned off, or pointed somewhere else, meanwhile.
            guard !Task.isCancelled, isOn, saved.address == url.absoluteString else { return discard(ready) }
            saved.lastAttempt = .now
            let onTheWay = saved.uploads.filter { live.contains($0.key) && $0.value.schedule == nil }
            // The same training is already waiting for a signal, and has not failed: leave it be.
            if !force, !onTheWay.isEmpty, onTheWay.values.allSatisfy({ $0.failures == 0 }),
               ready.allSatisfy({ batch in batch.fingerprints.allSatisfy { id, print in onTheWay.values.contains { $0.fingerprints[id] == print } } }) {
                discard(ready)
                return store()
            }
            cancelUploads { $0.schedule == nil }
            if ready.isEmpty { saved.problem = nil }
            for batch in ready { saved.uploads[batch.id] = Upload(fingerprints: batch.fingerprints) }
            store()
            for batch in ready { start(batch.id, to: url, key: secret) }
        } catch {
            saved.problem = .couldNotPrepare
            store()
        }
    }

    private struct ReadyBatch: Sendable {
        let id: String
        let fingerprints: [String: String]
    }

    nonisolated private static func write(from container: ModelContainer, sent: SentSessions, bodyweightKg: Double, calendar: Calendar, force: Bool, to folder: URL) async throws -> [ReadyBatch] {
        let sessions = try await HistoryReader(modelContainer: container).exportSessions()
        // The server has no use for bodyweight readings, so none are sent. That also keeps this clear of
        // Health, which cannot be read while the phone is locked.
        let export = TrainingExport(sessions: sessions, bodyweight: [], bodyweightKg: bodyweightKg, since: nil, now: .now, calendar: calendar)
        let recent = calendar.date(byAdding: .day, value: -ServerSync.recentDays, to: .now) ?? .now
        let recentDay = recent.formatted(Date.ISO8601FormatStyle(timeZone: calendar.timeZone).year().month().day())
        let batches = try ServerSync.batches(of: export, sent: sent, recentSince: recentDay, evenIfUnchanged: force)
        guard !batches.isEmpty else { return [] }
        try makeFolder(folder)
        return try batches.map { batch in
            let id = UUID().uuidString
            try batch.body.write(to: file(id, in: folder), options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            return ReadyBatch(id: id, fingerprints: batch.fingerprints)
        }
    }

    private func start(_ id: String, to url: URL, key: String, after delay: TimeInterval = 0) {
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        let task = session.uploadTask(with: request, fromFile: Self.file(id, in: folder))
        task.taskDescription = id
        if delay > 0 { task.earliestBeginDate = .now.addingTimeInterval(delay) }
        task.resume()
    }

    // MARK: Answers

    fileprivate func finished(_ id: String, status: Int?, body: Data, error: URLError?) {
        // One that was replaced or cancelled is no longer listed, and its answer does not matter.
        guard let upload = saved.uploads[id] else { return }
        // Quitting Cadence from the app switcher makes iOS drop what was waiting. That is not the server's doing.
        if error?.code == .cancelled {
            remove(id)
            store()
            return upload.schedule == nil ? requestSend() : requestSchedule()
        }
        if let sent = upload.schedule { return finished(id, sent, upload, status: status, body: body, error: error) }
        let retry: Bool
        // A refused key can come with an error too: the server answers without waiting for the rest of the file.
        if let status, error == nil || ServerReply(status: status, body: body) == .keyRefused {
            switch ServerReply(status: status, body: body) {
            case .accepted(let counts):
                saved.sent.accept(upload.fingerprints)
                saved.lastSuccess = .now
                saved.lastCounts = counts
                saved.problem = nil
                remove(id)
                return store()
            case .keyRefused:
                saved.problem = .keyRefused
                cancelUploads()
                return store()
            case .tryLater(let status): saved.problem = .serverBusy(status: status); retry = true
            case .rejected(let status): saved.problem = .rejected(status: status); retry = false
            case .notUnderstood: saved.problem = .notUnderstood; retry = false
            }
        } else {
            saved.problem = .unreachable(code: error?.errorCode ?? NSURLErrorUnknown)
            retry = true
        }
        // A rejected send would only be rejected again. It goes with the next change, or when Cadence next opens.
        retry ? tryAgain(id) : give(up: id)
    }

    private func give(up id: String) {
        remove(id)
        store()
    }

    private func tryAgain(_ id: String) {
        guard isOn, var upload = saved.uploads[id], let url = try? ServerAddress.parse(saved.address).get(), let secret = key.read(),
              FileManager.default.fileExists(atPath: Self.file(id, in: folder).path) else { return give(up: id) }
        upload.failures += 1
        saved.uploads[id] = upload
        store()
        start(id, to: upload.schedule == nil ? url : ServerAddress.beside(url, "schedule"), key: secret, after: retryDelay(upload.failures))
    }

    // MARK: The schedule

    /// Lets Claude edit the schedule, or stops it. The server hears at once, and drops what it was holding when it is off.
    func setLetsClaudeEdit(_ on: Bool) {
        guard on != letsClaudeEdit else { return }
        saved.letsClaudeEdit = on
        store()
        sendSchedule(force: true)
    }

    /// Sends recovery with the schedule, or stops. The server hears at once, and deletes what it has when it is off.
    func setSendsRecovery(_ on: Bool) {
        guard on != sendsRecovery else { return }
        saved.sendsRecovery = on
        store()
        sendSchedule(force: true)
    }

    /// Asked for after every save. Several close together, a week being planned, go as one.
    func requestSchedule() {
        guard schedule != nil, isOn, pendingSchedule == nil else { return }
        let time = BackgroundTime()
        pendingSchedule = Task {
            try? await Task.sleep(for: .seconds(1))
            time.end()
            guard !Task.isCancelled else { return }
            pendingSchedule = nil
            sendSchedule()
        }
    }

    /// Brings the preview of the days not planned yet up to date, then hands over the schedule.
    private func sendSchedule(force: Bool = false) {
        guard let schedule, isOn, saved.problem != .keyRefused else { return }
        scheduleAskedToForce = scheduleAskedToForce || force
        guard sendingSchedule == nil else { scheduleAskedAgain = true; return }
        let time = BackgroundTime()
        sendingSchedule = Task {
            repeat {
                scheduleAskedAgain = false
                await schedule.refreshPreview()
                guard !Task.isCancelled else { break }
                let force = scheduleAskedToForce
                scheduleAskedToForce = false
                handOverSchedule(force: force)
            } while scheduleAskedAgain
            sendingSchedule = nil
            time.end()
            // Turned off and on again while this was finishing.
            if scheduleAskedAgain { scheduleAskedAgain = false; sendSchedule() }
        }
    }

    /// Hands the whole schedule to iOS, unless the server has this one or it is already on its way.
    private func handOverSchedule(force: Bool) {
        guard let schedule, isOn, saved.problem != .keyRefused, let url = try? ServerAddress.parse(saved.address).get(), let secret = key.read() else { return }
        // A server with nowhere to put it is asked again tomorrow.
        if !force, saved.scheduleProblem == .notSupported, let refused = saved.scheduleRefusedAt, abs(refused.timeIntervalSinceNow) < 24 * 60 * 60 { return }
        do {
            let now = max(Date.now, (saved.scheduleWrittenAt ?? .distantPast).addingTimeInterval(0.001))
            var export = schedule.export(editing: letsClaudeEdit, sharesRecovery: sendsRecovery)
            export.sentAt = ScheduleExport.moment(now)
            let sent = SentSchedule(fingerprint: try export.fingerprint(), results: export.results)
            let isOnTheWay = saved.uploads.values.contains { $0.failures == 0 && $0.schedule?.fingerprint == sent.fingerprint && $0.schedule?.results == sent.results }
            guard force || !((sent.fingerprint == saved.scheduleAccepted && sent.results.isEmpty && !saved.uploads.values.contains { $0.schedule != nil }) || isOnTheWay) else { return }
            try Self.makeFolder(folder)
            let id = UUID().uuidString
            try export.json().write(to: Self.file(id, in: folder), options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            cancelUploads { $0.schedule != nil }
            saved.scheduleWrittenAt = now
            saved.uploads[id] = Upload(fingerprints: [:], schedule: sent)
            store()
            start(id, to: ServerAddress.beside(url, "schedule"), key: secret)
        } catch {
            saved.scheduleProblem = .failed
            store()
        }
    }

    private func finished(_ id: String, _ sent: SentSchedule, _ upload: Upload, status: Int?, body: Data, error: URLError?) {
        guard let status, error == nil || status == 401 || status == 403 else {
            saved.scheduleProblem = .failed
            return tryAgain(id)
        }
        switch ScheduleReply(status: status, body: body) {
        case .accepted:
            saved.scheduleAccepted = sent.fingerprint
            saved.scheduleSentAt = .now
            saved.scheduleProblem = nil
            give(up: id)
            if !sent.results.isEmpty { schedule?.markReported(sent.results) }
        case .keyRefused:
            saved.problem = .keyRefused
            cancelUploads()
            store()
        case .tryLater:
            saved.scheduleProblem = .failed
            tryAgain(id)
        case .notSupported:
            saved.scheduleProblem = .notSupported
            saved.scheduleRefusedAt = .now
            give(up: id)
        case .rejected:
            saved.scheduleProblem = .failed
            give(up: id)
        }
    }

    // MARK: Edits

    /// Fetches the edits the server is holding and makes the ones that can be made. Failing is fine: they stay on
    /// the server, and Cadence asks again next time.
    func fetchEdits() async {
        if let fetching { return await fetching.value }
        guard let schedule, isOn, letsClaudeEdit, saved.problem != .keyRefused, let url = try? ServerAddress.parse(saved.address).get(), let secret = key.read() else { return }
        let task = Task {
            var request = URLRequest(url: ServerAddress.beside(url, "edits"))
            request.setValue("Bearer \(secret)", forHTTPHeaderField: "Authorization")
            guard let (data, response) = try? await fetcher.data(for: request), let status = (response as? HTTPURLResponse)?.statusCode else { return }
            if status == 401 || status == 403 {
                saved.problem = .keyRefused
                cancelUploads()
                return store()
            }
            // Turned off, or pointed somewhere else, meanwhile.
            guard status == 200, isOn, letsClaudeEdit, saved.address == url.absoluteString, let waiting = ScheduleEdit.waiting(in: data) else { return }
            if schedule.apply(waiting) { sendSchedule() }
        }
        fetching = task
        await task.value
        fetching = nil
    }

    /// A session came on screen: a last look for edits to it, for three seconds at most. Nothing waits, and
    /// after that, or once the athlete touches it, it does not change until they leave.
    func opened(_ session: TrainingSession) async {
        guard let schedule, session.status == .planned else { return }
        let id = session.id
        Task {
            await fetchEdits()
            if onScreen.contains(id) { schedule.hold(id) }
        }
        onScreen.insert(id)
        try? await Task.sleep(for: .seconds(3))
        if onScreen.contains(id) { schedule.hold(id) }
    }

    func touched(_ session: TrainingSession) { schedule?.hold(session.id) }

    func closed(_ session: TrainingSession) {
        onScreen.remove(session.id)
        schedule?.release(session.id)
        if schedule?.hasDeferred == true { Task { await fetchEdits() } }
    }

    /// iOS started Cadence to hear how a send went. The answers follow, then `finishedEvents`.
    func handleEvents(_ delivered: @escaping () -> Void) { eventsDelivered = delivered }

    fileprivate func finishedEvents() {
        eventsDelivered?()
        eventsDelivered = nil
    }

    // MARK: Files

    private func cancelUploads(where matches: (Upload) -> Bool = { _ in true }) {
        let ids = Set(saved.uploads.filter { matches($0.value) }.keys)
        guard !ids.isEmpty else { return }
        for id in ids { remove(id) }
        let session = session
        Task { for task in await session.allTasks where task.taskDescription.map(ids.contains) == true { task.cancel() } }
    }

    private func remove(_ id: String) {
        saved.uploads[id] = nil
        try? FileManager.default.removeItem(at: Self.file(id, in: folder))
    }

    private func discard(_ batches: [ReadyBatch]) {
        for batch in batches { try? FileManager.default.removeItem(at: Self.file(batch.id, in: folder)) }
    }

    private func store() {
        try? Self.makeFolder(folder)
        try? JSONEncoder().encode(saved).write(to: folder.appending(path: "state.json"), options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }

    nonisolated private static func file(_ id: String, in folder: URL) -> URL { folder.appending(path: "\(id).json") }

    /// Left out of backups: a phone restored from one starts switched off, with no copies of training lying about.
    nonisolated private static func makeFolder(_ folder: URL) throws {
        guard !FileManager.default.fileExists(atPath: folder.path) else { return }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var folder = folder
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try folder.setResourceValues(values)
    }

    /// Hears from `URLSession`, on the main queue.
    private final class Receiver: NSObject, URLSessionDataDelegate, @unchecked Sendable {
        @MainActor weak var service: ServerSyncService?
        @MainActor private var bodies: [Int: Data] = [:]

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            let task = dataTask.taskIdentifier
            MainActor.assumeIsolated {
                // The answer is three numbers. Whatever else a wrong address sends back is not kept.
                if bodies[task, default: Data()].count < 64_000 { bodies[task, default: Data()].append(data) }
            }
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
            let number = task.taskIdentifier, id = task.taskDescription, status = (task.response as? HTTPURLResponse)?.statusCode
            let failure = error.map { $0 as? URLError ?? URLError(.unknown) }
            MainActor.assumeIsolated {
                let body = bodies.removeValue(forKey: number) ?? Data()
                guard let id else { return }
                service?.finished(id, status: status, body: body, error: failure)
            }
        }

        func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
            MainActor.assumeIsolated { service?.finishedEvents() }
        }
    }
}

/// Asks iOS for a little longer when Cadence leaves the screen, and gives it back when done or out of time.
@MainActor
private final class BackgroundTime {
    private var id = UIBackgroundTaskIdentifier.invalid

    init() {
        id = UIApplication.shared.beginBackgroundTask { [weak self] in MainActor.assumeIsolated { self?.end() } }
    }

    func end() {
        guard id != .invalid else { return }
        UIApplication.shared.endBackgroundTask(id)
        id = .invalid
    }
}

/// iOS starts Cadence in the background to hand over a finished send, through the app delegate.
final class AppDelegate: NSObject, UIApplicationDelegate {
    weak var server: ServerSyncService?

    func application(_ application: UIApplication, handleEventsForBackgroundURLSession identifier: String, completionHandler: @escaping () -> Void) {
        guard identifier == ServerSyncService.sessionIdentifier, let server else { return completionHandler() }
        server.handleEvents(completionHandler)
    }
}
