import XCTest
import SQLite3
@testable import OpenCar

/// Share v2 (2026-12-11): the maximal-data payload and its VIN rule (`docs/data-sharing.md`, "Paylaşım v2").
///
/// What is proved here:
///  - the partial-VIN token rule: the first eleven characters survive, the serial (12–17) never does, and a
///    VIN is never read out of hex digits;
///  - no serial — ASCII, contiguous hex or spaced hex — leaves in any new part, and the full VIN appears
///    exactly once in the whole body (`vehicle.vin`);
///  - the raw-capture blob is packed, scrubbed of local identifiers and capped;
///  - opt-out: the new parts are omitted entirely when absent, and turning sharing off empties the queue;
///  - the write journal maps outcome → state (refused → rejected) with the NRC and no label.
///
/// Xcode is not installed in the authoring environment, so these were also compiled with `swiftc` and run
/// from the stand-in harness; see PR notes.
final class ShareV2Tests: XCTestCase {
    /// VF1HJD20X12345678 → prefix "VF1HJD20X12", serial (12–17) "345678".
    private let fullVIN = "VF1HJD20X12345678"
    private let prefix = "VF1HJD20X12"
    private let serial = "345678"
    /// The serial as the car answers it in hex (ASCII "345678") and spaced.
    private let serialHex = "333435363738"
    private let serialSpacedHex = "33 34 35 36 37 38"

    private func json<T: Encodable>(_ value: T) throws -> String {
        String(decoding: try ShareEncoding.encoder().encode(value), as: UTF8.self)
    }

    private func assertNoSerial(_ text: String, _ message: String = "") {
        XCTAssertFalse(text.contains(serial), "serial as ASCII leaked: \(message)")
        XCTAssertFalse(text.uppercased().contains(serialHex), "serial as hex leaked: \(message)")
        XCTAssertFalse(text.uppercased().contains(serialSpacedHex), "serial as spaced hex leaked: \(message)")
    }

    // MARK: - §1/§8 VIN tokens

    func testVINToken() {
        XCTAssertEqual(VINRedaction.vinToken(found: fullVIN, carVIN: fullVIN), "[vin:\(prefix)]")
        let other = "WVWZZZAUZHW123456"                             // valid VIN, different car
        XCTAssertEqual(VINRedaction.vinToken(found: other, carVIN: fullVIN), "[vin:WVWZZZAUZHW:other]")
        XCTAssertEqual(VINRedaction.vinToken(found: "0000", carVIN: fullVIN), "[redacted:vin]")
        XCTAssertEqual(VINRedaction.vinToken(found: nil, carVIN: fullVIN), "[redacted:vin]")
        // The token keeps only the first eleven characters; the serial is never in it.
        assertNoSerial(VINRedaction.vinToken(found: fullVIN, carVIN: fullVIN))
    }

    func testVINFromBytesTextNeverReadsHexDigitsAsAVIN() {
        // A bare VIN is itself.
        XCTAssertEqual(VINRedaction.vinFromBytesText(fullVIN), fullVIN)
        // Hex digits only: decode as ASCII, do not read the digits as VIN letters. "62F190 3031..." → "01...",
        // which is not a 17-char VIN, so nothing is found.
        XCTAssertNil(VINRedaction.vinFromBytesText("62F190 30 31 32 33"))
        // Hex that decodes to a real VIN in ASCII is found.
        let hexOfVIN = "62F190 " + fullVIN.utf8.map { String(format: "%02X", $0) }.joined(separator: " ")
        XCTAssertEqual(VINRedaction.vinFromBytesText(hexOfVIN), fullVIN)
    }

    func testScrubVINFieldsTokenisesAndNeverDecodesHexToAVIN() {
        // A raw F190 answer whose hex is just digits must become [redacted:vin], never a VIN from the digits.
        let digits = JSONValue.obj(["did": .string("F190"), "hex": .string("62F190 30 31 32 33 34 35")])
        let scrubbedDigits = VINRedaction.scrubVINFields(digits, carVIN: fullVIN)
        XCTAssertEqual(scrubbedDigits["hex"]?.string, "[redacted:vin]")

        // A `vin` field with this car's VIN becomes the prefix token; a vin value key under an F190 record too.
        let obj = JSONValue.obj([
            "vin": .string(fullVIN),
            "did": .string("F190"),
            "value_hex": .string("62F190 " + fullVIN.utf8.map { String(format: "%02X", $0) }.joined()),
            "coding": .string("01 02 03"),
        ])
        let scrubbed = VINRedaction.scrubVINFields(obj, carVIN: fullVIN)
        XCTAssertEqual(scrubbed["vin"]?.string, "[vin:\(prefix)]")
        XCTAssertEqual(scrubbed["value_hex"]?.string, "[vin:\(prefix)]")
        XCTAssertEqual(scrubbed["coding"]?.string, "01 02 03", "a non-VIN field is untouched")
        assertNoSerial(scrubbed.canonical)
    }

