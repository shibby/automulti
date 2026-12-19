/// Every line exchanged with the adapter, written to disk as it happens: the whole session, never cut.
///
/// The traffic log keeps a head and a tail in memory, and the session body carries at most 100 000 lines and a
/// 1.5 MiB capture, so a long drive lost its middle, and a session sent again from its report (or one iOS ended
/// before it finished) had no traffic at all. The owner wants every line on the server (2026-12-18), so each line
/// also goes to a file here, which is sent after the session in parts (`TrafficParts`, `docs/data-sharing.md`
/// "Paylaşım v4"). Written through a buffer on its own queue: the poll loop never waits for the disk.
import Foundation

final class TrafficSpool: @unchecked Sendable {
    /// `Application Support/DataSharing/traffic`, kept out of backups.
    static var directory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("DataSharing/traffic", isDirectory: true)
    }

    private let queue = DispatchQueue(label: "traffic.spool")
    private let directory: URL
    private var handle: FileHandle?
    private var buffer = Data()
    private var pendingLines = 0
    private(set) var name: String
    private static let flushEvery = 256

    /// Opens (or creates) `<name>.jsonl`. Nil when the file cannot be created: the session goes on without it.
    init?(name: String, directory: URL = TrafficSpool.directory) {
        self.name = Self.safe(name)
        self.directory = directory
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            var dir = directory
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try? dir.setResourceValues(values)
            let url = directory.appendingPathComponent("\(self.name).jsonl")
            if !FileManager.default.fileExists(atPath: url.path) {
                FileManager.default.createFile(atPath: url.path, contents: nil)
            }
            let h = try FileHandle(forWritingTo: url)
            try h.seekToEnd()
            handle = h
        } catch {
            return nil
        }
    }

    deinit { try? handle?.close() }

    /// One line, as `{"ts":…,"dir":…,"text":…}`.
    func append(at: Date, dir: String, text: String) {
        let line = "{\"ts\":\(CapturePack.jsonString(SharePayload.iso(at))),\"dir\":\(CapturePack.jsonString(dir)),"
            + "\"text\":\(CapturePack.jsonString(text))}\n"
        queue.async {
            self.buffer.append(Data(line.utf8))
            self.pendingLines += 1
            if self.pendingLines >= Self.flushEvery { self.write() }
        }
    }

    /// Writes what is buffered. Called at each checkpoint and at the end, so a killed app loses at most the last
    /// few hundred lines since the previous one.
    func sync() { queue.sync { write(); try? handle?.synchronize() } }

    /// The stored session's id became known: the file takes its name, so the report and a later send find it.
    /// The open handle follows the file.
    func rename(to id: String) {
        queue.sync {
            write()
            let target = Self.safe(id)
            guard target != name else { return }
            let from = directory.appendingPathComponent("\(name).jsonl")
            let to = directory.appendingPathComponent("\(target).jsonl")
            if FileManager.default.fileExists(atPath: to.path) {
                // The same session resumed on a new link: its earlier lines come first.
                try? handle?.close()
                handle = nil
                if let more = try? Data(contentsOf: from), let h = try? FileHandle(forWritingTo: to) {
                    do {
                        try h.seekToEnd()
                        try h.write(contentsOf: more)
                        handle = h
                    } catch {
                        // A full disk: the session goes on without its spool rather than crash.
                        try? h.close()
                    }
                }
                try? FileManager.default.removeItem(at: from)
            } else {
                try? FileManager.default.moveItem(at: from, to: to)
            }
            name = target
        }
    }

    func close() {
        queue.sync {
            write()
            try? handle?.close()
            handle = nil
        }
    }

    /// The throwing `write(contentsOf:)`: the old `write(_:)` raises an Objective-C exception on a full disk or
    /// an I/O error, which nothing in Swift can catch. On an error the spool stops, quietly: the session goes on.
    private func write() {
        guard !buffer.isEmpty else { return }
        if let h = handle {
            do {
                try h.write(contentsOf: buffer)
            } catch {
                try? h.close()
                handle = nil
            }
        }
        buffer.removeAll(keepingCapacity: true)
        pendingLines = 0
    }

    // MARK: - Files

    static func url(for id: String, directory: URL = TrafficSpool.directory) -> URL {
        directory.appendingPathComponent("\(safe(id)).jsonl")
    }

    static func exists(_ id: String, directory: URL = TrafficSpool.directory) -> Bool {
        FileManager.default.fileExists(atPath: url(for: id, directory: directory).path)
    }

    static func remove(_ id: String, directory: URL = TrafficSpool.directory) {
        try? FileManager.default.removeItem(at: url(for: id, directory: directory))
    }

    /// Files older than `age` (by last change): what was never sent is not kept for ever. `keep`: the open one.
    static func purge(olderThan age: TimeInterval, keep: String?, directory: URL = TrafficSpool.directory,
                      now: Date = Date()) {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path) else { return }
        for n in names where n.hasSuffix(".jsonl") {
            if let keep, n == "\(safe(keep)).jsonl" { continue }
            let url = directory.appendingPathComponent(n)
            let changed = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? now
            if now.timeIntervalSince(changed) > age { try? FileManager.default.removeItem(at: url) }
        }
    }

    static func safe(_ id: String) -> String {
        String(id.lowercased().map { $0.isLetter || $0.isNumber || $0 == "-" ? $0 : "_" }.prefix(80))
    }

    /// Reads a spool file line by line, `count` lines at a time, without loading the whole file.
    static func chunks(of url: URL, count: Int, _ body: ([SharePayload.TrafficLine]) throws -> Void) throws {
        guard let h = try? FileHandle(forReadingFrom: url) else { return }
        defer { try? h.close() }
        let decoder = JSONDecoder()
        var carry = Data()
        var lines: [SharePayload.TrafficLine] = []
        func take(_ raw: Data) {
            guard !raw.isEmpty, let l = try? decoder.decode(SharePayload.TrafficLine.self, from: raw) else { return }
            lines.append(l)
        }
        while true {
            guard let data = try h.read(upToCount: 1 << 20), !data.isEmpty else { break }
            carry.append(data)
            while let nl = carry.firstIndex(of: 0x0A) {
                take(carry[carry.startIndex..<nl])
                carry.removeSubrange(carry.startIndex...nl)
                if lines.count >= count {
                    try body(lines)
                    lines.removeAll(keepingCapacity: true)
                }
            }
        }
        take(carry)
        if !lines.isEmpty { try body(lines) }
    }
}

