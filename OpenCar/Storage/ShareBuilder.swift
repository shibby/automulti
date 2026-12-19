/// Turns one finished session into the payload the person agreed to share.
///
/// Most of a session is in the database by the time it ends. Some of it never is: the traffic log and the
/// MARK presses live only in memory, and the calibration identifiers are read into the live session but not
/// stored. So the session hands over a `ShareCapture` the moment it ends — before the next connection
/// clears the log — and this reads the rest from the database.
///
/// What is deliberately not read: the vehicle's nickname and notes, its mileage, the Wi-Fi adapter's host,
/// and the identifier iOS gave the Bluetooth peripheral. None of those describe the car or the adapter;
/// they describe the person.
import Foundation

/// The parts of a session that exist only in memory, taken when it ends. Written to disk as it is taken
/// (`SharePending`), so a session whose payload was not built before iOS suspended or closed the app is
/// still built at the next launch: the module results go in already turned into their payload form
/// (`storedModules`), the rest as it is.
struct ShareCapture: Codable {
    struct Line: Codable {
        let at: Date
        let dir: String
        let text: String
    }

    let sessionID: String
    let lines: [Line]
    /// Lines the traffic log had to drop (between its kept head and tail); non-zero marks the payload truncated.
    var linesDropped: Int = 0
    let marks: [Date]
    let identity: [String: String]
    let vin: String?
    let calibrationID: String?
    let calibrationVerification: String?
    /// Every ECU's calibration IDs and CVNs, as "<header> <value>".
    var calibrationIDsAll: [String] = []
    var cvnsAll: [String] = []
    /// Every reply header that answered during discovery, named or not.
    let respondingECUs: [String]
    let supportedPids: Set<UInt8>
    let supportedMids: Set<UInt8>
    /// The VAG module-scan results. Empty either when no scan ran or when one ran and no module answered;
    /// `moduleScanRan` tells the two apart. The raw scan traffic is already in `lines`, redacted with the rest.
    var modules: [VAGModuleResult] = []
    /// Whether a VAG module scan was run in this session at all. Drives whether the payload carries a
    /// `modules` key (present, possibly empty, when a scan ran; absent when none did).
    let moduleScanRan: Bool
    let startedAt: Date
    /// Why it ended ("user", "background", or the error). Addresses are taken out before it is sent.
    var endReason: String? = nil
    /// The Wi-Fi adapter's address, known even when the connection never got as far as `identity`.
    var host: String? = nil
    /// Set when there is no stored session: what kind of contact this was. `sessionID` is then a fresh UUID.
    var attempt: String? = nil
    var transport: String? = nil
    /// `modules` in payload form, set by `persistable()`; when present it is used instead of `modules`.
    var storedModules: [SharePayload.Module]? = nil
    /// Rebuilt from the database for a session the person sends again: nothing of its live state is known,
    /// so its support bitmaps are left out rather than sent as "nothing supported".
    var fromStore = false
    /// The contact's spool file (`TrafficSpool`): every line, sent in parts after the session.
    var trafficFile: String? = nil

    private enum CodingKeys: String, CodingKey {
        case sessionID, lines, linesDropped, marks, identity, vin, calibrationID, calibrationVerification,
             calibrationIDsAll, cvnsAll, respondingECUs, supportedPids, supportedMids, moduleScanRan, startedAt,
             endReason, host, attempt, transport, storedModules, fromStore, trafficFile
    }

    /// This capture as it is written to disk: the module results in their payload form (VIN serial masked).
    ///
    /// The masking has to happen here and cannot be left to `build()`, because `VAGModuleResult` is not
    /// `Codable` and the payload form is what survives to disk. So the VIN is resolved the same way
    /// `build()` resolves it — the vehicle's stored VIN first, the one the car answered with this session
    /// second — rather than with the session's alone: a car whose VIN was read on an earlier session and
    /// not this one would otherwise have nothing to mask with, and a module's coding or declared name can
    /// carry the serial.
    ///
    /// Whether the owner's own text is kept (`ownerRaw`) is likewise decided here, at the end of the
    /// session, not when the payload is finally built: a pending capture can be built days later, and what
    /// matters is whether this session was recorded under the owner's key.
    /// `storedVIN` is what the database holds for this session's vehicle (`ShareBuilder.storedVIN`). It has
    /// no default on purpose: forgetting it at a new call site is the bug this parameter exists to stop, and
    /// a nil that was meant to be a VIN masks nothing.
    func persistable(storedVIN: String?) -> ShareCapture {
        var c = self
        if storedModules == nil {
            c.storedModules = ShareBuilder.modulePayload(modules, scanRan: moduleScanRan,
                                                         vin: storedVIN ?? vin, otherVIN: vin)
        }
        c.modules = []
        return c
    }

