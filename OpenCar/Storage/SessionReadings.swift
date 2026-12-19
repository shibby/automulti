/// The values read from the car during a session, decoded: the clutch-health card, every brand-module read and
/// the module scan. Kept with the session (a file per session) so its report shows them and its share carries
/// them, also when it is sent again from the report days later (`docs/data-sharing.md` "Paylaşım v4", `readings`).
import Foundation

extension SharePayload {
    struct Reading: Codable, Equatable {
        /// "clutch_health" | "brand_read" | "module_scan".
        var kind: String
        var at: String
        /// The brand data package module, e.g. `vag/obdb_vag_transmission`.
        var module: String?
        var ecu: String?
        var values: [Value]
        var notes: [Note]?

        struct Value: Codable, Equatable {
            var key: String
            var request: String?
            var name: String?
            var value: Double?
            var unit: String?
            var text: String?
            var raw: String?
            var error: String?
        }

        /// The contract's `{tone, en, tr}`; `key`, `args` and `text` stay for readings stored before 2026-12-19
        /// and for the report, which shows `text`.
        struct Note: Codable, Equatable {
            var tone: String
            var key: String
            var args: [String]?
            /// In the app's language when it was read.
            var text: String
            var en: String?
            var tr: String?
        }
    }
}

final class SessionReadings: @unchecked Sendable {
    static let shared = SessionReadings()

    let directory: URL
    private let lock = NSLock()
    static let maxPerSession = 2000

    init(directory: URL? = nil) {
        if let directory {
            self.directory = directory
        } else {
            let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            self.directory = base.appendingPathComponent("Readings", isDirectory: true)
        }
    }

    func add(_ reading: SharePayload.Reading, session id: String) {
        lock.lock()
        defer { lock.unlock() }
        var all = load(id)
        all.append(reading)
        if all.count > Self.maxPerSession { all.removeFirst(all.count - Self.maxPerSession) }
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try? JSONEncoder().encode(all).write(to: url(id), options: .atomic)
    }

    func readings(_ id: String) -> [SharePayload.Reading] {
        lock.lock()
        defer { lock.unlock() }
        return load(id)
    }

    func remove(_ id: String) {
        lock.lock()
        defer { lock.unlock() }
        try? FileManager.default.removeItem(at: url(id))
    }

    /// Every session's readings ("Delete all data").
    func purge() {
        lock.lock()
        defer { lock.unlock() }
        try? FileManager.default.removeItem(at: directory)
    }

    private func load(_ id: String) -> [SharePayload.Reading] {
        guard let data = try? Data(contentsOf: url(id)) else { return [] }
        return (try? JSONDecoder().decode([SharePayload.Reading].self, from: data)) ?? []
    }

    private func url(_ id: String) -> URL { directory.appendingPathComponent("\(TrafficSpool.safe(id)).json") }
}

enum ReadingBuilder {
    /// One brand-module read: every row asked, with its value or why it gave none. `keys`: the rows of this run.
    static func brand(_ module: BrandModule, outcomes: [String: BrandRead.Outcome], keys: [String], at: Date,
                      tr: Bool) -> SharePayload.Reading {
        var values: [SharePayload.Reading.Value] = []
        var ecus = Set<String>()
        for key in keys {
            guard let outcome = outcomes[key] else { continue }
            let p = module.parameter(key)
            if let p { ecus.insert(p.ecu) }
            let name = p.map { tr ? ($0.nameTR ?? $0.name) : $0.name }
            switch outcome {
            case .values(let decoded):
                for v in decoded {
                    values.append(.init(key: decoded.count == 1 ? key : "\(key).\(v.key)", request: p?.request,
                                        name: name, value: v.number, unit: v.unit,
                                        text: v.label ?? v.text ?? v.flags?.joined(separator: ","), raw: nil, error: nil))
                }
            case .refused(let nrc):
                values.append(.init(key: key, request: p?.request, name: name, error: String(format: "refused 7F %02X", nrc)))
            case .silent:
                values.append(.init(key: key, request: p?.request, name: name, error: "silent"))
            case .unreadable(let why):
                values.append(.init(key: key, request: p?.request, name: name, error: String(why.prefix(200))))
            }
        }
        return .init(kind: "brand_read", at: SharePayload.iso(at), module: module.id,
                     ecu: ecus.count == 1 ? ecus.first : nil, values: values, notes: nil)
    }

    /// The clutch-health card's reading, with its notes.
    static func clutch(_ r: ClutchHealth.Reading, previous: ClutchHealth.Reading?) -> SharePayload.Reading {
        let values = ClutchHealth.rows.map { row in
            SharePayload.Reading.Value(
                key: row.key, request: row.did, name: String(localized: String.LocalizationValue(row.titleKey)),
                value: r.values[row.did], unit: r.units[row.did],
                error: r.missing.contains(row.did) ? "no value" : nil)
        }
        let notes = ClutchHealth.notes(r, previous: previous).map { n in
            SharePayload.Reading.Note(
                tone: "\(n.tone)", key: n.key, args: n.args.isEmpty ? nil : n.args,
                text: String(format: String(localized: String.LocalizationValue(n.key)), arguments: n.args.map { $0 as CVarArg }),
                en: noteText(n.key, n.args, language: "en"), tr: noteText(n.key, n.args, language: "tr"))
        }
        return .init(kind: "clutch_health", at: SharePayload.iso(r.at), module: ClutchHealth.moduleID,
                     ecu: "7E1", values: values, notes: notes)
    }

    /// A note in one of the app's two languages, from that language's own strings whatever the phone is set to.
    /// Nil when the language's strings are not in the bundle (a unit test).
    static func noteText(_ key: String, _ args: [String], language: String, bundle: Bundle = .main) -> String? {
        guard let path = bundle.path(forResource: language, ofType: "lproj"), let lang = Bundle(path: path) else { return nil }
        let format = lang.localizedString(forKey: key, value: nil, table: nil)
        guard format != key else { return nil }
        return String(format: format, arguments: args.map { $0 as CVarArg })
    }

    /// The module scan, one value per unit that answered: its name, part number and fault count. The full
    /// results (coding, every fault) are in the payload's `modules`; this is what the report lists.
    static func moduleScan(_ modules: [VAGModuleResult], at: Date, tr: Bool) -> SharePayload.Reading {
        let values = modules.map { m in
            SharePayload.Reading.Value(
                key: m.vagAddress ?? m.req, request: m.req, name: tr ? m.friendlyNameTR : m.friendlyName,
                value: m.faultsRead ? Double(m.faults.count) : nil, unit: "faults",
                text: [m.partNumber, m.software].compactMap { $0 }.joined(separator: " / "),
                error: m.faultsRead ? nil : "faults not read")
        }
        return .init(kind: "module_scan", at: SharePayload.iso(at), module: nil, ecu: nil, values: values, notes: nil)
    }
}
