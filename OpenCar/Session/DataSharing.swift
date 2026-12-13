/// "Share sessions with AutoMulti anonymously": the one thing this app sends anywhere on its own, and only
/// when the person has said yes.
///
/// Off until they say so. While it is off, a finished session is never written anywhere it could be sent
/// from, and the question is put in the session itself — a tick box on the live screen — for at most five
/// sessions, and then never again: asking for ever is nagging, and someone who wants it later will find it
/// in Profile. Ticking the box once turns it on for good, which is what the box says; Profile turns it on
/// and off at any time.
///
/// What is sent is in `ShareBuilder` and `docs/data-sharing.md` in the website repository: the session,
/// the car as it described itself, and the raw adapter traffic with the VIN's serial taken out on the
/// phone. It is tied to nothing but `install_id`, a random UUID made here, which is also the key for
/// deleting everything shared so far.
///
/// Sending is one gzip'd POST per session, when the session ends; a session that cannot go now waits in
/// `ShareQueue` and is tried again when the app opens or comes back to the front, and after the next
/// session. A session often ends because the phone was locked, so iOS is asked for the few seconds that
/// finishing the send takes (`BackgroundTime`); nothing runs in the background beyond that.
import UIKit

@MainActor
final class DataSharing: ObservableObject {
    static let shared = DataSharing()

    static let endpoint = URL(string: "https://api.automulti.com")!
    /// How many sessions get the tick box before the app stops asking.
    static let maxOffers = 5

    @Published private(set) var enabled: Bool
    @Published private(set) var deleting = false

    let queue = ShareQueue()
    private let uploader: ShareUploader

    private init() {
        enabled = ShareSettings.enabled
        uploader = ShareUploader(queue: queue, endpoint: Self.endpoint)
    }

    // MARK: - Consent

    func setEnabled(_ on: Bool) {
        ShareSettings.enabled = on
        enabled = on
        if on {
            flush()
        } else {
            // Off means nothing waiting to go, not just nothing new.
            queue.purge()
        }
    }

    /// Called once when a session goes live. True if this session should show the tick box, and counts it
    /// against the five if so.
    func offerForNewSession() -> Bool {
        guard !enabled, ShareSettings.offersShown < Self.maxOffers else { return false }
        ShareSettings.offersShown += 1
        return true
    }

    // MARK: - Sending

    /// The session has ended. If sharing is on, build the payload away from the main thread, queue it and
    /// try to send everything that is waiting.
    func sessionEnded(_ capture: ShareCapture) {
        #if targetEnvironment(simulator)
        // The iOS Simulator has no Bluetooth, so a session there is the fake adapter. Never a car.
        return
        #else
        guard enabled else { return }
        let client = Self.client()
        let installID = ShareSettings.installID
        let queue = self.queue
        let uploader = self.uploader
        // Asked for here, before anything else: when the app is being suspended, this call is still inside
        // the scene-phase change, and a moment later it would be too late to ask.
        let time = BackgroundTime("share.send")
        Task.detached(priority: .utility) {
            await Self.queueAndSend(capture, installID: installID, client: client, queue: queue, uploader: uploader)
            await time.end()
        }
        #endif
    }

    private nonisolated static func queueAndSend(
        _ capture: ShareCapture, installID: String, client: SharePayload.Client,
        queue: ShareQueue, uploader: ShareUploader
    ) async {
        do {
            guard let payload = try ShareBuilder.build(capture, installID: installID, client: client),
                  let fitted = try ShareEncoding.fit(payload)
            else { return }
            // Sharing may have been turned off while this was being built.
            guard ShareSettings.enabled else { return }
            try queue.enqueue(fitted.payload)
        } catch {
            return
        }
        await uploader.flush()
    }

    /// Tries whatever is queued. At launch, when the app comes back to the front, and after each session.
    func flush() {
        guard enabled else { return }
        let uploader = self.uploader
        Task.detached(priority: .utility) { await uploader.flush() }
    }

    // MARK: - Deleting

    enum DeleteError: LocalizedError {
        case server(Int)
        case network(String)

        var errorDescription: String? {
            switch self {
            case .server(let s): return String(format: String(localized: "SHARE_DELETE_FAILED_STATUS"), s)
            case .network(let m): return String(format: String(localized: "SHARE_DELETE_FAILED"), m)
            }
        }
    }