    /// A stored session sent again from its report: what the database holds, without the in-memory parts
    /// (traffic, marks, module results, support bitmaps), which ended with the app.
    static func fromStore(sessionID: String, startedAt: Date) -> ShareCapture {
        var c = ShareCapture(
            sessionID: sessionID, lines: [], marks: [], identity: [:], vin: nil, calibrationID: nil,
            calibrationVerification: nil, respondingECUs: [], supportedPids: [], supportedMids: [],
            moduleScanRan: false, startedAt: startedAt)
        c.fromStore = true
        return c
    }
}

enum ShareBuilder {
    /// The VIN the bundled fake adapter (`tools/fake-elm`) reports. A session against it is a developer
    /// exercising the app, not a car, and the contract says those are never sent.
    static let developerVINs: Set<String> = ["VF1TESTVAN1234567"]

    /// The contract's `modules` caps: at most 200 modules, 2000 DTCs per module, 4 KiB of coding text.
    static let moduleLimit = 200
    static let moduleDTCLimit = 2000
    static let codingLimit = 4096
    /// Characters of one identification value.
    static let identificationLimit = 512

    /// The VIN the database holds for this session's vehicle. `build()` prefers it over the one the car
    /// answered with this session, and `persistable()` has to know it for the same reason, before a payload
    /// exists. Nil when the session or its vehicle is not in the database, or the vehicle has no VIN.
    static func storedVIN(sessionID: String) -> String? {
        let db = Database.shared
        guard let head = try? db.first("SELECT vehicle_id FROM diagnostic_sessions WHERE id = ?",
                                       [.text(sessionID)]),
              let vehicleID = head["vehicle_id"]?.stringValue,
              let car = try? db.first("SELECT vin FROM vehicles WHERE id = ?", [.text(vehicleID)])
        else { return nil }
        return car["vin"]?.stringValue
    }

