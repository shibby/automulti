/// Gathers what was stored about one vehicle and hands it to `Report` to write up.
///
/// The aggregation happens in SQL rather than in Swift: a long session holds tens of thousands of samples
/// and there is no reason to carry them into memory to compute a minimum.
import Foundation

enum ReportBuilder {
    /// Everything a vehicle has ever reported.
    static func build(vehicleID: String) throws -> ReportInput? {
        let db = Database.shared
        guard let vehicle = try Garage.get(vehicleID) else { return nil }

        let sessionRows = try db.query(
            """
            SELECT s.id, s.started_at, s.ended_at, s.transport, s.protocol,
                   (SELECT count(*) FROM telemetry_samples t WHERE t.session_id = s.id) AS samples,
                   (SELECT max(t.ts) FROM telemetry_samples t WHERE t.session_id = s.id) AS last_sample
            FROM diagnostic_sessions s WHERE s.vehicle_id = ? ORDER BY s.started_at DESC
            """, [.text(vehicleID)])

        let sessions = sessionRows.map {
            ReportInput.Session(
                startedAt: $0["started_at"]?.doubleValue ?? 0,
                endedAt: $0["ended_at"]?.doubleValue,
                transport: $0["transport"]?.stringValue,
                proto: $0["protocol"]?.stringValue,
                sampleCount: Int($0["samples"]?.intValue ?? 0),
                lastSampleAt: $0["last_sample"]?.doubleValue)
        }

        // Aggregated across every session this vehicle has had, which is the point of keeping them together.
        let signalRows = try db.query(
            """
            SELECT t.signal, count(*) AS n, min(t.value) AS lo, max(t.value) AS hi, avg(t.value) AS mean
            FROM telemetry_samples t
            JOIN diagnostic_sessions s ON s.id = t.session_id
            WHERE s.vehicle_id = ? AND t.value IS NOT NULL
            GROUP BY t.signal ORDER BY n DESC
            """, [.text(vehicleID)])

        let signals: [ReportInput.SignalSummary] = signalRows.compactMap { row in
            guard let key = row["signal"]?.stringValue else { return nil }
            let def = Signals.resolve(key)
            return ReportInput.SignalSummary(
                key: key,
                name: def?.name ?? key,
                unit: def?.unit ?? "",
                identifier: def?.identifier,
                count: Int(row["n"]?.intValue ?? 0),
                min: row["lo"]?.doubleValue ?? 0,
                max: row["hi"]?.doubleValue ?? 0,
                mean: row["mean"]?.doubleValue ?? 0)
        }

        let faultRows = try db.query(
            """
            SELECT r.code, r.kind, r.ecu, r.status_byte, r.protocol, s.read_at
            FROM dtc_records r JOIN dtc_snapshots s ON s.id = r.snapshot_id
            WHERE s.vehicle_id = ? ORDER BY s.read_at DESC, r.code
            """, [.text(vehicleID)])

        let faults = faultRows.map {
            ReportInput.Fault(
                code: $0["code"]?.stringValue ?? "",
                kind: $0["kind"]?.stringValue ?? "",
                ecu: $0["ecu"]?.stringValue ?? "",
                statusByte: $0["status_byte"]?.intValue.map { UInt8(truncatingIfNeeded: $0) },
                readAt: $0["read_at"]?.doubleValue ?? 0,
                proto: $0["protocol"]?.stringValue ?? "")
        }

        let ecuRows = try db.query(
            """
            SELECT address, max(name) AS name FROM ecu_snapshots
            WHERE vehicle_id = ? GROUP BY address ORDER BY address
            """, [.text(vehicleID)])
        let ecus = ecuRows.map { (address: $0["address"]?.stringValue ?? "", name: $0["name"]?.stringValue) }

        return ReportInput(
            vehicle: vehicle, scope: .allSessions, facts: nil, sessions: sessions, signals: signals,
            faults: faults, ecus: ecus, generatedAt: DB.now())
    }

