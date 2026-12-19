/// Finished sessions the person shares whose payload is not built yet.
///
/// Building a payload reads every sample of the session and compresses it: seconds for a long drive. A
/// session often ends because the app left the screen (the phone was locked, another device took the
/// adapter), and iOS gives the app only a short while then. Seen on an Audi A3 8Y on 2026-12-14: a 19-minute
/// session ended when the desktop app took the adapter, and it never reached the server: the app was
/// suspended while the payload was being built, and it lived only in memory. So the in-memory part of a
/// session (`ShareCapture`) is written here first, which takes a moment; the payload is built from it, and
/// the file removed once the payload is in the queue. Whatever is left here is built at the next launch or
/// return to the front.
///
/// Same rules as `ShareQueue`: Application Support, not backed up, nothing written while sharing is off,
/// emptied when it is turned off.
import Foundation

final class SharePending {
    /// A capture that fails to build this many times is given up (and said so in `ShareJournal`).
    static let maxTries = 3
    /// Older than this, a capture is given up: the same limit as a queued payload.
    static let maxAge: Double = ShareRetry.maxAge

    let directory: URL
    private let lock = NSLock()

    init(directory: URL? = nil) {
        if let directory {
            self.directory = directory
        } else {
            let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            self.directory = base.appendingPathComponent("DataSharing/pending", isDirectory: true)
        }
    }

    func save(_ capture: ShareCapture) throws {
        lock.lock()
        defer { lock.unlock() }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var dir = directory
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? dir.setResourceValues(values)
        let data = try JSONEncoder().encode(capture)
        try data.write(to: url(capture.sessionID), options: [.atomic])
        try? FileManager.default.removeItem(at: triesURL(capture.sessionID))
    }

    func load(_ id: String) -> ShareCapture? {
        lock.lock()
        defer { lock.unlock() }
        guard let data = try? Data(contentsOf: url(id)) else { return nil }
        return try? JSONDecoder().decode(ShareCapture.self, from: data)
    }

    /// Session ids waiting to be built, oldest first, with when each was written.
    func pending() -> [(id: String, savedAt: Double)] {
        lock.lock()
        defer { lock.unlock() }
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path) else { return [] }
        return names.filter { $0.hasSuffix(".json") }
            .map { name -> (String, Double) in
                let id = String(name.dropLast(".json".count))
                let attrs = try? FileManager.default.attributesOfItem(atPath: url(id).path)
                let date = (attrs?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
                return (id, date)
            }
            .sorted { $0.1 < $1.1 }
            .map { (id: $0.0, savedAt: $0.1) }
    }

    func remove(_ id: String) {
        lock.lock()
        defer { lock.unlock() }
        try? FileManager.default.removeItem(at: url(id))
        try? FileManager.default.removeItem(at: triesURL(id))
    }

    /// Counts one failed build; returns how many there have been.
    @discardableResult
    func recordFailure(_ id: String) -> Int {
        lock.lock()
        defer { lock.unlock() }
        let n = (Int((try? String(contentsOf: triesURL(id), encoding: .utf8)) ?? "") ?? 0) + 1
        try? String(n).write(to: triesURL(id), atomically: true, encoding: .utf8)
        return n
    }

    func purge() {
        lock.lock()
        defer { lock.unlock() }
        try? FileManager.default.removeItem(at: directory)
        try? FileManager.default.removeItem(at: checkpoints)
    }

    // MARK: - Checkpoint copies

    /// Copies of sessions still open, written at each checkpoint (`VehicleSession.checkpoint`) and dropped
    /// when the session ends normally. One left here at launch belongs to a session iOS ended.
    var checkpoints: URL { directory.deletingLastPathComponent().appendingPathComponent("checkpoint", isDirectory: true) }

    func saveCheckpoint(_ capture: ShareCapture) throws {
        lock.lock()
        defer { lock.unlock() }
        try FileManager.default.createDirectory(at: checkpoints, withIntermediateDirectories: true)
        var dir = checkpoints
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? dir.setResourceValues(values)
        try JSONEncoder().encode(capture).write(to: checkpointURL(capture.sessionID), options: [.atomic])
    }

    func removeCheckpoint(_ id: String) {
        lock.lock()
        defer { lock.unlock() }
        try? FileManager.default.removeItem(at: checkpointURL(id))
    }