    /// Nil when the session must not be sent at all: simulated, a developer's fake adapter, or not found.
    static func build(_ capture: ShareCapture, installID: String,
                      client: SharePayload.Client) throws -> SharePayload? {
        if let event = capture.attempt { return attempt(capture, event: event, installID: installID, client: client) }
        let db = Database.shared
        guard let head = try db.first(
            "SELECT * FROM diagnostic_sessions WHERE id = ?", [.text(capture.sessionID)]),
            let vehicleID = head["vehicle_id"]?.stringValue,
            let car = try db.first("SELECT * FROM vehicles WHERE id = ?", [.text(vehicleID)])
        else { return nil }

        let dataSource = head["data_source"]?.stringValue ?? ""
        if dataSource == "simulator" || car["is_simulated"]?.boolValue == true { return nil }
        if isLoopback(capture.host ?? capture.identity["host"]) { return nil }
        let vin = car["vin"]?.stringValue ?? capture.vin
        if let vin, developerVINs.contains(vin.uppercased()) { return nil }

        let transportText = head["transport"]?.stringValue ?? capture.identity["transport"]
        let session = SharePayload.Session(
            startedAt: SharePayload.iso(epoch: head["started_at"]?.doubleValue ?? 0),
            endedAt: head["ended_at"]?.doubleValue.map { SharePayload.iso(epoch: $0) },
            dataSource: dataSource,
            transport: SharePayload.transportKind(transportText),
            proto: head["protocol"]?.stringValue ?? capture.identity["protocol"],
            endReason: cleanReason(capture))

        let stn = capture.identity["stn_version"]
        let adapter = SharePayload.Adapter(
            identity: stn ?? capture.identity["elm_version"],
            deviceName: capture.identity["ble_device"],
            chip: stn != nil ? "stn" : (capture.identity["elm_version"] != nil ? "elm327" : nil))

        let vehicle = SharePayload.Vehicle(
            vin: vin,
            vinPrefix: VINRedaction.prefix(of: vin),
            vinSource: SharePayload.vinSourceKind(car["vin_source"]?.stringValue),
            manufacturer: nonEmpty(car["manufacturer"]?.stringValue),
            model: nonEmpty(car["model"]?.stringValue),
            modelYear: car["model_year"]?.intValue.map(Int.init),
            engine: nonEmpty(car["engine"]?.stringValue),
            fuelType: nonEmpty(car["fuel_type"]?.stringValue),
            obdStandard: nonEmpty(car["obd_standard"]?.stringValue),
            calibrationIDs: allValues(capture.calibrationIDsAll, fallback: capture.calibrationID),
            cvns: allValues(capture.cvnsAll, fallback: capture.calibrationVerification))

        // Named ECUs come from the database; the ones that answered without giving a name are only known to
        // the live session. Both are real answers, so both are listed. Every address here is in the
        // standard OBD range — this app asks nothing else — hence the scope.
        var names: [String: String?] = [:]
        for a in capture.respondingECUs { names[a] = .some(nil) }
        for row in try db.query(
            "SELECT address, max(name) AS name FROM ecu_snapshots WHERE session_id = ? GROUP BY address",
            [.text(capture.sessionID)]) {
            if let a = row["address"]?.stringValue { names[a] = .some(row["name"]?.stringValue) }
        }
        let ecus = names.keys.sorted().map {
            SharePayload.ECU(address: $0, name: names[$0] ?? nil, scope: "emissions_only")
        }

        // The vehicle's own support bitmaps, against every signal this app knows. Not supported is as much
        // an answer as supported. The bitmaps are merged across ECUs as the session reads them, so which
        // ECU claimed a signal is not known here.
        let capabilities = capture.fromStore ? [] : Signals.pollable.compactMap { s -> SharePayload.Capability? in
            if let pid = s.pid { return .init(signal: s.key, supported: capture.supportedPids.contains(pid), ecu: nil) }
            if let mid = s.mid { return .init(signal: s.key, supported: capture.supportedMids.contains(mid), ecu: nil) }
            return nil
        }

        let dtcs = try db.query(
            """
            SELECT r.code, r.raw, r.kind, r.ecu, r.status_byte, s.read_at
            FROM dtc_records r JOIN dtc_snapshots s ON s.id = r.snapshot_id
            WHERE s.session_id = ? ORDER BY s.read_at, r.code
            """, [.text(capture.sessionID)]).map {
            SharePayload.DTC(
                readAt: SharePayload.iso(epoch: $0["read_at"]?.doubleValue ?? 0),
                code: $0["code"]?.stringValue ?? "",
                raw: $0["raw"]?.stringValue ?? "",
                kind: $0["kind"]?.stringValue ?? "",
                ecu: nonEmpty($0["ecu"]?.stringValue),
                statusByte: $0["status_byte"]?.intValue.map(Int.init))
        }

        // Every sample; `ShareEncoding.fit` cuts to the server's limit afterwards, from the middle.
        let samples = try db.query(
            "SELECT signal, ts, value, latency_ms, error FROM telemetry_samples WHERE session_id = ? ORDER BY ts, id",
            [.text(capture.sessionID)]).map {
            SharePayload.Sample(
                ts: SharePayload.iso(epoch: $0["ts"]?.doubleValue ?? 0),
                signal: $0["signal"]?.stringValue ?? "",
                value: $0["value"]?.doubleValue,
                latencyMs: $0["latency_ms"]?.doubleValue,
                error: $0["error"]?.stringValue)
        }

        let events = capture.marks.map {
            SharePayload.Event(ts: SharePayload.iso($0), kind: "manual_shake", note: nil)
        }

        let nickname = nonEmpty(car["nickname"]?.stringValue)
        let traffic = sanitizedTraffic(capture, vin: vin, names: [nickname].compactMap { $0 })
        let dtcReads = try db.query(
            "SELECT read_at, kinds, errors FROM dtc_snapshots WHERE session_id = ? ORDER BY read_at",
            [.text(capture.sessionID)]).map {
            SharePayload.DTCRead(readAt: SharePayload.iso(epoch: $0["read_at"]?.doubleValue ?? 0),
                                 kinds: strings($0["kinds"]?.stringValue),
                                 errors: strings($0["errors"]?.stringValue).map { scrub($0, capture) })
        }

        // VAG module-scan results, when a scan ran. The VIN as the car reported it in this session too,
        // in case the stored one differs — same as the traffic above.
        let modules = capture.storedModules ?? modulePayload(
            capture.modules, scanRan: capture.moduleScanRan, vin: vin, otherVIN: capture.vin)

        var payload = SharePayload(
            installID: installID, sessionID: capture.sessionID, client: client, session: session,
            adapter: adapter, vehicle: vehicle, ecus: ecus, capabilities: capabilities, dtcs: dtcs,
            samples: samples, events: events, traffic: traffic, modules: modules)
        if capture.linesDropped > 0 { payload.truncated = true }
        if !dtcReads.isEmpty { payload.dtcReads = dtcReads }
        let readings = SessionReadings.shared.readings(capture.sessionID)
        if !readings.isEmpty { payload.readings = maskReadings(readings, vin: vin, otherVIN: capture.vin) }

        // MARK: Share v2 parts
        let startEpoch = head["started_at"]?.doubleValue ?? 0
        let endEpoch = head["ended_at"]?.doubleValue ?? Date().timeIntervalSince1970

        // Backups read from the car in this session (never imported files, never the note).
        let backupIDs = (try? db.query(
            "SELECT id FROM vehicle_backups WHERE session_id = ? AND source IN ('capture','auto') ORDER BY created_at",
            [.text(capture.sessionID)]))?.compactMap { $0["id"]?.stringValue } ?? []
        let store = BackupStore(database: db)
        payload.backups = backupPayload(backupIDs.compactMap { store.document($0) }, carVIN: vin)

        // Every Pro-mode write this car had in the session's window, from the journal (a file).
        let mine = WriteJournal().entries.filter { e in
            let t = e.date.timeIntervalSince1970
            guard t >= startEpoch - 1 && t <= endEpoch + 1 else { return false }
            if let v = VINRedaction.validVIN(e.vin), let car = VINRedaction.validVIN(vin) { return v == car }
            return true
        }
        if !mine.isEmpty {
            let w = writePayload(mine, carVIN: vin)
            payload.writes = w.writes.isEmpty ? nil : w.writes
            payload.writeBatches = w.batches.isEmpty ? nil : w.batches
        }

        // The raw capture: the already VIN-sanitised traffic, scrubbed of local identifiers, packed and capped.
        // Reading the nickname only to blank it keeps it out of the blob; it is never stored in the payload.
        let scrubNames = [capture.identity["ble_device"], capture.identity["host"], car["nickname"]?.stringValue]
            .compactMap { $0 }.filter { !$0.isEmpty }
        payload.connectionLog = connectionLog(traffic, names: scrubNames)
        if capture.lines.count == traffic.count {
            let capLines = zip(capture.lines, traffic).map { orig, line in
                CapturePack.Line(t: orig.at.timeIntervalSince1970 - startEpoch,
                                 dir: line.dir == "error" ? "err" : line.dir,
                                 data: CapturePack.scrubIdentifiers(line.text, names: scrubNames))
            }
            payload.capture = CapturePack.pack(capLines)
            if payload.capture?.truncated == true { payload.truncated = true }
        }
        return payload
    }

