import XCTest
@testable import OpenCar

/// Share v4: every line of a contact goes to disk as it happens and is sent, whole and scrubbed, in parts
/// after the session; the values read from the car travel with the session and show in its report.
final class TrafficPartsTests: XCTestCase {
    private var dir: URL!
    private var wasEnabled = false

    override func setUp() {
        super.setUp()
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("traffic-parts-\(UUID().uuidString)")
        wasEnabled = ShareSettings.enabled
        ShareSettings.enabled = true
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: dir)
        ShareSettings.enabled = wasEnabled
        super.tearDown()
    }

    private var spoolDir: URL { dir.appendingPathComponent("traffic") }

    private func spool(_ lines: Int, name: String = "contact") throws -> TrafficSpool {
        let s = try XCTUnwrap(TrafficSpool(name: name, directory: spoolDir))
        for i in 0..<lines {
            s.append(at: Date(timeIntervalSince1970: 1_000 + Double(i)), dir: i % 2 == 0 ? "tx" : "rx",
                     text: i == 3 ? "link up: IOS-Vlink 11:22:33:44:55:66" : "01 0C \"\(i)\"")
        }
        return s
    }

    func testTheSpoolKeepsEveryLineAndFollowsTheSessionsName() throws {
        let s = try spool(1000)
        s.rename(to: "AAAA-session")
        s.append(at: Date(timeIntervalSince1970: 5_000), dir: "info", text: "after the rename")
        s.close()
        XCTAssertFalse(TrafficSpool.exists("contact", directory: spoolDir))
        XCTAssertTrue(TrafficSpool.exists("aaaa-session", directory: spoolDir))
        var count = 0, chunks = 0
        try TrafficSpool.chunks(of: TrafficSpool.url(for: "AAAA-session", directory: spoolDir), count: 300) { lines in
            count += lines.count
            chunks += 1
        }
        XCTAssertEqual(count, 1001, "every line, none cut from the middle")
        XCTAssertEqual(chunks, 4)
    }

    func testPartsAreCutScrubbedAndSentAfterTheSession() async throws {
        try spool(1000).close()
        let parts = TrafficParts(directory: dir.appendingPathComponent("parts"))
        var scrubbed: [[SharePayload.TrafficLine]] = []
        let n = try parts.store("s1", spool: "contact", vin: "WAUZZZGYXRA000000", spoolDirectory: spoolDir,
                                linesPerPart: 400, scrub: { lines in
            let out = lines.map { var l = $0; l.text = CapturePack.scrubIdentifiers(l.text, names: []); return l }
            scrubbed.append(out)
            return out
        })
        XCTAssertEqual(n, 3)
        XCTAssertEqual(parts.meta("s1")?.of, 3)
        XCTAssertEqual(parts.waiting("s1"), [0, 1, 2])
        XCTAssertEqual(scrubbed.map(\.count), [400, 400, 200])
        XCTAssertGreaterThan(parts.part("s1", 0)?.count ?? 0, 100)
        let first = scrubbed[0]
        XCTAssertEqual(first[3].text, "link up: IOS-Vlink [mac]")
        XCTAssertEqual(first[5].text, "01 0C \"5\"", "quotes survive the JSON round trip")

        let queue = ShareQueue(directory: dir.appendingPathComponent("queue"))
        let journal = ShareJournal(file: dir.appendingPathComponent("journal.json"))
        actor Server {
            var answers: [Int?]
            var seen: [(String, Int, Int, String?)] = []
            init(_ a: [Int?]) { answers = a }
            func answer(_ id: String, _ n: Int, _ of: Int, _ vin: String?) -> Int? {
                seen.append((id, n, of, vin))
                return answers.isEmpty ? 201 : answers.removeFirst()
            }
        }
        // The session is not on the server yet (404): nothing is removed, the next pass goes on.
        let server = Server([404])
        let uploader = ShareUploader(queue: queue, journal: journal, send: { _ in (201, nil) }, parts: parts,
                                     sendPart: { id, n, of, vin, _ in await server.answer(id, n, of, vin) })
        await uploader.flush()
        XCTAssertEqual(parts.waiting("s1"), [0, 1, 2])
        await uploader.flush()
        XCTAssertTrue(parts.sessions().isEmpty)
        let seen = await server.seen
        XCTAssertEqual(seen.map(\.1), [0, 0, 1, 2])
        XCTAssertEqual(seen.first?.2, 3)
        XCTAssertEqual(seen.first?.3, "WAUZZZGYXRA000000")
        XCTAssertEqual(journal.latest("s1")?.outcome, .sent)
    }

    func testPartsWaitWhileTheSessionItselfIsStillQueued() async throws {
        try spool(10).close()
        let parts = TrafficParts(directory: dir.appendingPathComponent("parts"))
        let sid = UUID().uuidString.lowercased()
        try parts.store(sid, spool: "contact", vin: nil, spoolDirectory: spoolDir, scrub: { $0 })
        let queue = ShareQueue(directory: dir.appendingPathComponent("queue"))
        var p = SharePayload(
            installID: UUID().uuidString, sessionID: sid, client: .init(appVersion: "1", osVersion: "1", locale: "tr"),
            session: .init(startedAt: "2026-12-18T10:00:00Z", dataSource: "vehicle"), adapter: .init(),
            vehicle: .init(calibrationIDs: [], cvns: []),
            ecus: [], capabilities: [], dtcs: [], samples: [], events: [], traffic: [])
        p.trafficParts = 1
        p.readings = [.init(kind: "clutch_health", at: "2026-12-18T10:01:00.000Z", module: "vag/obdb_vag_transmission",
                            ecu: "7E1", values: [.init(key: "k", value: 4.2, unit: "mm")], notes: nil)]
        let body = String(data: try ShareEncoding.encoder().encode(p), encoding: .utf8) ?? ""
        XCTAssertTrue(body.contains("\"traffic_parts\":1"))
        XCTAssertTrue(body.contains("\"readings\":[{"))
        try queue.enqueue(p)
        let journal = ShareJournal(file: dir.appendingPathComponent("journal.json"))
        // The session gets no answer: its parts must not be tried before it.
        actor Count { var n = 0; func hit() { n += 1 } }
        let count = Count()
        let uploader = ShareUploader(queue: queue, journal: journal, send: { _ in (nil, nil) }, parts: parts,
                                     sendPart: { _, _, _, _, _ in await count.hit(); return 201 })
        await uploader.flush()
        let hits = await count.n
        XCTAssertEqual(hits, 0)
        XCTAssertEqual(parts.waiting(sid), [0])
        XCTAssertEqual(queue.pending(), [sid])
    }

    func testReadingsAreKeptPerSession() {
        let store = SessionReadings(directory: dir.appendingPathComponent("readings"))
        XCTAssertTrue(store.readings("x").isEmpty)
        store.add(.init(kind: "brand_read", at: "t", module: "m", ecu: nil, values: [], notes: nil), session: "x")
        store.add(.init(kind: "module_scan", at: "t", module: nil, ecu: nil, values: [], notes: nil), session: "x")
        XCTAssertEqual(store.readings("x").map(\.kind), ["brand_read", "module_scan"])
        XCTAssertTrue(store.readings("y").isEmpty)
        store.remove("x")
        XCTAssertTrue(store.readings("x").isEmpty)
    }

    func testAClutchReadingCarriesEveryRowAndItsNotes() {
        let r = ClutchHealth.Reading(at: Date(timeIntervalSince1970: 1_000), values: ["2238FF": 4.2, "2210CC": 2],
                                     units: ["2238FF": "mm"], missing: ["221062"])
        let reading = ReadingBuilder.clutch(r, previous: nil)
        XCTAssertEqual(reading.kind, "clutch_health")
        XCTAssertEqual(reading.values.count, ClutchHealth.rows.count)
        let pos = reading.values.first { $0.request == "2238FF" }
        XCTAssertEqual(pos?.value, 4.2)
        XCTAssertEqual(pos?.unit, "mm")
        XCTAssertEqual(reading.values.first { $0.request == "221062" }?.error, "no value")
        XCTAssertFalse((reading.notes ?? []).isEmpty)
    }

    // MARK: - Review fixes (2026-12-19)

    /// The parts folder is lowercased; the session was sent with its id as it is (an iOS stored session's is an
    /// uppercase UUID) and the server compares ids as they are. Every part used to be answered 404.
    func testPartsGoUnderTheSessionsOwnIdCaseAndAll() async throws {
        try spool(10).close()
        let parts = TrafficParts(directory: dir.appendingPathComponent("parts"))
        let sid = "6F1C2B9A-1111-4222-8333-ABCDEF012345"
        try parts.store(sid, spool: "contact", vin: nil, spoolDirectory: spoolDir, scrub: { $0 })
        XCTAssertEqual(parts.sessions(), [sid.lowercased()])
        XCTAssertEqual(parts.meta(sid)?.id, sid)

        // A cut made before the id was kept: its meta has none.
        let legacy = "0A1B2C3D-1111-4222-8333-ABCDEF012345"
        try parts.store(legacy, spool: "contact", vin: nil, spoolDirectory: spoolDir, scrub: { $0 })
        let metaURL = parts.directory.appendingPathComponent(legacy.lowercased()).appendingPathComponent("meta.json")
        var old = try XCTUnwrap(parts.meta(legacy))
        old.id = nil
        old.cut = nil
        try JSONEncoder().encode(old).write(to: metaURL)

        // The session itself is still queued (under its uppercase id) and gets no answer: its parts wait,
        // whatever the case of the folder. The older cut goes, under an uppercase id.
        let queue = ShareQueue(directory: dir.appendingPathComponent("queue"))
        var p = SharePayload(
            installID: UUID().uuidString, sessionID: sid, client: .init(appVersion: "1", osVersion: "1", locale: "tr"),
            session: .init(startedAt: "2026-12-18T10:00:00Z", dataSource: "vehicle"), adapter: .init(),
            vehicle: .init(calibrationIDs: [], cvns: []),
            ecus: [], capabilities: [], dtcs: [], samples: [], events: [], traffic: [])
        p.trafficParts = 1
        try queue.enqueue(p)
        let journal = ShareJournal(file: dir.appendingPathComponent("journal.json"))
        actor Seen { var ids: [String] = []; func add(_ id: String) { ids.append(id) } }
        let seen = Seen()
        let offline = ShareUploader(queue: queue, journal: journal, send: { _ in (nil, nil) }, parts: parts,
                                    sendPart: { id, _, _, _, _ in await seen.add(id); return 201 })
        await offline.flush()
        var ids = await seen.ids
        XCTAssertEqual(ids, [legacy])
        XCTAssertEqual(parts.waiting(sid), [0])

        let online = ShareUploader(queue: queue, journal: journal, send: { _ in (201, nil) }, parts: parts,
                                   sendPart: { id, _, _, _, _ in await seen.add(id); return 201 })
        await online.flush()
        ids = await seen.ids
        XCTAssertEqual(ids, [legacy, sid], "the exact id the session was posted with")
        XCTAssertTrue(parts.sessions().isEmpty)
    }

    func testAnOlderCutsIdIsTakenFromTheQueueOrJournalBeforeItIsGuessed() {
        let journal = ShareJournal(file: dir.appendingPathComponent("journal.json"))
        let meta = TrafficParts.Meta(of: 1, spool: nil, vin: nil, createdAt: 0)
        let uuid = "0a1b2c3d-1111-4222-8333-abcdef012345"
        XCTAssertEqual(ShareUploader.sessionID(folder: uuid, meta: meta, queued: [], journal: journal), uuid.uppercased())
        journal.record(uuid, .queued)  // an attempt: its id is a lowercase UUID
        XCTAssertEqual(ShareUploader.sessionID(folder: uuid, meta: meta, queued: [], journal: journal), uuid)
        XCTAssertEqual(ShareUploader.sessionID(folder: uuid, meta: meta, queued: ["0A1B2C3D-1111-4222-8333-abcdef012345"],
                                               journal: journal), "0A1B2C3D-1111-4222-8333-abcdef012345")
        var withID = meta
        withID.id = "Exact"
        XCTAssertEqual(ShareUploader.sessionID(folder: "exact", meta: withID, queued: [], journal: journal), "Exact")
    }

    /// "Send again" cuts a session's spool a second time while the uploader may be sending the first cut. The new
    /// cut is swapped in whole, and nothing done against the old cut removes any of the new one.
    func testANewCutIsSwappedInWholeAndTheOldCutCannotTouchIt() throws {
        try spool(10).close()
        let parts = TrafficParts(directory: dir.appendingPathComponent("parts"))
        try parts.store("s", spool: "contact", vin: nil, spoolDirectory: spoolDir, linesPerPart: 4, scrub: { $0 })
        let first = try XCTUnwrap(parts.meta("s"))
        XCTAssertEqual(parts.waiting("s"), [0, 1, 2])
        try parts.store("s", spool: "contact", vin: nil, spoolDirectory: spoolDir, linesPerPart: 5, scrub: { $0 })
        let second = try XCTUnwrap(parts.meta("s"))
        XCTAssertFalse(first.cut == second.cut)
        XCTAssertEqual(second.of, 2)
        XCTAssertEqual(parts.waiting("s"), [0, 1])
        parts.done("s", 0, cut: first.cut)
        parts.remove("s", cut: first.cut)
        XCTAssertEqual(parts.waiting("s"), [0, 1])
        XCTAssertFalse(parts.isStoring("s"))
        // Nothing is left of the cutting itself.
        let names = (try? FileManager.default.contentsOfDirectory(atPath: parts.directory.path)) ?? []
        XCTAssertEqual(names, ["s"])
        // A refused part is counted on the cut it belongs to.
        parts.refused("s", cut: first.cut)
        XCTAssertNil(parts.meta("s")?.refused)
        parts.refused("s", cut: second.cut)
        XCTAssertEqual(parts.meta("s")?.refused, 1)
        // A folder with no meta.json and no cut running is debris; one with a meta is not.
        try FileManager.default.createDirectory(at: parts.directory.appendingPathComponent("junk"), withIntermediateDirectories: true)
        XCTAssertTrue(parts.removeIfDebris("junk"))
        XCTAssertFalse(parts.removeIfDebris("s"))
        XCTAssertEqual(parts.sessions(), ["s"])
    }

    /// A part the server refuses is dropped, and the session is not then said to have gone "with its full traffic".
    func testARefusedPartIsNotReportedAsFullTraffic() async throws {
        try spool(10).close()
        let parts = TrafficParts(directory: dir.appendingPathComponent("parts"))
        try parts.store("r1", spool: "contact", vin: nil, spoolDirectory: spoolDir, linesPerPart: 5, scrub: { $0 })
        let queue = ShareQueue(directory: dir.appendingPathComponent("queue"))
        let journal = ShareJournal(file: dir.appendingPathComponent("journal.json"))
        actor Answers { var a: [Int] = [413, 201]; func next() -> Int { a.isEmpty ? 201 : a.removeFirst() } }
        let answers = Answers()
        let uploader = ShareUploader(queue: queue, journal: journal, send: { _ in (201, nil) }, parts: parts,
                                     sendPart: { _, _, _, _, _ in await answers.next() })
        await uploader.flush()
        XCTAssertTrue(parts.sessions().isEmpty)
        let last = try XCTUnwrap(journal.latest("r1"))
        XCTAssertEqual(last.outcome, .sent)
        XCTAssertTrue(last.detail?.contains("incomplete") == true)
        XCTAssertFalse(last.detail?.contains("full traffic") == true)
    }

    /// The spool is read in chunks of 40 000 lines; a VIN or snapshot request at the end of one chunk still
    /// hides the replies at the start of the next.
    func testRedactionIsCarriedFromOnePartToTheNext() throws {
        let wasKey = ShareSettings.ownerKey
        ShareSettings.ownerKey = nil
        defer { ShareSettings.ownerKey = wasKey }
        let s = try XCTUnwrap(TrafficSpool(name: "carry", directory: spoolDir))
        let lines: [(String, String)] = [
            ("tx", "0100"), ("rx", "41 00 BE 3F A8 13"), ("tx", "22F190"),
            ("rx", "10 14 62 F1 90 57 41 55"), ("rx", "21 5A 5A 5A 47 59 58 52"), ("tx", "19 04 01 23 45 01"),
            ("rx", "59 04 01 23 45 2F 41 6C 69 27 73 20 69 50 68 6F 6E 65"), ("tx", "010C"), ("rx", "41 0C 1A F8"),
        ]
        for (k, l) in lines.enumerated() { s.append(at: Date(timeIntervalSince1970: Double(k)), dir: l.0, text: l.1) }
        s.close()
        let capture = ShareCapture(
            sessionID: "carry", lines: [], marks: [], identity: [:], vin: nil, calibrationID: nil,
            calibrationVerification: nil, respondingECUs: [], supportedPids: [], supportedMids: [],
            moduleScanRan: false, startedAt: Date(timeIntervalSince1970: 0))
        let scrub = ShareBuilder.partScrub(capture, vin: nil)
        var out: [SharePayload.TrafficLine] = []
        let parts = TrafficParts(directory: dir.appendingPathComponent("parts"))
        let n = try parts.store("carry", spool: "carry", vin: nil, spoolDirectory: spoolDir, linesPerPart: 3,
                                scrub: { let r = scrub($0); out += r; return r })
        XCTAssertEqual(n, 3)
        XCTAssertEqual(out.count, 9)
        XCTAssertEqual(out[1].text, "41 00 BE 3F A8 13")
        XCTAssertEqual(out[3].text, VINRedaction.redacted, "the VIN reply that opens the second part")
        XCTAssertEqual(out[4].text, VINRedaction.redacted)
        XCTAssertEqual(out[6].text, PrivateText.redactedSnapshot, "the snapshot reply that opens the third part")
        XCTAssertEqual(out[8].text, "41 0C 1A F8")
    }

    /// The car's nickname is the person's: "known vehicle: <nickname>" is blanked, in the parts and inline. A
    /// session sent from the database has no identity of its own; its stored row still names the adapter.
    func testTheNicknameAndTheStoredAdapterNameAreBlanked() throws {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let db = Database(path: dir.appendingPathComponent("db.sqlite").path)
        try db.open()
        defer { db.close() }
        _ = try db.run("INSERT INTO vehicles (id, created_at, updated_at, manufacturer, model, nickname) VALUES ('v', 0, 0, 'Audi', 'A3', 'Mavi Kuş')")
        _ = try db.run("INSERT INTO diagnostic_sessions (id, vehicle_id, started_at, data_source, adapter_identity) VALUES ('S', 'v', 0, 'vehicle', ?)",
                       [.text("{\"ble_device\":\"IOS-Vlink\",\"elm_version\":\"ELM327 v1.5\"}")])
        let capture = ShareCapture.fromStore(sessionID: "S", startedAt: Date(timeIntervalSince1970: 0))
        let names = ShareBuilder.localNames(capture, database: db)
        XCTAssertEqual(names.adapter, ["IOS-Vlink"])
        XCTAssertEqual(names.personal, ["Mavi Kuş"])
        var scrubber = ShareBuilder.TrafficScrubber(capture, vin: nil, names: names.personal)
        let out = scrubber.apply([.init(ts: "t", dir: "info", text: "known vehicle: Mavi Kuş"),
                                  .init(ts: "t", dir: "rx", text: "41 0C 1A F8")])
        XCTAssertEqual(out[0].text, "known vehicle: [name]")
        XCTAssertEqual(out[1].text, "41 0C 1A F8")
    }

    /// A brand read of 22 F190 holds the VIN in clear. This car's serial is masked, and so is any other VIN's.
    func testVINsInReadingsAreMasked() {
        let reading = SharePayload.Reading(
            kind: "brand_read", at: "t", module: "m", ecu: nil,
            values: [.init(key: "vin", request: "22F190", text: "WAUZZZGYXRA123456"),
                     .init(key: "other", text: "VIN WVWZZZ1KZAW654321 stored"),
                     .init(key: "hex", text: "0ABCDEF9876543210")],
            notes: [.init(tone: "info", key: "k", text: "car WAUZZZGYXRA123456")])
        let masked = ShareBuilder.maskReadings([reading], vin: "WAUZZZGYXRA123456", otherVIN: nil)[0]
        XCTAssertEqual(masked.values[0].text, "WAUZZZGYXRA******")
        XCTAssertEqual(masked.values[1].text, "VIN WVWZZZ1KZAW****** stored")
        XCTAssertEqual(masked.values[2].text, "0ABCDEF9876543210", "a hex value is not a VIN")
        XCTAssertEqual(masked.notes?.first?.text, "car WAUZZZGYXRA******")
        // With no VIN known for the car, its own VIN is still masked as "a VIN".
        XCTAssertEqual(ShareBuilder.maskReadings([reading], vin: nil, otherVIN: nil)[0].values[0].text, "WAUZZZGYXRA******")
    }
}