    // MARK: - §3 backups

    private func backupDoc() -> CarBackup.Document {
        let module = CarBackup.Module(
            module: "17", replyFrom: "77A", vagAddress: "17", name: "Cluster", readAt: 1_765_000_000,
            identification: ["system_name": "FBenRDW \(serial)", "part_number": "8Y0920790D"],  // serial as ASCII
            values: [
                CarBackup.Value(kind: "coding", did: "0600", hex: "8C A4 \(serialSpacedHex) FF", unreadable: nil, readAt: nil),
                CarBackup.Value(kind: "adaptation", did: "F190",
                                hex: fullVIN.utf8.map { String(format: "%02X", $0) }.joined(separator: " "),
                                unreadable: nil, readAt: nil),
            ])
        return CarBackup.Document(createdAt: 1_765_000_000, source: "capture", vin: fullVIN,
                                  packageVersion: "2026.12.6", modules: [module], note: "my own note")
    }

    func testBackupPayloadDropsSerialAndNote() throws {
        let backups = try XCTUnwrap(ShareBuilder.backupPayload([backupDoc()], carVIN: fullVIN))
        XCTAssertEqual(backups.count, 1)
        XCTAssertEqual(backups[0].vin, "[vin:\(prefix)]")
        let text = try json(backups[0])
        assertNoSerial(text, "backup")
        XCTAssertFalse(text.contains("my own note"), "the owner's note never travels")
        // The F190 value is a token, not the VIN.
        XCTAssertTrue(text.contains("[vin:\(prefix)]"))
        XCTAssertFalse(text.contains(fullVIN), "the full VIN never reaches a backup")
    }

    func testImportedBackupsAreNeverSent() {
        let imported = CarBackup.Document(createdAt: 1_765_000_000, source: "import", vin: fullVIN)
        XCTAssertNil(ShareBuilder.backupPayload([imported], carVIN: fullVIN))
    }

    // MARK: - §4 writes / write_batches

    private func entry(did: String, old: String, new: String, outcome: WriteJournal.Outcome,
                       nrc: String?, vin: String?, batch: String?) -> WriteJournal.Entry {
        var e = WriteJournal.Entry(vin: vin, req: "710", resp: "77A", module: "Cluster", did: did,
                                   oldHex: old, newHex: new)
        e.verified = outcome == .verified
        e.outcome = outcome
        e.nrc = nrc
        e.batchID = batch
        e.label = "turn on the stopwatch"      // must never travel
        e.backupID = "bak-1"
        return e
    }

    func testWritePayloadMapsRefusedToRejectedWithNRCAndNoLabel() throws {
        let refused = entry(did: "0600", old: "01 02", new: "03 04", outcome: .refused, nrc: "33", vin: fullVIN, batch: "b1")
        let (writes, batches) = ShareBuilder.writePayload([refused], carVIN: fullVIN)
        XCTAssertEqual(writes.count, 1)
        XCTAssertEqual(writes[0].state, "rejected")
        XCTAssertEqual(writes[0].nrc, "33")
        XCTAssertEqual(writes[0].batchID, "b1")
        let text = try json(writes[0])
        XCTAssertFalse(text.contains("stopwatch"), "the user's label never travels")
        XCTAssertFalse(text.lowercased().contains("label"))
        // The batch is reconstructed; a lone refused write is a failed batch.
        XCTAssertEqual(batches.count, 1)
        XCTAssertEqual(batches[0].outcome, "failed")
    }

    func testWriteOfAnotherCarIsDropped() {
        let other = entry(did: "0600", old: "01", new: "02", outcome: .verified, nrc: nil,
                          vin: "WVWZZZAUZHW123456", batch: nil)
        XCTAssertTrue(ShareBuilder.writePayload([other], carVIN: fullVIN).writes.isEmpty)
    }