    /// Asks the server to delete every session sent under this install, then starts a new install id.
    ///
    /// The id is replaced only after the server confirms. Replacing it first would leave the old sessions
    /// on the server under an id nobody holds any more — undeletable, which is the opposite of the point.
    func deleteSharedData() async throws {
        deleting = true
        defer { deleting = false }
        // Nothing queued may go out under the old id after its data was deleted.
        queue.purge()
        guard ShareSettings.hasInstallID else { return }
        let id = ShareSettings.installID
        var request = URLRequest(url: Self.endpoint.appendingPathComponent("v1/installs/\(id)"))
        request.httpMethod = "DELETE"
        request.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        request.timeoutInterval = 30
        do {
            let (_, response) = try await ShareUploader.session.data(for: request)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            // 404: the server has nothing under this id, which is the state that was asked for.
            guard (200..<300).contains(status) || status == 404 else { throw DeleteError.server(status) }
        } catch let e as DeleteError {
            throw e
        } catch {
            throw DeleteError.network(error.localizedDescription)
        }
        ShareSettings.resetInstallID()
    }

    // MARK: - Who is asking

    nonisolated static var appVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0"
    }

    nonisolated static var userAgent: String { "AutoMulti-ios/\(appVersion)" }

    nonisolated static func client() -> SharePayload.Client {
        let v = ProcessInfo.processInfo.operatingSystemVersion
        let os = v.patchVersion > 0
            ? "\(v.majorVersion).\(v.minorVersion).\(v.patchVersion)"
            : "\(v.majorVersion).\(v.minorVersion)"
        return SharePayload.Client(
            appVersion: appVersion, osVersion: os, locale: Locale.current.identifier(.bcp47))
    }
}

// MARK: - Stored settings

/// UserDefaults rather than the database's `app_settings`: "Delete all data" in Profile empties that
/// table, and deleting the readings on this phone is not the same decision as withdrawing consent or
/// forgetting the id the shared data was sent under. Read from any thread; UserDefaults is safe for that.
enum ShareSettings {
    private static let enabledKey = "share.enabled"
    private static let installKey = "share.installID"
    private static let offersKey = "share.offersShown"
    private static let ownerKeyKey = "share.ownerKey"

    static var enabled: Bool {
        get { UserDefaults.standard.bool(forKey: enabledKey) }
        set { UserDefaults.standard.set(newValue, forKey: enabledKey) }
    }

    static var offersShown: Int {
        get { UserDefaults.standard.integer(forKey: offersKey) }
        set { UserDefaults.standard.set(newValue, forKey: offersKey) }
    }

    /// The product owner's own key (entered in a hidden Profile field, never in the repo). Uploads made with it keep
    /// the owner's own text (fault snapshots) unmasked; the API accepts that only if the key matches its secret.
    static var ownerKey: String? {
        get {
            let k = UserDefaults.standard.string(forKey: ownerKeyKey)?.trimmingCharacters(in: .whitespacesAndNewlines)
            return (k?.isEmpty ?? true) ? nil : k
        }
        set {
            let k = newValue?.trimmingCharacters(in: .whitespacesAndNewlines)
            if let k, !k.isEmpty { UserDefaults.standard.set(k, forKey: ownerKeyKey) }
            else { UserDefaults.standard.removeObject(forKey: ownerKeyKey) }
        }
    }

    /// Made the first time it is needed, so an install that never shares never has one.
    static var installID: String {
        if let id = UserDefaults.standard.string(forKey: installKey), UUID(uuidString: id) != nil {
            return id
        }
        let id = UUID().uuidString.lowercased()
        UserDefaults.standard.set(id, forKey: installKey)
        return id
    }

    /// Whether anything can have been shared from this install. An id is only made when a session is
    /// about to be sent, so without one there is nothing on the server to delete.
    static var hasInstallID: Bool {
        UserDefaults.standard.string(forKey: installKey) != nil
    }

    static func resetInstallID() {
        UserDefaults.standard.removeObject(forKey: installKey)
    }
}