    /// One visit: what was read between plugging in and unplugging. This is what gets shared with someone
    /// who asks "what did you measure on Thursday".
    static func build(sessionID: String) throws -> ReportInput? {
        let db = Database.shared
        guard let head = try db.first(
            "SELECT * FROM diagnostic_sessions WHERE id = ?", [.text(sessionID)]),
            let vehicleID = head["vehicle_id"]?.stringValue,
            let vehicle = try Garage.get(vehicleID)
        else { return nil }

        let samples = Int(try db.first(
            "SELECT count(*) AS n FROM telemetry_samples WHERE session_id = ?",
            [.text(sessionID)])?["n"]?.intValue ?? 0)
        let session = ReportInput.Session(
            startedAt: head["started_at"]?.doubleValue ?? 0,
            endedAt: head["ended_at"]?.doubleValue,
            transport: head["transport"]?.stringValue,
            proto: head["protocol"]?.stringValue,
            sampleCount: samples,
            lastSampleAt: try db.first(
                "SELECT max(ts) AS t FROM telemetry_samples WHERE session_id = ?",
                [.text(sessionID)])?["t"]?.doubleValue)

        let signalRows = try db.query(
            """
            SELECT signal, count(*) AS n, min(value) AS lo, max(value) AS hi, avg(value) AS mean
            FROM telemetry_samples WHERE session_id = ? AND value IS NOT NULL
            GROUP BY signal ORDER BY n DESC
            """, [.text(sessionID)])
        let signals: [ReportInput.SignalSummary] = signalRows.compactMap { row in
            guard let key = row["signal"]?.stringValue else { return nil }
            let def = Signals.resolve(key)
            return ReportInput.SignalSummary(
                key: key, name: def?.name ?? key, unit: def?.unit ?? "", identifier: def?.identifier,
                count: Int(row["n"]?.intValue ?? 0), min: row["lo"]?.doubleValue ?? 0,
                max: row["hi"]?.doubleValue ?? 0, mean: row["mean"]?.doubleValue ?? 0)
        }

        let faultRows = try db.query(
            """
            SELECT r.code, r.kind, r.ecu, r.status_byte, r.protocol, s.read_at
            FROM dtc_records r JOIN dtc_snapshots s ON s.id = r.snapshot_id
            WHERE s.session_id = ? ORDER BY s.read_at DESC, r.code
            """, [.text(sessionID)])
        let faults = faultRows.map {
            ReportInput.Fault(
                code: $0["code"]?.stringValue ?? "", kind: $0["kind"]?.stringValue ?? "",
                ecu: $0["ecu"]?.stringValue ?? "",
                statusByte: $0["status_byte"]?.intValue.map { UInt8(truncatingIfNeeded: $0) },
                readAt: $0["read_at"]?.doubleValue ?? 0,
                proto: $0["protocol"]?.stringValue ?? "")
        }

        let ecuRows = try db.query(
            "SELECT address, max(name) AS name FROM ecu_snapshots WHERE session_id = ? GROUP BY address ORDER BY address",
            [.text(sessionID)])
        let ecus = ecuRows.map { (address: $0["address"]?.stringValue ?? "", name: $0["name"]?.stringValue) }

        return ReportInput(
            vehicle: vehicle, scope: .session(startedAt: session.startedAt), facts: nil,
            sessions: [session], signals: signals, faults: faults, ecus: ecus, generatedAt: DB.now())
    }
}

/// One row in the reports list: a session, with enough of its vehicle to recognise it.
struct ReportListItem: Identifiable {
    let id: String
    let vehicleID: String
    let vehicleTitle: String
    let startedAt: Double
    let endedAt: Double?
    let samples: Int
    let signals: Int
    let faults: Int
    /// When the vehicle last answered. Stands in for the end time on a session that was never closed —
    /// the app suspended, or the phone went to sleep — so a real recording still reports its length.
    let lastSampleAt: Double?

    /// How long the vehicle was being read, as far as the recording itself shows.
    var span: TimeInterval? {
        guard let end = endedAt ?? lastSampleAt, end > startedAt else { return nil }
        return end - startedAt
    }
}