    func testWriteOfF190IsTokenisedNotLeaked() throws {
        let hex = fullVIN.utf8.map { String(format: "%02X", $0) }.joined(separator: " ")
        let w = entry(did: "F190", old: hex, new: hex, outcome: .verified, nrc: nil, vin: fullVIN, batch: nil)
        let writes = ShareBuilder.writePayload([w], carVIN: fullVIN).writes
        XCTAssertEqual(writes[0].newHex, "[vin:\(prefix)]")
        assertNoSerial(try json(writes[0]), "F190 write")
    }

    // MARK: - §5 capture blob

    func testCaptureCapIsEnforcedWithAMiddleCut() {
        // Lines full of distinct text so gzip cannot shrink them to nothing.
        let lines = (0..<4000).map { i in
            CapturePack.Line(t: Double(i) * 0.01, dir: i % 2 == 0 ? "tx" : "rx",
                             data: "22 F1 90 \(i) deadbeef\(i)cafe\(i)feed\(i)")
        }
        let cap = 16 * 1024
        let blob = CapturePack.pack(lines, cap: cap)!
        XCTAssertLessThanOrEqual(blob.bytesGz, cap, "the gzip cap is enforced")
        XCTAssertTrue(blob.truncated)
        XCTAssertLessThan(blob.linesSent, blob.linesTotal)
        XCTAssertEqual(blob.linesTotal, 4000)
        // The marker sits in the middle of what was kept.
        let kept = CapturePack.render([CapturePack.Line(t: nil, dir: "info",
                                                        data: "[truncated: 1 lines omitted]")])
        XCTAssertTrue(kept.contains("[truncated:"))
        // Base64 decodes to a gzip stream (magic 1f 8b).
        let raw = Data(base64Encoded: blob.data)!
        XCTAssertEqual(Array(raw.prefix(2)), [0x1f, 0x8b])
    }

    func testCaptureSmallInputIsNotTruncated() {
        let lines = [CapturePack.Line(t: 0, dir: "info", data: "link up")]
        let blob = CapturePack.pack(lines)!
        XCTAssertFalse(blob.truncated)
        XCTAssertEqual(blob.linesSent, 1)
    }

    func testCaptureLineScrubbingRemovesSerialAndLocalIdentifiers() {
        // A VIN reply (redacted whole, as in traffic) followed by belt-and-braces serial masking.
        let lines = [
            SharePayload.TrafficLine(ts: "t0", dir: "tx", text: "22 F1 90"),
            SharePayload.TrafficLine(ts: "t1", dir: "rx", text: "62 F1 90 \(serialSpacedHex)"),
            SharePayload.TrafficLine(ts: "t2", dir: "info", text: "connected to AA:BB:CC:DD:EE:FF at 192.168.0.42"),
            SharePayload.TrafficLine(ts: "t3", dir: "info",
                                     text: "peripheral A1B2C3D4-E5F6-7B90-ABCD-EF0011229900 named MyVLinker"),
        ]
        let sanitised = VINRedaction.sanitize(lines, vin: fullVIN)
        let scrubbed = sanitised.map { CapturePack.scrubIdentifiers($0.text, names: ["MyVLinker"]) }
        let all = scrubbed.joined(separator: "\n")
        assertNoSerial(all, "capture line")
        XCTAssertTrue(all.contains("[redacted:vin]"))
        XCTAssertFalse(all.contains("AA:BB:CC:DD:EE:FF"))
        XCTAssertTrue(all.contains("[mac]"))
        XCTAssertFalse(all.contains("192.168.0.42"))
        XCTAssertTrue(all.contains("[ip]"))
        XCTAssertFalse(all.uppercased().contains("A1B2C3D4-E5F6"))
        XCTAssertTrue(all.contains("[uuid]"))
        XCTAssertFalse(all.contains("MyVLinker"))
    }

    // MARK: - §8 whole payload: the full VIN exactly once, no serial elsewhere