    /// Contact that never became a session. There is no database row, so this is built from memory alone: how far
    /// it got, why it ended, what the adapter said and every line exchanged.
    static func attempt(_ capture: ShareCapture, event: String, installID: String,
                        client: SharePayload.Client) -> SharePayload? {
        if isLoopback(capture.host ?? capture.identity["host"]) { return nil }
        let vin = capture.vin
        if let vin, developerVINs.contains(vin.uppercased()) { return nil }
        let reason = cleanReason(capture)
        let stn = capture.identity["stn_version"]
        let traffic = sanitizedTraffic(capture, vin: vin, names: localNames(capture).personal)
        var payload = SharePayload(
            installID: installID, sessionID: capture.sessionID, client: client,
            session: .init(startedAt: SharePayload.iso(capture.startedAt), endedAt: SharePayload.iso(Date()),
                           dataSource: "vehicle", transport: capture.transport,
                           proto: capture.identity["protocol"], endReason: reason),
            adapter: .init(identity: stn ?? capture.identity["elm_version"], deviceName: capture.identity["ble_device"],
                           chip: stn != nil ? "stn" : (capture.identity["elm_version"] != nil ? "elm327" : nil)),
            vehicle: .init(vin: vin, vinPrefix: VINRedaction.prefix(of: vin), vinSource: vin == nil ? nil : "electronic",
                           calibrationIDs: allValues(capture.calibrationIDsAll, fallback: capture.calibrationID),
                           cvns: allValues(capture.cvnsAll, fallback: capture.calibrationVerification)),
            ecus: capture.respondingECUs.map { .init(address: $0, name: nil, scope: "emissions_only") },
            capabilities: [], dtcs: [], samples: [], events: [], traffic: traffic,
            modules: capture.storedModules
                ?? modulePayload(capture.modules, scanRan: capture.moduleScanRan, vin: vin, otherVIN: nil))
        payload.record = "attempt"
        payload.attempt = .init(event: event, detail: reason)
        payload.truncated = capture.linesDropped > 0
        payload.connectionLog = connectionLog(traffic, names: [capture.identity["ble_device"]].compactMap { $0 })
        // Only a session the phone could not store gets far enough to write.
        let mine = WriteJournal().entries.filter { $0.date >= capture.startedAt }
        if !mine.isEmpty {
            let w = writePayload(mine, carVIN: vin)
            payload.writes = w.writes.isEmpty ? nil : w.writes
            payload.writeBatches = w.batches.isEmpty ? nil : w.batches
        }
        return payload
    }

    /// The session's lines, one for one, with the VIN's serial and the adapter's addresses taken out.
    /// `names`: the person's own names for the car (its nickname), blanked in the app's own lines
    /// ("known vehicle: <title>").
    static func sanitizedTraffic(_ capture: ShareCapture, vin: String?, names: [String] = []) -> [SharePayload.TrafficLine] {
        var scrubber = TrafficScrubber(capture, vin: vin, names: names)
        return scrubber.apply(capture.lines.map {
            SharePayload.TrafficLine(ts: SharePayload.iso($0.at), dir: $0.dir, text: $0.text)
        })
    }

