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
    let pending = SharePending()
    let journal = ShareJournal.shared
    private let uploader: ShareUploader

    private init() {
        enabled = ShareSettings.enabled
        uploader = ShareUploader(queue: queue, endpoint: Self.endpoint)
        _ = Self.launchedAt
    }

    /// When this run of the app began (as near as it can be told): a session that started before it and has no
    /// end was left by an earlier run, never one of this run's.
    nonisolated static let launchedAt = Date().timeIntervalSince1970

    // MARK: - Consent

    func setEnabled(_ on: Bool) {
        ShareSettings.enabled = on
        enabled = on
        if on {
            ShareSettings.enabledSince = Date().timeIntervalSince1970
            flush()
        } else {
            // Off means nothing waiting to go, not just nothing new.
            queue.purge()
            pending.purge()
            TrafficParts.shared.purge()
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
        let pending = self.pending
        let journal = self.journal
        let uploader = self.uploader
        // Asked for here, before anything else: when the app is being suspended, this call is still inside
        // the scene-phase change, and a moment later it would be too late to ask.
        let time = BackgroundTime("share.send")
        // Until it is built and queued, a launch or return flush must not take this session for one iOS ended
        // (its checkpoint copy) or for an unshared one (the database): either would send a second, poorer copy.
        ShareInFlight.shared.insert(capture.sessionID)
        Task.detached(priority: .utility) {
            defer { ShareInFlight.shared.remove(capture.sessionID) }
            // To disk first (a moment), so that a suspension or a closed app during the build (seconds) does
            // not lose the session: what is left in `pending` is built at the next launch or return.
            let stored = capture.persistable(storedVIN: ShareBuilder.storedVIN(sessionID: capture.sessionID))
            do {
                try pending.save(stored)
                // The session ended normally: its checkpoint copy is replaced by the finished capture, and only
                // once that is on disk, so that there is never a moment with neither.
                pending.removeCheckpoint(capture.sessionID)
            } catch {
                journal.record(capture.sessionID, .queued, "not saved before building: \(error.localizedDescription)")
            }
            Self.buildAndQueue(stored, installID: installID, client: client,
                               queue: queue, pending: pending, journal: journal)
            await uploader.flush()
            await time.end()
        }
        #endif
    }

    /// One capture into the queue. Its `pending` file goes once the payload is queued, or once it is clear
    /// it never will be (said so in the journal); a failed build is tried again, a few times.
    nonisolated static func buildAndQueue(
        _ capture: ShareCapture, installID: String, client: SharePayload.Client,
        queue: ShareQueue, pending: SharePending, journal: ShareJournal, parts: TrafficParts = .shared
    ) {
        let id = capture.sessionID
        do {
            guard var payload = try ShareBuilder.build(capture, installID: installID, client: client) else {
                pending.remove(id)
                journal.record(id, .skipped, "simulated, a test adapter, or no stored session")
                return
            }
            guard let fitted = try ShareEncoding.fit(payload) else {
                pending.remove(id)
                journal.record(id, .failed, "too large to send even after cutting")
                return
            }
            // Sharing may have been turned off while this was being built.
            guard ShareSettings.enabled else { pending.remove(id); return }
            // v4: every line of the contact, from its spool file, cut into parts that follow the session.
            var ready = fitted.payload
            let spool = capture.trafficFile ?? id
            if capture.fromStore, let kept = parts.meta(id) {
                // Sent again from the database (the report, or found unshared) while its parts, cut when the
                // session ended, are still waiting: those are the parts, not a second cut of the same spool.
                ready.trafficParts = kept.of
            } else if capture.fromStore, parts.isStoring(id) {
                ready.trafficParts = nil
            } else if TrafficSpool.exists(spool) {
                let vin = payload.vehicle.vin
                let n = (try? parts.store(id, spool: spool, vin: vin, scrub: ShareBuilder.partScrub(capture, vin: vin))) ?? 0
                ready.trafficParts = n > 0 ? n : nil
            }
            payload = ready
            try queue.enqueue(payload)
            pending.remove(id)
            journal.record(id, .queued)
            journal.markHandled(id)
        } catch {
            let tries = pending.recordFailure(id)
            if tries >= SharePending.maxTries {
                pending.remove(id)
                journal.record(id, .failed, "could not be built (\(tries)×): \(error.localizedDescription)")
            } else {
                journal.record(id, .queued, "build failed, tried again later: \(error.localizedDescription)")
            }
        }
    }

    /// A copy of an open session, written at its checkpoint (`SharePending.saveCheckpoint`). Nothing when
    /// sharing is off. Shared only if the session never ends normally.
    func checkpoint(_ capture: ShareCapture) {
        #if targetEnvironment(simulator)
        return
        #else
        guard enabled else { return }
        let pending = self.pending
        let journal = self.journal
        let time = BackgroundTime("share.checkpoint")
        Task.detached(priority: .utility) {
            let stored = capture.persistable(storedVIN: ShareBuilder.storedVIN(sessionID: capture.sessionID))
            do {
                try pending.saveCheckpoint(stored)
            } catch {
                journal.record(capture.sessionID, .queued, "checkpoint copy not saved: \(error.localizedDescription)")
            }
            await time.end()
        }
        #endif
    }

    /// Builds what an earlier run left unbuilt, then tries whatever is queued. At launch, when the app comes
    /// back to the front, and after each session. `openSession`: the stored session still running, if any;
    /// its checkpoint copy is left alone and it is not taken for an unshared one.
    func flush(openSession: String? = nil) {
        // Spool files of sessions never sent (sharing off, or the send gave up) are not kept for ever.
        TrafficSpool.purge(olderThan: TrafficParts.maxAge, keep: openSession)
        guard enabled else { return }
        let launchedAt = Self.launchedAt
        let uploader = self.uploader
        let queue = self.queue
        let pending = self.pending
        let journal = self.journal
        let installID = ShareSettings.installID
        let client = Self.client()
        Task.detached(priority: .utility) {
            // Sessions iOS ended before they could finish: their checkpoint copy, traffic and all.
            // A copy written just after its session ended normally (it raced the end) is stale: dropped.
            for id in pending.adoptCheckpoints(except: openSession,
                                               skip: { journal.isHandled($0) || ShareInFlight.shared.contains($0) }) {
                journal.record(id, .queued, "the app was closed before the session ended; sent from its checkpoint")
            }
            Self.buildPending(installID: installID, client: client, queue: queue, pending: pending, journal: journal)
            // A session an earlier run never closed (killed before its first checkpoint) gets an end, so that
            // it can be found below.
            Self.closeDangling(except: openSession, startedBefore: launchedAt)
            // And any closed session with no copy at all and no share on record: from the database.
            Self.recoverUnshared(openSession: openSession, installID: installID, client: client,
                                 queue: queue, pending: pending, journal: journal)
            await uploader.flush()
        }
    }

    /// Sessions an earlier run left without an end (`ended_at` NULL: the app was killed in the foreground
    /// before any checkpoint) are closed at their last sample, or at their start when they have none. Never the
    /// open session, and never one that started in this run. Returns how many were closed.
    @discardableResult
    nonisolated static func closeDangling(except openSession: String?, startedBefore: Double,
                                          database: Database = .shared) -> Int {
        guard let rows = try? database.query(
            "SELECT id FROM diagnostic_sessions WHERE ended_at IS NULL AND started_at < ?", [.real(startedBefore)])
        else { return 0 }
        var closed = 0
        for row in rows {
            guard let id = row["id"]?.stringValue else { continue }
            if let openSession, openSession.caseInsensitiveCompare(id) == .orderedSame { continue }
            let changed = try? database.run(
                """
                UPDATE diagnostic_sessions SET ended_at = COALESCE(
                  (SELECT MAX(ts) FROM telemetry_samples WHERE session_id = ?), started_at)
                WHERE id = ? AND ended_at IS NULL
                """, [.text(id), .text(id)])
            if (changed ?? 0) > 0 { closed += 1 }
        }
        return closed
    }

    /// Closed sessions on this phone that started while sharing was on, within the last 7 days, and that
    /// were never queued, sent or skipped (`ShareJournal.isHandled`): built from the database, like "send again".
    /// The safety net for a session ended in a way that took no copy (an app killed before its first
    /// checkpoint, or a version older than the checkpoint copies).
    nonisolated static func recoverUnshared(openSession: String?, installID: String, client: SharePayload.Client,
                                            queue: ShareQueue, pending: SharePending, journal: ShareJournal,
                                            now: Double = Date().timeIntervalSince1970,
                                            database: Database = .shared) {
        guard ShareSettings.enabled else { return }
        let since = max(ShareSettings.enabledSinceOrNow, now - ShareRetry.maxAge)
        guard let rows = try? database.query(
            "SELECT id, started_at FROM diagnostic_sessions WHERE ended_at IS NOT NULL AND started_at >= ? "
                + "AND COALESCE(data_source, '') <> 'simulator' ORDER BY started_at",
            [.real(since)]) else { return }
        let queued = Set(queue.pending().map { $0.lowercased() })
        for row in rows {
            guard let id = row["id"]?.stringValue, let started = row["started_at"]?.doubleValue else { continue }
            if let openSession, openSession.caseInsensitiveCompare(id) == .orderedSame { continue }
            if journal.isHandled(id) || ShareInFlight.shared.contains(id) || pending.holds(id)
                || queued.contains(id.lowercased()) { continue }
            journal.record(id, .queued, "found unshared at launch; sent from the database (no traffic)")
            buildAndQueue(ShareCapture.fromStore(sessionID: id, startedAt: Date(timeIntervalSince1970: started)),
                          installID: installID, client: client, queue: queue, pending: pending, journal: journal)
        }
    }

    nonisolated static func buildPending(installID: String, client: SharePayload.Client,
                                         queue: ShareQueue, pending: SharePending, journal: ShareJournal,
                                         now: Double = Date().timeIntervalSince1970) {
        for (id, savedAt) in pending.pending() {
            guard ShareSettings.enabled else { return }
            if now - savedAt >= SharePending.maxAge {
                pending.remove(id)
                journal.record(id, .failed, "waited more than 7 days to be built")
                continue
            }
            guard let capture = pending.load(id) else {
                pending.remove(id)
                journal.record(id, .failed, "its saved copy could not be read")
                continue
            }
            buildAndQueue(capture, installID: installID, client: client, queue: queue, pending: pending, journal: journal)
        }
    }

    /// Sends one stored session again, from its report: for a session that ended before it could be
    /// shared (or was not, for any reason). What is in the database goes; the traffic and module results,
    /// which lived only in memory, cannot. A session the server already has is answered as a duplicate.
    func shareAgain(sessionID: String, startedAt: Date) {
        guard enabled else { return }
        let capture = ShareCapture.fromStore(sessionID: sessionID, startedAt: startedAt)
        let installID = ShareSettings.installID
        let client = Self.client()
        let queue = self.queue
        let pending = self.pending
        let journal = self.journal
        let uploader = self.uploader
        Task.detached(priority: .userInitiated) {
            Self.buildAndQueue(capture, installID: installID, client: client,
                               queue: queue, pending: pending, journal: journal)
            await uploader.flush()
        }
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
        pending.purge()
        TrafficParts.shared.purge()
        // What was on this phone before the deletion is never picked up again as "unshared".
        ShareSettings.enabledSince = Date().timeIntervalSince1970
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
        journal.clear()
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

    private static let enabledSinceKey = "share.enabledSince"

    /// When sharing was last turned on. Sessions that started before it are never picked up as unshared.
    static var enabledSince: Double? {
        get { UserDefaults.standard.object(forKey: enabledSinceKey) as? Double }
        set { UserDefaults.standard.set(newValue, forKey: enabledSinceKey) }
    }

    /// `enabledSince`, set to now the first time it is asked on an install that turned sharing on before it
    /// was kept: that install's older sessions are left as they are.
    static var enabledSinceOrNow: Double {
        if let t = enabledSince { return t }
        let now = Date().timeIntervalSince1970
        enabledSince = now
        return now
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
    private let journal: ShareJournal
    private let send: Send
    private let parts: TrafficParts
    private let sendPart: SendPart
    private var running: Task<Void, Never>?
    private var again = false

    /// The status code, or nil if nothing came back; and Retry-After in seconds if the server sent one.
    typealias Send = @Sendable (Data) async -> (Int?, Double?)
    /// One traffic part: session id, part number, part count, the VIN for masking, the gzip body.
    typealias SendPart = @Sendable (String, Int, Int, String?, Data) async -> Int?

    init(queue: ShareQueue, endpoint: URL, journal: ShareJournal = .shared) {
        self.init(queue: queue, journal: journal, send: { await Self.post($0, to: endpoint) },
                  parts: .shared, sendPart: { await Self.put(session: $0, part: $1, of: $2, vin: $3, body: $4, to: endpoint) })
    }

    init(queue: ShareQueue, journal: ShareJournal = .shared, send: @escaping Send,
         parts: TrafficParts = TrafficParts(directory: FileManager.default.temporaryDirectory
             .appendingPathComponent("unused-parts-\(UUID().uuidString)")),
         sendPart: @escaping SendPart = { _, _, _, _, _ in nil }) {
        self.queue = queue
        self.journal = journal
        self.send = send
        self.parts = parts
        self.sendPart = sendPart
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
                await sendParts()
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
                guard let fitted = try? ShareEncoding.fit(payload) else {
                    queue.remove(id)
                    parts.remove(id)
                    journal.record(id, .failed, "too large to send")
                    break
                }
                let (status, retryAfter) = await send(fitted.body)
                switch ShareRetry.decide(
                    status: status, retryAfter: retryAfter, meta: meta, now: Date().timeIntervalSince1970) {
                case .done:
                    queue.remove(id)
                    journal.record(id, .sent)
                case .drop:
                    queue.remove(id)
                    parts.remove(id)
                    journal.record(id, .failed, status == 400 ? "refused by the server (HTTP 400)"
                                                              : "not sent within 7 days")
                case .retry(let at):
                    meta.attempts += 1
                    meta.nextAttemptAt = at
                    queue.update(meta, for: id)
                    offline = status == nil
                case .shrink:
                    guard let smaller = ShareEncoding.shrink(fitted.payload, by: 0.5) else {
                        queue.remove(id)
                        parts.remove(id)
                        journal.record(id, .failed, "too large for the server even after cutting")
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

    /// The full traffic of sessions the server already has, part by part. A part the server holds (201, or 200 for
    /// one it had) is removed; 404 means the session is not there yet, and the rest waits for the next pass.
    private func sendParts(now: Double = Date().timeIntervalSince1970) async {
        let queued = queue.pending()
        let unsent = Set(queued.map { $0.lowercased() })
        for folder in parts.sessions() {
            guard ShareSettings.enabled else { return }
            guard let meta = parts.meta(folder) else {
                // Being cut right now: its meta.json comes with the folder. Otherwise the folder is debris.
                parts.removeIfDebris(folder)
                continue
            }
            let id = Self.sessionID(folder: folder, meta: meta, queued: queued, journal: journal)
            if unsent.contains(id.lowercased()) { continue }  // the session itself goes first
            if now - meta.createdAt > TrafficParts.maxAge {
                parts.remove(folder, cut: meta.cut)
                journal.record(id, .failed, "full traffic not sent within 7 days")
                continue
            }
            var stopped = false
            for n in parts.waiting(folder) {
                guard let body = parts.part(folder, n) else { parts.done(folder, n, cut: meta.cut); continue }
                let status = await sendPart(id, n, meta.of, meta.vin, body)
                switch status {
                case 200, 201:
                    parts.done(folder, n, cut: meta.cut)
                case 400, 403, 413:
                    // Not split and sent again: the part count is fixed once the session announced it.
                    parts.refused(folder, cut: meta.cut)
                    parts.done(folder, n, cut: meta.cut)
                    journal.record(id, .failed, "traffic part \(n + 1) of \(meta.of) refused (HTTP \(status!))")
                case nil:
                    return  // no answer: offline, the rest would fail the same way
                default:
                    stopped = true  // 404 (session not there yet), 429, 5xx: next pass
                }
                if stopped { break }
            }
            // A newer cut may have been swapped in meanwhile: it is that one's turn next pass.
            guard !stopped, let latest = parts.meta(folder), latest.cut == meta.cut,
                  parts.waiting(folder).isEmpty else { continue }
            parts.remove(folder, cut: meta.cut)
            if let spool = meta.spool { TrafficSpool.remove(spool) }
            let refused = latest.refused ?? 0
            if refused > 0 {
                journal.record(id, .sent, "traffic incomplete: \(refused) of \(meta.of) part\(meta.of == 1 ? "" : "s") refused")
            } else {
                journal.record(id, .sent, "with its full traffic (\(meta.of) part\(meta.of == 1 ? "" : "s"))")
            }
        }
    }

    /// The id the session was sent under. A parts folder is named in lowercase, and the server compares ids as
    /// they are: iOS stored sessions have uppercase UUIDs, contacts that were never stored lowercase ones. Cuts
    /// made since 2026-12-19 carry it in their meta; for an older one, the queue's or the journal's spelling,
    /// else an uppercase UUID (a stored session, which is what an older cut almost always is).
    static func sessionID(folder: String, meta: TrafficParts.Meta, queued: [String], journal: ShareJournal) -> String {
        if let id = meta.id, !id.isEmpty { return id }
        if let q = queued.first(where: { $0.caseInsensitiveCompare(folder) == .orderedSame }) { return q }
        if let known = journal.knownID(folder) { return known }
        if UUID(uuidString: folder) != nil { return folder.uppercased() }
        return folder
    }

    private static func put(session id: String, part: Int, of: Int, vin: String?, body: Data,
                            to endpoint: URL) async -> Int? {
        var request = URLRequest(url: endpoint.appendingPathComponent("v1/sessions/\(id)/traffic/\(part)"))
        request.httpMethod = "PUT"
        request.setValue("application/x-ndjson", forHTTPHeaderField: "Content-Type")
        request.setValue(DataSharing.userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue(ShareSettings.installID, forHTTPHeaderField: "X-Install-Id")
        request.setValue(String(of), forHTTPHeaderField: "X-Parts")
        if let vin { request.setValue(vin, forHTTPHeaderField: "X-Vin") }
        if let key = ShareSettings.ownerKey { request.setValue(key, forHTTPHeaderField: "X-Owner-Key") }
        do {
            let (_, response) = try await session.upload(for: request, from: body)
            return (response as? HTTPURLResponse)?.statusCode
        } catch {
            return nil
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

/// Sessions whose end-of-session build is running (`DataSharing.sessionEnded`). Lowercased ids, under a lock:
/// read from the flush's detached task, written from the main actor.
final class ShareInFlight: @unchecked Sendable {
    static let shared = ShareInFlight()
    private let lock = NSLock()
    private var ids: Set<String> = []

    func insert(_ id: String) { lock.lock(); ids.insert(id.lowercased()); lock.unlock() }
    func remove(_ id: String) { lock.lock(); ids.remove(id.lowercased()); lock.unlock() }
    func contains(_ id: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return ids.contains(id.lowercased())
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