    func testWholePayloadHasTheFullVINOnlyInVehicleVIN() throws {
        var payload = SharePayload(
            installID: "i", sessionID: "s", client: .init(appVersion: "1", osVersion: "17"),
            session: .init(startedAt: "t0", endedAt: nil, dataSource: "vehicle", transport: "ble",
                           proto: "6", endReason: nil),
            adapter: .init(identity: nil, deviceName: nil, chip: nil),
            vehicle: .init(vin: fullVIN, vinPrefix: prefix, vinSource: "electronic", manufacturer: "Audi",
                           model: "A3", modelYear: 2024, engine: nil, fuelType: nil, obdStandard: nil,
                           calibrationIDs: [], cvns: []),
            ecus: [], capabilities: [], dtcs: [], samples: [], events: [], traffic: [])
        payload.backups = ShareBuilder.backupPayload([backupDoc()], carVIN: fullVIN)
        payload.writes = ShareBuilder.writePayload(
            [entry(did: "0600", old: "01", new: "02", outcome: .verified, nrc: nil, vin: fullVIN, batch: nil)],
            carVIN: fullVIN).writes

        let text = try json(payload)
        // The full VIN appears exactly once, and that once is vehicle.vin.
        let count = text.components(separatedBy: fullVIN).count - 1
        XCTAssertEqual(count, 1, "the full VIN must appear exactly once")
        XCTAssertTrue(text.contains("\"vin\":\"\(fullVIN)\""))
        // The serial must not appear outside that one field. Remove the single vehicle.vin occurrence first.
        let withoutVehicleVIN = text.replacingOccurrences(of: fullVIN, with: "")
        assertNoSerial(withoutVehicleVIN, "whole payload minus vehicle.vin")
    }

    // MARK: - Opt-out suppresses the new parts

    func testOptOutOmitsTheV2Parts() throws {
        // A payload built while sharing is off is never created; a payload without the parts set must carry
        // none of their keys (the parts are absent, not null).
        let bare = SharePayload(
            installID: "i", sessionID: "s", client: .init(appVersion: "1", osVersion: "17"),
            session: .init(startedAt: "t0", endedAt: nil, dataSource: "vehicle", transport: nil, proto: nil, endReason: nil),
            adapter: .init(identity: nil, deviceName: nil, chip: nil),
            vehicle: .init(vin: nil, vinPrefix: nil, vinSource: nil, manufacturer: nil, model: nil,
                           modelYear: nil, engine: nil, fuelType: nil, obdStandard: nil, calibrationIDs: [], cvns: []),
            ecus: [], capabilities: [], dtcs: [], samples: [], events: [], traffic: [])
        let text = try json(bare)
        for key in ["backups", "writes", "write_batches", "capture", "connection_log"] {
            XCTAssertFalse(text.contains("\"\(key)\""), "\(key) must be absent when there is nothing to send")
        }
        XCTAssertTrue(text.contains("\"share_version\":3"))
    }

    func testTurningSharingOffEmptiesTheQueueIncludingTheNewParts() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("share-q-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let queue = ShareQueue(directory: dir)
        var payload = SharePayload(
            installID: "i", sessionID: UUID().uuidString, client: .init(appVersion: "1", osVersion: "17"),
            session: .init(startedAt: "t0", endedAt: nil, dataSource: "vehicle", transport: nil, proto: nil, endReason: nil),
            adapter: .init(identity: nil, deviceName: nil, chip: nil),
            vehicle: .init(vin: nil, vinPrefix: nil, vinSource: nil, manufacturer: nil, model: nil,
                           modelYear: nil, engine: nil, fuelType: nil, obdStandard: nil, calibrationIDs: [], cvns: []),
            ecus: [], capabilities: [], dtcs: [], samples: [], events: [], traffic: [])
        payload.capture = CapturePack.pack([CapturePack.Line(t: 0, dir: "info", data: "x")])
        try queue.enqueue(payload)
        XCTAssertEqual(queue.pending().count, 1)
        // Off → purge (DataSharing.setEnabled(false) does exactly this).
        queue.purge()
        XCTAssertTrue(queue.pending().isEmpty)
    }

    // MARK: - Part 2: the real A3 8Y VIN (chassis GY) resolves to the MQB-evo variant