extension ReportBuilder {
    static func reportList() throws -> [ReportListItem] {
        let rows = try Database.shared.query(
            """
            SELECT s.id, s.vehicle_id, s.started_at, s.ended_at,
                   v.nickname, v.manufacturer, v.model, v.model_year, v.vin,
                   (SELECT count(*) FROM telemetry_samples t WHERE t.session_id = s.id) AS samples,
                   (SELECT count(DISTINCT t.signal) FROM telemetry_samples t WHERE t.session_id = s.id) AS signals,
                   (SELECT count(*) FROM dtc_records r JOIN dtc_snapshots d ON d.id = r.snapshot_id
                      WHERE d.session_id = s.id) AS faults,
                   (SELECT max(t.ts) FROM telemetry_samples t WHERE t.session_id = s.id) AS last_sample
            FROM diagnostic_sessions s JOIN vehicles v ON v.id = s.vehicle_id
            ORDER BY s.started_at DESC
            """)
        return rows.compactMap { r in
            guard let id = r["id"]?.stringValue, let vid = r["vehicle_id"]?.stringValue else { return nil }
            let record = VehicleRecord(
                id: vid, nickname: r["nickname"]?.stringValue,
                manufacturer: r["manufacturer"]?.stringValue ?? "",
                model: r["model"]?.stringValue ?? "",
                modelYear: r["model_year"]?.intValue.map(Int.init), fuelType: nil,
                vin: r["vin"]?.stringValue, vinSource: nil, obdStandard: nil,
                lastConnectedAt: nil, createdAt: 0)
            return ReportListItem(
                id: id, vehicleID: vid, vehicleTitle: record.title,
                startedAt: r["started_at"]?.doubleValue ?? 0,
                endedAt: r["ended_at"]?.doubleValue,
                samples: Int(r["samples"]?.intValue ?? 0),
                signals: Int(r["signals"]?.intValue ?? 0),
                faults: Int(r["faults"]?.intValue ?? 0),
                lastSampleAt: r["last_sample"]?.doubleValue)
        }
    }
}

/// What a vehicle's own screen shows: the last thing each signal said, the sessions it has had, and the
/// fault codes it has held. Separate from the report, which is a document; this is the live picture.
struct VehicleDetail {
    struct Reading {
        let key: String
        let name: String
        let unit: String
        let identifier: String?
        let value: Double
        let at: Double
    }

    let sessions: [ReportInput.Session]
    let lastReadings: [Reading]
    let faults: [ReportInput.Fault]
    let ecus: [(address: String, name: String?)]
}