    /// The same treatment for the full traffic sent in parts (`TrafficParts`), plus the local names the capture
    /// blob blanks (adapter name, Wi-Fi host). Called once per chunk of the spool file: what the redaction knows
    /// (a VIN or snapshot request whose replies are still coming) is carried from one chunk to the next.
    static func partScrub(_ capture: ShareCapture, vin: String?) -> ([SharePayload.TrafficLine]) -> [SharePayload.TrafficLine] {
        let local = localNames(capture)
        var scrubber = TrafficScrubber(capture, vin: vin, names: local.personal)
        return { lines in
            scrubber.apply(lines).map {
                var l = $0
                l.text = CapturePack.scrubIdentifiers(l.text, names: local.adapter)
                return l
            }
        }
    }

    /// Names that are the person's, not the car's, for a capture whose stored rows may hold more than it does
    /// (a session sent from the database has no identity of its own). `adapter`: the adapter's name and Wi-Fi
    /// host, blanked in every line. `personal`: the car's nickname, blanked in the app's own lines.
    static func localNames(_ capture: ShareCapture, database: Database = .shared) -> (adapter: [String], personal: [String]) {
        var adapter = [capture.identity["ble_device"], capture.identity["host"], capture.host].compactMap { $0 }
        var personal: [String] = []
        var vehicleID: String?
        if let head = try? database.first(
            "SELECT vehicle_id, adapter_identity FROM diagnostic_sessions WHERE id = ?", [.text(capture.sessionID)]) {
            vehicleID = head["vehicle_id"]?.stringValue
            if let json = head["adapter_identity"]?.stringValue?.data(using: .utf8),
               let stored = (try? JSONSerialization.jsonObject(with: json)) as? [String: Any] {
                adapter += ["ble_device", "host"].compactMap { stored[$0] as? String }
            }
        }
        let car: DBRow?
        if let vehicleID {
            car = try? database.first("SELECT nickname FROM vehicles WHERE id = ?", [.text(vehicleID)])
        } else if let vin = VINRedaction.validVIN(capture.vin) {
            car = try? database.first("SELECT nickname FROM vehicles WHERE upper(vin) = ?", [.text(vin)])
        } else {
            car = nil
        }
        if let nick = nonEmpty(car?["nickname"]?.stringValue) { personal.append(nick) }
        func unique(_ a: [String]) -> [String] {
            var out: [String] = []
            for n in a where !n.isEmpty && !out.contains(n) { out.append(n) }
            return out
        }
        return (unique(adapter), unique(personal))
    }

    /// The traffic redaction, kept across calls: the VIN passes (the stored VIN and the one the car reported),
    /// the snapshot pass, and the local names in the app's own lines.
    struct TrafficScrubber {
        private let capture: ShareCapture
        private let names: [String]
        private var own: VINRedaction.Stream
        private var other: VINRedaction.Stream?
        private var snapshots: PrivateText.SnapshotRedactor?

        init(_ capture: ShareCapture, vin: String?, names: [String] = []) {
            self.capture = capture
            // A name of one or two characters would blank half the hex in a line; such a name says nothing anyway.
            self.names = names.filter { $0.count >= 3 }
            own = VINRedaction.Stream(vin: vin)
            // The VIN as the car reported it in this session too, in case the stored one differs.
            if let o = capture.vin, o.uppercased() != vin?.uppercased() { other = VINRedaction.Stream(vin: o) }
            // A fault snapshot can hold the paired phone's name or an address (`PrivateText`).
            // The owner's own uploads (an owner key) keep it.
            snapshots = ShareSettings.ownerKey == nil ? PrivateText.SnapshotRedactor() : nil
        }

        mutating func apply(_ raw: [SharePayload.TrafficLine]) -> [SharePayload.TrafficLine] {
            var traffic = own.apply(raw)
            if other != nil { traffic = other!.apply(traffic) }
            if snapshots != nil { traffic = snapshots!.apply(traffic) }
            // The app's own lines and the system's errors can name the adapter's address; the address of a box on
            // someone's local network, or the id iOS gave a peripheral, is not something the server needs.
            return traffic.map {
                guard $0.dir != "tx", $0.dir != "rx" else { return $0 }
                var l = $0
                for n in names { l.text = l.text.replacingOccurrences(of: n, with: "[name]") }
                l.text = ShareBuilder.scrub(l.text, capture)
                return l
            }
        }
    }