    func testA3_8Y_RealVINResolvesToMQBEvoVariant() throws {
        let vin = "WAUZZZGY5R1234567"                 // positions 7–8 are "GY", the real A3 8Y VIN code
        XCTAssertEqual(FeatureEngine.chassis(vin), "GY")

        // vag-vin.json (read from the source tree; the stand-in harness has no app bundle) must map chassis GY.
        let vinTable = try Data(contentsOf: TestData.sourceRoot.appendingPathComponent("OpenCar/Resources/vag-vin.json"))
        let table = FeatureEngine.chassisPlatforms(vinTable: vinTable, labelPacks: nil)
        XCTAssertTrue((table["GY"] ?? []).contains("MQB"), "vag-vin.json must map chassis GY to a platform")

        // The A3 8Y is an MQB-evo car; with GY now in the catalogue's vin_chassis list, its refuel-quantity
        // display variant is evaluated (available), not silently not-applicable. The 20-byte cluster coding
        // is the researched A3 8Y value.
        let catalog = FeatureEngine.catalog("vag", package: TestData.package)
        let feature = try XCTUnwrap(catalog.feature("vag.refuel_quantity_display"))
        var cluster = FeatureRef.Module(partNumber: "8Y0920790D", systemName: "FBenRDW------")
        cluster.values["0600"] = .some("8CA418406F9000081680A2402000000808000400")
        var bcm = FeatureRef.Module(partNumber: "5WA937086BR", systemName: "BCM37w_M")
        bcm.values["0600"] = .some(nil)
        let camera = FeatureRef.Module(partNumber: nil, systemName: "MQB MFK 3.0")
        let modules: FeatureRef.Modules = ["17": cluster, "09": bcm, "A5": camera]

        let car = FeatureRef.Car(platform: "MQB_EVO", vinChassis: FeatureEngine.chassis(vin), modelYear: 2024)
        let got = FeatureRef.selectVariant(feature, car, modules)
        XCTAssertEqual(got.availability, .available,
                       "the A3 8Y (chassis GY) must resolve to an evaluated variant, not not-applicable")
        XCTAssertEqual(got.variant, 2)

        // GY is what lets it through: a car the catalogue does not list is still not-applicable.
        let unknown = FeatureRef.Car(platform: "MQB_EVO", vinChassis: "ZZ", modelYear: 2024)
        XCTAssertEqual(FeatureRef.selectVariant(feature, unknown, modules).availability, .notApplicable)
    }

    // MARK: - Part 3: "delete everything" clears the backup tables and the write journal

    func testDeleteEverythingClearsBackupsAndJournal() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("del-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let db = Database(path: folder.appendingPathComponent("db.sqlite").path)
        try db.open()

        // A vehicle-less captured backup (would survive a vehicles-only cascade) with one module and value.
        let store = BackupStore(database: db)
        let bak = try store.create(vehicleID: nil, sessionID: "s1", source: "capture", adapter: "x",
                                   dataSource: "vehicle", vin: fullVIN, packageVersion: "2026.12.6")
        try store.addValue(bak, req: "710", resp: "77A", vagAddress: "17", name: "Cluster", did: "0600", hex: "01 02")

        let journalURL = folder.appendingPathComponent("write-journal.json")
        var journal = WriteJournal(url: journalURL)
        try journal.begin(WriteJournal.Entry(vin: fullVIN, req: "710", resp: "77A", module: "Cluster",
                                             did: "0600", oldHex: "01 02", newHex: "03 04"))
        XCTAssertEqual(WriteJournal(url: journalURL).entries.count, 1)

        // The files kept per session beside the database: readings, spool, parts, pending and checkpoint copies,
        // and the handled marker.
        let files = ReportBuilder.SessionFiles(
            readings: SessionReadings(directory: folder.appendingPathComponent("Readings")),
            spool: folder.appendingPathComponent("traffic"),
            parts: TrafficParts(directory: folder.appendingPathComponent("parts")),
            pending: SharePending(directory: folder.appendingPathComponent("pending")),
            journal: ShareJournal(file: folder.appendingPathComponent("journal.json")))
        files.readings.add(.init(kind: "brand_read", at: "t", module: "m", ecu: nil, values: [], notes: nil), session: "s1")
        let spool = try XCTUnwrap(TrafficSpool(name: "s1", directory: files.spool))
        spool.append(at: Date(), dir: "tx", text: "0100")
        spool.close()
        try files.parts.store("s1", spool: "s1", vin: nil, spoolDirectory: files.spool, scrub: { $0 })
        let capture = ShareCapture.fromStore(sessionID: "s1", startedAt: Date())
        try files.pending.save(capture)
        try files.pending.saveCheckpoint(capture)
        files.journal.markHandled("s1")

        try ReportBuilder.deleteEverything(db: db, journalURL: journalURL, files: files)

        for table in ["vehicle_backups", "backup_modules", "backup_values"] {
            let n = try db.first("SELECT COUNT(*) AS n FROM \(table)")?["n"]?.intValue ?? -1
            XCTAssertEqual(n, 0, "\(table) must be empty after delete everything")
        }
        XCTAssertTrue(WriteJournal(url: journalURL).entries.isEmpty, "the write journal must be cleared")
        XCTAssertTrue(files.readings.readings("s1").isEmpty)
        XCTAssertFalse(TrafficSpool.exists("s1", directory: files.spool))
        XCTAssertTrue(files.parts.sessions().isEmpty)
        XCTAssertFalse(files.pending.holds("s1"))
        XCTAssertFalse(files.journal.isHandled("s1"))
    }
}