extension ReportBuilder {
    static func detail(vehicleID: String) throws -> VehicleDetail {
        let db = Database.shared

        let sessionRows = try db.query(
            """
            SELECT s.started_at, s.ended_at, s.transport, s.protocol,
                   (SELECT count(*) FROM telemetry_samples t WHERE t.session_id = s.id) AS samples,
                   (SELECT max(t.ts) FROM telemetry_samples t WHERE t.session_id = s.id) AS last_sample
            FROM diagnostic_sessions s WHERE s.vehicle_id = ? ORDER BY s.started_at DESC LIMIT 20
            """, [.text(vehicleID)])
        let sessions = sessionRows.map {
            ReportInput.Session(
                startedAt: $0["started_at"]?.doubleValue ?? 0,
                endedAt: $0["ended_at"]?.doubleValue,
                transport: $0["transport"]?.stringValue,
                proto: $0["protocol"]?.stringValue,
                sampleCount: Int($0["samples"]?.intValue ?? 0),
                lastSampleAt: $0["last_sample"]?.doubleValue)
        }

        // The most recent value for each signal, whichever session it came from.
        let readingRows = try db.query(
            """
            SELECT t.signal, t.value, t.ts FROM telemetry_samples t
            JOIN diagnostic_sessions s ON s.id = t.session_id
            JOIN (SELECT t2.signal AS sig, max(t2.ts) AS newest FROM telemetry_samples t2
                  JOIN diagnostic_sessions s2 ON s2.id = t2.session_id
                  WHERE s2.vehicle_id = ? AND t2.value IS NOT NULL GROUP BY t2.signal) latest
              ON latest.sig = t.signal AND latest.newest = t.ts
            WHERE s.vehicle_id = ? AND t.value IS NOT NULL
            """, [.text(vehicleID), .text(vehicleID)])

        let order = Signals.pollable.enumerated().reduce(into: [String: Int]()) { $0[$1.element.key] = $1.offset }
        let readings: [VehicleDetail.Reading] = readingRows.compactMap { row in
            guard let key = row["signal"]?.stringValue, let v = row["value"]?.doubleValue else { return nil }
            let def = Signals.resolve(key)
            return VehicleDetail.Reading(
                key: key, name: def?.name ?? key, unit: def?.unit ?? "",
                identifier: def?.identifier, value: v, at: row["ts"]?.doubleValue ?? 0)
        }.sorted { (order[$0.key] ?? 99) < (order[$1.key] ?? 99) }

        let faultRows = try db.query(
            """
            SELECT r.code, r.kind, r.ecu, r.status_byte, r.protocol, s.read_at
            FROM dtc_records r JOIN dtc_snapshots s ON s.id = r.snapshot_id
            WHERE s.vehicle_id = ? ORDER BY s.read_at DESC, r.code LIMIT 50
            """, [.text(vehicleID)])
        let faults = faultRows.map {
            ReportInput.Fault(
                code: $0["code"]?.stringValue ?? "", kind: $0["kind"]?.stringValue ?? "",
                ecu: $0["ecu"]?.stringValue ?? "",
                statusByte: $0["status_byte"]?.intValue.map { UInt8(truncatingIfNeeded: $0) },
                readAt: $0["read_at"]?.doubleValue ?? 0,
                proto: $0["protocol"]?.stringValue ?? "")
        }

        let ecuRows = try db.query(
            "SELECT address, max(name) AS name FROM ecu_snapshots WHERE vehicle_id = ? GROUP BY address ORDER BY address",
            [.text(vehicleID)])
        let ecus = ecuRows.map { (address: $0["address"]?.stringValue ?? "", name: $0["name"]?.stringValue) }

        return VehicleDetail(sessions: sessions, lastReadings: readings, faults: faults, ecus: ecus)
    }
}

/// What a vehicle holds, for the list rows. A date on its own means nothing — "2026-11-13 13:30" could be
/// the last connection, the last reading or when a report was written — so each list says which it is, and
/// this supplies the numbers behind that sentence.
struct VehicleSummary {
    let sessions: Int
    let signals: Int
    let lastSampleAt: Double?
    let faults: Int
}

extension ReportBuilder {
    static func summaries() throws -> [String: VehicleSummary] {
        let rows = try Database.shared.query(
            """
            SELECT v.id AS vid,
                   (SELECT count(*) FROM diagnostic_sessions s WHERE s.vehicle_id = v.id) AS sessions,
                   (SELECT count(DISTINCT t.signal) FROM telemetry_samples t
                      JOIN diagnostic_sessions s2 ON s2.id = t.session_id
                      WHERE s2.vehicle_id = v.id) AS signals,
                   (SELECT max(t2.ts) FROM telemetry_samples t2
                      JOIN diagnostic_sessions s3 ON s3.id = t2.session_id
                      WHERE s3.vehicle_id = v.id) AS last_sample,
                   (SELECT count(*) FROM dtc_records r
                      JOIN dtc_snapshots d ON d.id = r.snapshot_id
                      WHERE d.vehicle_id = v.id) AS faults
            FROM vehicles v
            """)
        var out: [String: VehicleSummary] = [:]
        for r in rows {
            guard let id = r["vid"]?.stringValue else { continue }
            out[id] = VehicleSummary(
                sessions: Int(r["sessions"]?.intValue ?? 0),
                signals: Int(r["signals"]?.intValue ?? 0),
                lastSampleAt: r["last_sample"]?.doubleValue,
                faults: Int(r["faults"]?.intValue ?? 0))
        }
        return out
    }
}

/// What this phone holds, for the profile screen. Someone should be able to see the size of what the app
/// has collected about them without opening a database.
struct StorageStats {
    let vehicles: Int
    let sessions: Int
    let samples: Int
    let faults: Int
    let oldest: Double?
    let bytes: Int64
}