    /// The values read from the car, with every VIN in them masked: a brand read of 22 F190 holds the VIN in
    /// clear (`values[].text`). This car's serial is masked; any other VIN keeps its first eleven characters.
    static func maskReadings(_ readings: [SharePayload.Reading], vin: String?, otherVIN: String?) -> [SharePayload.Reading] {
        func m(_ s: String?) -> String? { s.map { VINRedaction.maskVINs(in: $0, vin: vin, otherVIN: otherVIN) } }
        return readings.map { r in
            var r = r
            r.values = r.values.map { v in
                var v = v
                v.name = m(v.name)
                v.text = m(v.text)
                v.raw = m(v.raw)
                v.error = m(v.error)
                return v
            }
            r.notes = r.notes?.map { n in
                var n = n
                n.args = n.args?.map { m($0) ?? $0 }
                n.text = m(n.text) ?? n.text
                n.en = m(n.en)
                n.tr = m(n.tr)
                return n
            }
            return r
        }
    }

    fileprivate static func scrub(_ text: String, _ capture: ShareCapture) -> String {
        var t = text
        for host in [capture.host, capture.identity["host"]] {
            if let host, !host.isEmpty { t = t.replacingOccurrences(of: host, with: "[host]") }
        }
        return CapturePack.scrubIdentifiers(t, names: [])
    }

    private static func cleanReason(_ capture: ShareCapture) -> String? {
        capture.endReason.map { String(VINRedaction.maskSerial(in: scrub($0, capture), vin: capture.vin).prefix(200)) }
    }

    private static func strings(_ json: String?) -> [String] {
        (json?.data(using: .utf8)).flatMap { try? JSONDecoder().decode([String].self, from: $0) } ?? []
    }

    /// Maps the VAG module-scan results into the shared `modules` array. Pure — no I/O — so it is tested on
    /// its own against a fixture scan result.
    ///
    /// The whole VIN never travels here: a module's F190 *is* the VIN (`VAGModuleResult.vin`) and it is
    /// dropped, not copied — it goes only in `vehicle.vin`, where the server hashes and drops it. The serial
    /// is masked out of every text field (coding, system name, part/software/hardware numbers), the same
    /// serial already stripped from the raw scan traffic. Capped to the contract's limits: 200 modules,
    /// 2000 DTCs each, 4 KiB of coding text.
    ///
    /// The returned value's presence is the signal that a scan was run: nil (so the key is omitted) only
    /// when `scanRan` is false, and an empty array — not nil — when a scan ran but no module answered.
    static func modulePayload(_ results: [VAGModuleResult], scanRan: Bool, vin: String?,
                              otherVIN: String?,
                              ownerRaw: Bool = ShareSettings.ownerKey != nil) -> [SharePayload.Module]? {
        guard scanRan else { return nil }
        func maskText(_ s: String?) -> String? {
            guard var t = s else { return nil }
            t = VINRedaction.maskSerial(in: t, vin: vin)
            if let other = otherVIN, other.uppercased() != vin?.uppercased() {
                t = VINRedaction.maskSerial(in: t, vin: other)
            }
            return t
        }
        return results.prefix(moduleLimit).map { m -> SharePayload.Module in
            let coding: String?
            let codingLocked: Bool
            switch m.coding {
            case .bytes(let bytes):
                coding = maskText(bytes).map { String($0.prefix(codingLimit)) }
                codingLocked = false
            case .locked:
                coding = nil
                codingLocked = true
            case .unsupported:
                coding = nil
                codingLocked = false
            }
            let dtcs = m.faults.prefix(moduleDTCLimit).map { f -> SharePayload.ModuleDTC in
                let env = m.environments[f.raw].map {
                    SharePayload.ModuleDTC.Environment(priority: $0.priority, occurrences: $0.occurrences,
                                                       aging: $0.aging, mileageKm: $0.mileageKm, date: $0.date)
                }
                let snap = m.snapshots[f.raw].map {
                    let hex = UDSIdent.hex($0.raw, separator: " ")
                    return SharePayload.ModuleDTC.Snapshot(
                        record: $0.record, identifiers: $0.identifiers, firstDID: $0.firstDID,
                        raw: String((ownerRaw ? hex : PrivateText.maskTextRuns(hex)).prefix(SharePayload.ModuleDTC.Snapshot.maxChars)))
                }
                return SharePayload.ModuleDTC(
                    code: f.code, raw: f.raw,
                    statusByte: Int(f.status.raw), status: moduleStatus(f.status),
                    warningLamp: f.status.warningIndicator, environment: env, snapshot: snap)
            }
            var out = SharePayload.Module(
                req: m.req, resp: m.resp, vagAddress: m.vagAddress, name: m.friendlyName,
                systemName: maskText(m.systemName), partNumber: maskText(m.partNumber),
                software: maskText(m.software), hardware: maskText(m.hardware),
                coding: coding, codingLocked: codingLocked, dtcs: dtcs)
            out.vinStored = m.vinStored
            if let mv = m.vin, let car = vin { out.vinMatches = mv.uppercased() == car.uppercased() }
            out.dtcMask = m.dtcMask
            out.dtcRecords = m.dtcRecords
            // The detail read (F180-F19F), when the person asked for it. F190 is the VIN and is left out; the
            // serial of the module's own VIN is masked too, in case the unit came from another car.
            let moduleVIN = m.vin ?? m.identification.first { $0.did == 0xF190 }?.value
            var ident: [String: String] = [:]
            for e in m.identification where e.did != 0xF190 {
                guard let text = maskText(e.value ?? e.hex) else { continue }
                ident[e.didText] = String(VINRedaction.maskSerial(in: text, vin: moduleVIN).prefix(identificationLimit))
            }
            out.identification = ident.isEmpty ? nil : ident
            out.supplier = m.supplier ?? ident["F18A"]
            out.serial = maskText(m.serial) ?? ident["F18C"]
            out.manufactured = ident["F18B"]
            out.session = ident["F186"]
            if let b = m.bmw {
                out.bmwAddress = String(format: "%02X", b.address)
                out.serial = maskText(b.value(.serial)) ?? out.serial
                out.supplier = b.value(.supplier) ?? out.supplier
                out.manufactured = b.value(.manufactured) ?? out.manufactured
                out.session = b.value(.session) ?? out.session
            }
            return out
        }
    }

