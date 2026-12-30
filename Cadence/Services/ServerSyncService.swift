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

    init(container: ModelContainer, calendar: Calendar = .current, folder: URL = .applicationSupportDirectory.appending(path: "ServerSync", directoryHint: .isDirectory),
         key: ServerKey = ServerKey(), configuration: URLSessionConfiguration = ServerSyncService.backgroundConfiguration,
         retryDelay: @escaping (Int) -> TimeInterval = ServerSync.retryDelay(afterFailures:)) {
        self.container = container
        self.calendar = calendar
        self.folder = folder
        self.key = key
        self.retryDelay = retryDelay
        saved = (try? Data(contentsOf: folder.appending(path: "state.json"))).flatMap { try? JSONDecoder().decode(Saved.self, from: $0) } ?? Saved()
        hasKey = key.read() != nil
        // The delegate runs on the main queue, so answers are handled in order beside everything else here.
        session = URLSession(configuration: configuration, delegate: receiver, delegateQueue: .main)
        receiver.service = self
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
        }
        saved.problem = nil
        // Anything on its way carries the old address or key.
        cancelUploads()
        store()
        // Even with nothing new, so a new key or address is tried straight away.
        send(force: true)
    }

    func setOn(_ on: Bool) {
        guard on != saved.isOn, !on || isReady else { return }
        saved.isOn = on
        saved.problem = nil
        if on {
            store()
            send(force: true)
            scheduleRefresh()
        } else {
            pending?.cancel()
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
    }

    /// When Cadence opens. It comes to the front between every set, so a server that is down or up to
    /// date is not asked each time.
    func catchUp() {
        if let last = saved.lastAttempt, abs(last.timeIntervalSinceNow) < 5 * 60 { return }
        send()
    }

    /// The background refresh: the same, but iOS is told when it is done.
    func refresh() async {
        scheduleRefresh()
        send()
        await pending?.value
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
            let onTheWay = saved.uploads.filter { live.contains($0.key) }
            // The same training is already waiting for a signal, and has not failed: leave it be.
            if !force, !onTheWay.isEmpty, onTheWay.values.allSatisfy({ $0.failures == 0 }),
               ready.allSatisfy({ batch in batch.fingerprints.allSatisfy { id, print in onTheWay.values.contains { $0.fingerprints[id] == print } } }) {
                discard(ready)
                return store()
            }
            cancelUploads()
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
        guard var upload = saved.uploads[id] else { return }
        // Quitting Cadence from the app switcher makes iOS drop what was waiting. That is not the server's doing.
        if error?.code == .cancelled {
            remove(id)
            store()
            return requestSend()
        }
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
        guard retry, isOn, let url = try? ServerAddress.parse(saved.address).get(), let secret = key.read(),
              FileManager.default.fileExists(atPath: Self.file(id, in: folder).path) else {
            remove(id)
            return store()
        }
        upload.failures += 1
        saved.uploads[id] = upload
        store()
        start(id, to: url, key: secret, after: retryDelay(upload.failures))
    }

    /// iOS started Cadence to hear how a send went. The answers follow, then `finishedEvents`.
    func handleEvents(_ delivered: @escaping () -> Void) { eventsDelivered = delivered }

    fileprivate func finishedEvents() {
        eventsDelivered?()
        eventsDelivered = nil
    }

    // MARK: Files

    private func cancelUploads() {
        let ids = Set(saved.uploads.keys)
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