/// Sends what is queued, one session at a time. An actor so that a launch flush and an end-of-session
/// flush cannot send the same file twice at once.
actor ShareUploader {
    /// Ephemeral: no cookies, no cache, nothing about these requests kept on the phone.
    static let session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.httpCookieStorage = nil
        c.urlCache = nil
        c.timeoutIntervalForRequest = 60
        return URLSession(configuration: c)
    }()

    private let queue: ShareQueue
    private let send: Send
    private var running: Task<Void, Never>?
    private var again = false

    /// The status code, or nil if nothing came back; and Retry-After in seconds if the server sent one.
    typealias Send = @Sendable (Data) async -> (Int?, Double?)

    init(queue: ShareQueue, endpoint: URL) {
        self.init(queue: queue, send: { await Self.post($0, to: endpoint) })
    }

    init(queue: ShareQueue, send: @escaping Send) {
        self.queue = queue
        self.send = send
    }

    /// Returns when the queue has been gone through. A call that arrives while a pass is running is not
    /// dropped: it asks for one more pass and waits for it. Otherwise a session queued mid-pass, or a
    /// return to the front while a send cut off by suspension is still failing, would wait for next time.
    func flush() async {
        if let running {
            again = true
            await running.value
            return
        }
        let pass = Task {
            repeat {
                again = false
                await sendQueued()
            } while again
            running = nil
        }
        running = pass
        await pass.value
    }

    private func sendQueued() async {
        for id in queue.pending() {
            guard ShareSettings.enabled else { return }
            guard let (stored, storedMeta) = queue.load(id) else { queue.remove(id); continue }
            let now = Date().timeIntervalSince1970
            if storedMeta.nextAttemptAt > now { continue }

            var payload = stored
            // Always the current id: a queue that outlived a deletion was purged, so this is the same id
            // in every normal case, and never an id the person has already asked to forget.
            payload.installID = ShareSettings.installID
            var meta = storedMeta
            var offline = false
            // A 413 is answered by cutting and sending again straight away, a few times at most.
            attempt: for _ in 0..<6 {
                guard let fitted = try? ShareEncoding.fit(payload) else { queue.remove(id); break }
                let (status, retryAfter) = await send(fitted.body)
                switch ShareRetry.decide(
                    status: status, retryAfter: retryAfter, meta: meta, now: Date().timeIntervalSince1970) {
                case .done, .drop:
                    queue.remove(id)
                case .retry(let at):
                    meta.attempts += 1
                    meta.nextAttemptAt = at
                    queue.update(meta, for: id)
                    offline = status == nil
                case .shrink:
                    guard let smaller = ShareEncoding.shrink(fitted.payload, by: 0.5) else {
                        queue.remove(id)
                        break attempt
                    }
                    payload = smaller
                    try? queue.replace(smaller)
                    continue attempt
                }
                break attempt
            }
            // No answer at all: the rest would fail the same way. The next launch or session tries again.
            if offline { return }
        }
    }

    private static func post(_ body: Data, to endpoint: URL) async -> (Int?, Double?) {
        var request = URLRequest(url: endpoint.appendingPathComponent("v1/sessions"))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("gzip", forHTTPHeaderField: "Content-Encoding")
        request.setValue(DataSharing.userAgent, forHTTPHeaderField: "User-Agent")
        if let key = ShareSettings.ownerKey { request.setValue(key, forHTTPHeaderField: "X-Owner-Key") }
        do {
            let (_, response) = try await session.upload(for: request, from: body)
            guard let http = response as? HTTPURLResponse else { return (nil, nil) }
            let retryAfter = (http.value(forHTTPHeaderField: "Retry-After")).flatMap(Double.init)
            return (http.statusCode, retryAfter)
        } catch {
            return (nil, nil)
        }
    }
}

/// The short while iOS grants an app that is leaving the screen to finish what it started. Given back as
/// soon as the work is done, or when iOS says time is up; an unfinished send stays in the queue.
@MainActor
final class BackgroundTime {
    private var id = UIBackgroundTaskIdentifier.invalid

    init(_ name: String) {
        id = UIApplication.shared.beginBackgroundTask(withName: name) { [weak self] in
            MainActor.assumeIsolated { self?.end() }
        }
    }

    func end() {
        guard id != .invalid else { return }
        UIApplication.shared.endBackgroundTask(id)
        id = .invalid
    }
}