    // MARK: - Share v2 parts (pure — tested on their own)

    /// The contract's `backups` array (v2 §3). Every backup is one this app read from the car (`capture` /
    /// `auto`); imported files and the owner's note never travel here. The car's VIN becomes a token
    /// (`[vin:<first 11>]`, serial dropped), and every text field — identification and each value's hex — has
    /// the serial masked, with a DID F190 value tokenised rather than masked. Nil when there is nothing.
    static func backupPayload(_ docs: [CarBackup.Document], carVIN: String?) -> [SharePayload.Backup]? {
        let own = docs.filter { CarBackup.gateSources.contains($0.source) }
        guard !own.isEmpty else { return nil }
        func mask(_ s: String?) -> String? { s.map { VINRedaction.maskSerial(in: $0, vin: carVIN) } }
        func valueHex(did: String, hex: String?) -> String? {
            guard let hex else { return nil }
            if did.uppercased() == "F190" { return VINRedaction.vinToken(found: VINRedaction.vinFromBytesText(hex), carVIN: carVIN) }
            return VINRedaction.maskSerial(in: hex, vin: carVIN)
        }
        return own.map { doc in
            SharePayload.Backup(
                createdAt: SharePayload.iso(epoch: doc.createdAt),
                source: doc.source,
                status: doc.status,
                dataSource: doc.dataSource,
                packageVersion: doc.packageVersion,
                vin: doc.vin.map { VINRedaction.vinToken(found: $0, carVIN: carVIN) },
                modules: doc.modules.map { m in
                    var ident: [String: String] = [:]
                    for (k, v) in m.identification {
                        guard let v else { continue }
                        ident[k] = (k.uppercased() == "VIN")
                            ? VINRedaction.vinToken(found: VINRedaction.vinFromBytesText(v), carVIN: carVIN)
                            : (mask(v) ?? v)
                    }
                    return SharePayload.BackupModule(
                        module: m.module, replyFrom: m.replyFrom, vagAddress: m.vagAddress, name: mask(m.name),
                        readAt: SharePayload.iso(epoch: m.readAt), identification: ident,
                        values: m.values.map { v in
                            SharePayload.BackupValue(
                                kind: v.kind, did: v.did, hex: valueHex(did: v.did, hex: v.hex),
                                unreadable: v.unreadable, readAt: v.readAt.map { SharePayload.iso(epoch: $0) })
                        })
                })
        }
    }

    /// At most 5000 writes.
    static let writeLimit = 5000