extension ReportBuilder {
    static func stats() throws -> StorageStats {
        let db = Database.shared
        func count(_ table: String) -> Int {
            Int((try? db.first("SELECT count(*) AS n FROM \(table)"))??["n"]?.intValue ?? 0)
        }
        let oldest = (try? db.first("SELECT min(started_at) AS t FROM diagnostic_sessions"))??["t"]?.doubleValue
        var bytes: Int64 = 0
        // The write-ahead log can be larger than the database itself, so it counts too.
        for suffix in ["", "-wal", "-shm"] {
            let path = db.path + suffix
            if let a = try? FileManager.default.attributesOfItem(atPath: path),
               let n = a[.size] as? Int64 { bytes += n }
        }
        return StorageStats(
            vehicles: count("vehicles"), sessions: count("diagnostic_sessions"),
            samples: count("telemetry_samples"), faults: count("dtc_records"),
            oldest: oldest, bytes: bytes)
    }

    /// Every vehicle this phone holds, as one JSON document. The person's own data, in a form they can
    /// keep: not a feature of the app so much as a condition of storing anything in the first place.
    static func exportEverything() throws -> String {
        var docs: [Any] = []
        for v in try Garage.all() {
            if let input = try build(vehicleID: v.id),
               let data = Report.json(input).data(using: .utf8),
               let obj = try? JSONSerialization.jsonObject(with: data) {
                docs.append(obj)
            }
        }
        let wrapper: [String: Any] = [
            "format": "automulti.export",
            "format_version": 1,
            "exported_at": Report.iso(DB.now()),
            "vehicles": docs,
        ]
        guard let data = try? JSONSerialization.data(
            withJSONObject: wrapper, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]),
            let text = String(data: data, encoding: .utf8) else { return "{}" }
        return text
    }

    /// Removes everything. The rows cascade from vehicles, but app_settings holds the fingerprints that
    /// recognise a car with no VIN, so those go too or a wiped app would still claim to know the car.
    ///
    /// The backup tables (`vehicle_backups` / `backup_modules` / `backup_values`) cascade from vehicles when
    /// foreign keys are on, but a backup with no `vehicle_id` would survive that, so they are cleared
    /// explicitly, children first. The write journal and its batch records are a file outside the database,
    /// so the file is removed too — otherwise "delete all my data" would leave the coding bytes of every
    /// write on the phone.
    ///
    /// The files kept per session beside the database go as well: the values read from the car
    /// (`SessionReadings`), every line exchanged with the adapter (`TrafficSpool`), the scrubbed parts waiting
    /// to be sent (`TrafficParts`), the copies of sessions not yet built (`SharePending`, checkpoints included)
    /// and the list of sessions already handled for sharing.
    static func deleteEverything(db: Database = .shared, journalURL: URL? = WriteJournal.defaultURL,
                                 files: SessionFiles = .app) throws {
        try db.run("DELETE FROM backup_values")
        try db.run("DELETE FROM backup_modules")
        try db.run("DELETE FROM vehicle_backups")
        try db.run("DELETE FROM vehicles")
        try db.run("DELETE FROM app_settings")
        if let journalURL { try? FileManager.default.removeItem(at: journalURL) }
        files.removeAll()
        try db.run("VACUUM")
    }

    /// Where a session's files live outside the database; a test hands in its own.
    struct SessionFiles {
        var readings: SessionReadings
        var spool: URL
        var parts: TrafficParts
        var pending: SharePending
        var journal: ShareJournal

        static var app: SessionFiles {
            SessionFiles(readings: .shared, spool: TrafficSpool.directory, parts: .shared, pending: SharePending(),
                         journal: .shared)
        }

        func removeAll() {
            readings.purge()
            // An open session's spool keeps its handle and goes on writing to a file no longer listed: nothing
            // finds it again, and the next contact starts a new one.
            try? FileManager.default.removeItem(at: spool)
            parts.purge()
            pending.purge()
            try? FileManager.default.removeItem(at: journal.handledFile)
        }
    }
}