/// The full traffic of sessions waiting to go, already scrubbed and cut into gzip parts:
/// `DataSharing/parts/<session>/<n>.jsonl.gz` and `meta.json`. Sent after the session itself
/// (`PUT /v1/sessions/{id}/traffic/{n}`); a part is removed once the server has it.
///
/// A folder is cut aside (`.tmp-…`) and swapped in whole, under the lock, so the uploader never sees a folder
/// half written or a folder whose `meta.json` is not there yet; every read goes through the same lock.
final class TrafficParts: @unchecked Sendable {
    static let shared = TrafficParts()

    struct Meta: Codable, Equatable {
        var of: Int
        /// The spool file the parts were cut from, removed once every part is sent.
        var spool: String?
        /// Sent as `X-Vin` so the server can mask it; never stored there.
        var vin: String?
        var createdAt: Double
        /// The session id as it was sent, case and all: the folder name is lowercased, and the server compares
        /// ids as they are. Absent from folders cut before 2026-12-19.
        var id: String?
        /// Which cut this is. A part read from one cut is never marked sent against another.
        var cut: String?
        /// Parts the server refused: what it has of the traffic is not whole.
        var refused: Int?
    }

    /// About 40 000 lines a part: well inside the server's 6 MiB gzip / 24 MiB text.
    static let linesPerPart = 40_000
    static let maxAge: TimeInterval = 7 * 24 * 3600

    let directory: URL
    private let lock = NSLock()
    /// Folders being cut right now (by `safe` name).
    private var storing: Set<String> = []

    init(directory: URL? = nil) {
        if let directory {
            self.directory = directory
        } else {
            let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            self.directory = base.appendingPathComponent("DataSharing/parts", isDirectory: true)
        }
    }