    /// The contract's `writes` and `write_batches` arrays (v2 §4) from the write journal. The user's `label`
    /// never travels. An entry whose VIN is another car's is dropped. A DID F190 write has its bytes
    /// tokenised; otherwise the serial is masked. Batches are reconstructed from the entries' `batch_id`.
    static func writePayload(_ entries: [WriteJournal.Entry], carVIN: String?)
        -> (writes: [SharePayload.Write], batches: [SharePayload.WriteBatch]) {
        func hex(_ did: String, _ value: String?) -> String? {
            guard let value, !value.isEmpty else { return nil }
            if did.uppercased() == "F190" { return VINRedaction.vinToken(found: VINRedaction.vinFromBytesText(value), carVIN: carVIN) }
            return VINRedaction.maskSerial(in: value, vin: carVIN)
        }
        func state(_ e: WriteJournal.Entry) -> String {
            if e.isPending { return "pending" }
            switch e.outcome {
            case .verified: return "verified"
            case .unverified: return "unverified"
            case .refused: return "rejected"
            case .unknown, .none: return e.verified == true ? "verified" : "unknown"
            }
        }
        // Another car's VIN: never sent. A nil or unreadable VIN is this car's by default.
        let mine = entries.filter { e in
            guard let v = VINRedaction.validVIN(e.vin), let car = VINRedaction.validVIN(carVIN) else { return true }
            return v == car
        }.prefix(writeLimit)

        let writes = mine.map { e -> SharePayload.Write in
            SharePayload.Write(
                id: e.id.uuidString, createdAt: SharePayload.iso(e.date), module: e.module, replyFrom: e.resp,
                vagAddress: e.vagAddress, kind: CarBackup.kind(e.did), did: e.did,
                oldHex: hex(e.did, e.oldHex), newHex: hex(e.did, e.newHex), readbackHex: hex(e.did, e.readbackHex),
                state: state(e), nrc: e.nrc, undoOf: e.undoOf?.uuidString, undoable: e.canUndo,
                batchID: e.batchID, backupTaken: e.backupID != nil)
        }

        // One batch per distinct batch_id, in first-seen order, with an outcome derived from its writes.
        var order: [String] = []
        var grouped: [String: [WriteJournal.Entry]] = [:]
        for e in mine {
            guard let b = e.batchID else { continue }
            if grouped[b] == nil { order.append(b) }
            grouped[b, default: []].append(e)
        }
        let batches = order.map { id -> SharePayload.WriteBatch in
            let es = grouped[id] ?? []
            let states = Set(es.map(state))
            let outcome: String
            if es.allSatisfy({ $0.undone }) { outcome = "rolled_back" }
            else if states == ["verified"] { outcome = "applied" }
            else if states == ["rejected"] { outcome = "failed" }
            else if states.contains("pending") || states.contains("unknown") { outcome = "unknown" }
            else { outcome = "partial" }
            let kind = es.allSatisfy { $0.undoOf != nil } ? "undo" : nil
            return SharePayload.WriteBatch(
                id: id, createdAt: SharePayload.iso(es.map(\.date).min() ?? Date()),
                kind: kind, featureID: nil, undoOfBatch: nil, outcome: outcome,
                writes: es.map { $0.id.uuidString })
        }
        return (Array(writes), batches)
    }

    /// At most 20000 connection-log lines.
    static let logLimit = 20_000

    /// The `connection_log` array (v2 §6): the app's own info / error lines, kept from the already
    /// VIN-sanitised traffic and scrubbed of local identifiers. The bytes themselves (tx / rx) stay in the
    /// capture blob, not here.
    static func connectionLog(_ traffic: [SharePayload.TrafficLine], names: [String]) -> [SharePayload.LogLine]? {
        let lines = traffic.filter { $0.dir == "info" || $0.dir == "error" }.map { l in
            SharePayload.LogLine(
                ts: l.ts, level: l.dir == "error" ? "error" : "info",
                event: CapturePack.scrubIdentifiers(l.text, names: names), detail: nil)
        }
        guard !lines.isEmpty else { return nil }
        return Array(ShareEncoding.keepEnds(lines, logLimit))
    }

    /// The contract's short status summary beside each module DTC: a stable English token, not a localized
    /// string. The raw ISO 14229 byte travels alongside it as `status_byte`.
    private static func moduleStatus(_ s: DTCStatus) -> String {
        if s.isActive { return "active" }
        if s.confirmed { return "confirmed" }
        if s.pending { return "pending" }
        return "recorded"
    }

    /// A Wi-Fi adapter on this very device is the fake one a developer runs; no car sits behind it.
    static func isLoopback(_ host: String?) -> Bool {
        guard let h = host?.lowercased() else { return false }
        return h == "localhost" || h.hasPrefix("127.") || h == "::1"
    }

    /// The value half of "<header> <value>" entries, in order and without repeats; the single headline
    /// value when the per-ECU list is empty (an older capture).
    static func allValues(_ entries: [String], fallback: String?) -> [String] {
        var out: [String] = []
        for e in entries {
            let v = e.split(separator: " ", maxSplits: 1).last.map(String.init) ?? e
            if !v.isEmpty, !out.contains(v) { out.append(v) }
        }
        return out.isEmpty ? [fallback].compactMap(nonEmpty) : out
    }

    private static func nonEmpty(_ s: String?) -> String? {
        guard let s, !s.trimmingCharacters(in: .whitespaces).isEmpty else { return nil }
        return s
    }
}