    /// Moves every checkpoint copy but the open session's into the pending list, to be built like any
    /// finished session. Returns the ids moved.
    @discardableResult
    func adoptCheckpoints(except open: String?, skip: (String) -> Bool = { _ in false }) -> [String] {
        lock.lock()
        defer { lock.unlock() }
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: checkpoints.path) else { return [] }
        var moved: [String] = []
        for name in names where name.hasSuffix(".json") {
            let id = String(name.dropLast(".json".count))
            if let open, Self.safe(open).caseInsensitiveCompare(id) == .orderedSame { continue }
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let target = url(id)
            if FileManager.default.fileExists(atPath: target.path) || skip(id) {
                // The session did end and is already waiting: the copy is stale.
                try? FileManager.default.removeItem(at: checkpointURL(id))
                continue
            }
            if (try? FileManager.default.moveItem(at: checkpointURL(id), to: target)) != nil { moved.append(id) }
        }
        return moved
    }

    /// Whether this session is waiting here or as a checkpoint copy.
    func holds(_ id: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return FileManager.default.fileExists(atPath: url(id).path)
            || FileManager.default.fileExists(atPath: checkpointURL(id).path)
    }

    private func checkpointURL(_ id: String) -> URL { checkpoints.appendingPathComponent("\(Self.safe(id)).json") }

    private func url(_ id: String) -> URL { directory.appendingPathComponent("\(Self.safe(id)).json") }
    private func triesURL(_ id: String) -> URL { directory.appendingPathComponent("\(Self.safe(id)).tries") }

    /// A session id is a UUID; anything else is kept to characters a file name can carry.
    private static func safe(_ id: String) -> String {
        String(id.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) || $0 == "-" }.map(Character.init))
    }
}

/// What happened to each shared session, most recent last: queued, sent, or not sent and why. Kept so a
/// session that does not reach the server says so on its report, instead of vanishing without a trace.
/// Only outcomes are kept (an id, a time, a word and a short reason); none of the session's data.
final class ShareJournal {
    enum Outcome: String, Codable {
        /// Built and waiting in the queue.
        case queued
        /// The server took it.
        case sent
        /// Never to be sent: a simulated session, a test adapter, or no stored session.
        case skipped
        /// Given up: the server refused it, it could not be built, or it waited longer than allowed.
        case failed
    }

    struct Entry: Codable, Equatable {
        let sessionID: String
        let at: Double
        let outcome: Outcome
        let detail: String?
    }

    static let shared = ShareJournal()
    static let keep = 200

    let file: URL
    private let lock = NSLock()

    init(file: URL? = nil) {
        if let file {
            self.file = file
        } else {
            let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            self.file = base.appendingPathComponent("DataSharing/journal.json")
        }
    }

    /// A final outcome (sent, skipped, failed) also marks the session handled. `queued` does not: it is also
    /// what a checkpoint copy that could not be saved, or a build to be tried again, records, and neither means
    /// the session is on its way. The queue marks it itself (`markHandled`) once the payload is in.
    func record(_ sessionID: String, _ outcome: Outcome, _ detail: String? = nil,
                now: Double = Date().timeIntervalSince1970) {
        lock.lock()
        defer { lock.unlock() }
        var all = read()
        all.append(Entry(sessionID: sessionID, at: now, outcome: outcome, detail: detail.map { String($0.prefix(200)) }))
        if all.count > Self.keep { all.removeFirst(all.count - Self.keep) }
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(all) { try? data.write(to: file, options: [.atomic]) }
        if outcome != .queued { writeHandled(sessionID, now: now) }
    }

    /// The latest outcome for one session, nil when it was never shared from this install.
    func latest(_ sessionID: String) -> Entry? {
        lock.lock()
        defer { lock.unlock() }
        return read().last { $0.sessionID.caseInsensitiveCompare(sessionID) == .orderedSame }
    }

    /// The id as it was recorded (its case kept), for a name that lost its case on the way (a folder name).
    func knownID(_ sessionID: String) -> String? { latest(sessionID)?.sessionID }

    func clear() {
        lock.lock()
        defer { lock.unlock() }
        try? FileManager.default.removeItem(at: file)
        try? FileManager.default.removeItem(at: handledFile)
    }

    // MARK: - Handled sessions

    /// Sessions that were queued, sent or given up: never picked up again as unshared, nor shared again from a
    /// checkpoint copy. Kept apart from the entries because those are capped at `keep`, and a busy week can
    /// push a session's entry out while the session is still inside the 7 days `recoverUnshared` looks back:
    /// it would be sent again. Lowercased ids with when they were marked; dropped after `handledAge`.
    static let handledAge: Double = 8 * 24 * 3600

    /// `handled.json` beside the journal.
    var handledFile: URL { file.deletingLastPathComponent().appendingPathComponent("handled.json") }

    func markHandled(_ sessionID: String, now: Double = Date().timeIntervalSince1970) {
        lock.lock()
        defer { lock.unlock() }
        writeHandled(sessionID, now: now)
    }

    private func writeHandled(_ sessionID: String, now: Double) {
        var all = readHandled().filter { now - $0.value <= Self.handledAge }
        all[sessionID.lowercased()] = now
        try? FileManager.default.createDirectory(at: handledFile.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(all) { try? data.write(to: handledFile, options: [.atomic]) }
    }

    func isHandled(_ sessionID: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return readHandled()[sessionID.lowercased()] != nil
    }

    private func readHandled() -> [String: Double] {
        guard let data = try? Data(contentsOf: handledFile) else { return [:] }
        return (try? JSONDecoder().decode([String: Double].self, from: data)) ?? [:]
    }

    private func read() -> [Entry] {
        guard let data = try? Data(contentsOf: file) else { return [] }
        return (try? JSONDecoder().decode([Entry].self, from: data)) ?? []
    }
}