    /// Cuts the spool file of `id` into parts, each line passed through `scrub`. Returns the number of parts
    /// (0 when there is no file or no line). Whatever was stored for this id before is replaced.
    @discardableResult
    func store(_ id: String, spool spoolName: String, vin: String?, spoolDirectory: URL = TrafficSpool.directory,
               linesPerPart: Int = TrafficParts.linesPerPart,
               scrub: ([SharePayload.TrafficLine]) -> [SharePayload.TrafficLine],
               now: Double = Date().timeIntervalSince1970) throws -> Int {
        let key = TrafficSpool.safe(id)
        let dir = folder(id)
        lock.lock()
        storing.insert(key)
        lock.unlock()
        defer {
            lock.lock()
            storing.remove(key)
            lock.unlock()
        }
        let spool = TrafficSpool.url(for: spoolName, directory: spoolDirectory)
        guard FileManager.default.fileExists(atPath: spool.path) else {
            locked { try? FileManager.default.removeItem(at: dir) }
            return 0
        }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var base = directory
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? base.setResourceValues(values)
        let cut = UUID().uuidString.lowercased()
        let tmp = directory.appendingPathComponent(".tmp-\(cut)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmp) }
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        var n = 0
        try TrafficSpool.chunks(of: spool, count: linesPerPart) { lines in
            let body = scrub(lines).map { l in
                "{\"ts\":\(CapturePack.jsonString(l.ts)),\"dir\":\(CapturePack.jsonString(l.dir)),\"text\":\(CapturePack.jsonString(l.text))}"
            }.joined(separator: "\n") + "\n"
            guard let gz = Gzip.compress(Data(body.utf8)) else { throw CocoaError(.fileWriteUnknown) }
            try gz.write(to: tmp.appendingPathComponent(Self.partName(n)), options: .atomic)
            n += 1
        }
        if n == 0 {
            locked { try? FileManager.default.removeItem(at: dir) }
            return 0
        }
        let meta = Meta(of: n, spool: spoolName, vin: vin, createdAt: now, id: id, cut: cut)
        try JSONEncoder().encode(meta).write(to: tmp.appendingPathComponent("meta.json"), options: .atomic)
        try locked {
            try? FileManager.default.removeItem(at: dir)
            try FileManager.default.moveItem(at: tmp, to: dir)
        }
        return n
    }

    /// Sessions with parts still to send, oldest first (folder names).
    func sessions(now: Date = Date()) -> [String] {
        locked {
            guard let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path) else { return [] }
            for n in names where n.hasPrefix(".tmp-") {
                // A cut the app did not live to finish.
                let url = directory.appendingPathComponent(n)
                let changed = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? now
                if now.timeIntervalSince(changed) > 3600 { try? FileManager.default.removeItem(at: url) }
            }
            return names.filter { !$0.hasPrefix(".") }.sorted { a, b in
                (readMeta(a)?.createdAt ?? 0) < (readMeta(b)?.createdAt ?? 0)
            }
        }
    }

    func meta(_ id: String) -> Meta? { locked { readMeta(id) } }

    /// Whether parts are kept for this session (cut and not all sent yet).
    func has(_ id: String) -> Bool { locked { readMeta(id) != nil } }

    /// Whether this session's parts are being cut right now.
    func isStoring(_ id: String) -> Bool { locked { storing.contains(TrafficSpool.safe(id)) } }

    /// The parts of `id` not yet accepted, by number.
    func waiting(_ id: String) -> [Int] {
        locked {
            guard let names = try? FileManager.default.contentsOfDirectory(atPath: folder(id).path) else { return [] }
            return names.compactMap { $0.hasSuffix(".jsonl.gz") ? Int($0.prefix(5)) : nil }.sorted()
        }
    }

    func part(_ id: String, _ n: Int) -> Data? {
        locked { try? Data(contentsOf: folder(id).appendingPathComponent(Self.partName(n))) }
    }

    /// One part is on the server (or never will be). `cut`: the cut it was read from; a newer cut is left alone.
    func done(_ id: String, _ n: Int, cut: String? = nil) {
        locked {
            if let cut, readMeta(id)?.cut != cut { return }
            try? FileManager.default.removeItem(at: folder(id).appendingPathComponent(Self.partName(n)))
        }
    }

    /// Counts a part the server refused, in `meta.json`.
    func refused(_ id: String, cut: String? = nil) {
        locked {
            guard var meta = readMeta(id), cut == nil || meta.cut == cut else { return }
            meta.refused = (meta.refused ?? 0) + 1
            try? JSONEncoder().encode(meta).write(to: folder(id).appendingPathComponent("meta.json"), options: .atomic)
        }
    }

    /// `cut`: only if the folder is still that cut.
    func remove(_ id: String, cut: String? = nil) {
        locked {
            if let cut, readMeta(id)?.cut != cut { return }
            try? FileManager.default.removeItem(at: folder(id))
        }
    }

    /// Removes a folder with no `meta.json` (debris of a cut the app did not finish), unless a cut of it is
    /// running: in one step, so a cut that starts meanwhile is never deleted. True if it is gone.
    @discardableResult
    func removeIfDebris(_ id: String) -> Bool {
        locked {
            guard readMeta(id) == nil, !storing.contains(TrafficSpool.safe(id)) else { return false }
            try? FileManager.default.removeItem(at: folder(id))
            return true
        }
    }

    func purge() {
        locked { try? FileManager.default.removeItem(at: directory) }
    }

    private func readMeta(_ id: String) -> Meta? {
        guard let data = try? Data(contentsOf: folder(id).appendingPathComponent("meta.json")) else { return nil }
        return try? JSONDecoder().decode(Meta.self, from: data)
    }

    private func locked<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }

    private static func partName(_ n: Int) -> String { String(format: "%05d.jsonl.gz", n) }

    private func folder(_ id: String) -> URL { directory.appendingPathComponent(TrafficSpool.safe(id), isDirectory: true) }
}
