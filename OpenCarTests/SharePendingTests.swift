import XCTest
@testable import OpenCar

/// A session's in-memory part is written to disk before its payload is built, so a suspended or closed app
/// does not lose it; and what became of each share is kept, so a session that never arrived says why.
final class SharePendingTests: XCTestCase {
    private var dir: URL!

    override func setUp() {
        super.setUp()
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("share-pending-\(UUID().uuidString)")
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: dir)
        super.tearDown()
    }

    private func capture(_ id: String) -> ShareCapture {
        ShareCapture(
            sessionID: id,
            lines: [.init(at: Date(timeIntervalSince1970: 100), dir: "tx", text: "0100")],
            linesDropped: 3, marks: [Date(timeIntervalSince1970: 120)],
            identity: ["elm_version": "ELM327 v1.5"], vin: "WAUZZZGYXRA000000",
            calibrationID: "CAL", calibrationVerification: nil,
            respondingECUs: ["7E8"], supportedPids: [0x0C, 0x0D], supportedMids: [],
            modules: [], moduleScanRan: true, startedAt: Date(timeIntervalSince1970: 90), endReason: "link lost")
    }

    func testACaptureSurvivesTheTripToDiskAndBack() throws {
        let pending = SharePending(directory: dir)
        let stored = capture("a").persistable(storedVIN: nil)
        try pending.save(stored)
        let back = try XCTUnwrap(pending.load("a"))
        XCTAssertEqual(back.sessionID, "a")
        XCTAssertEqual(back.lines.count, 1)
        XCTAssertEqual(back.lines.first?.text, "0100")
        XCTAssertEqual(back.linesDropped, 3)
        XCTAssertEqual(back.marks, [Date(timeIntervalSince1970: 120)])
        XCTAssertEqual(back.supportedPids, [0x0C, 0x0D])
        XCTAssertEqual(back.endReason, "link lost")
        // A scan ran and no module answered: stored as an empty list, not as "no scan".
        XCTAssertEqual(back.storedModules, [])
        XCTAssertFalse(back.fromStore)
        XCTAssertEqual(pending.pending().map(\.id), ["a"])
    }

    func testAFailedBuildIsCountedAndRemovingClearsTheCount() throws {
        let pending = SharePending(directory: dir)
        try pending.save(capture("b"))
        XCTAssertEqual(pending.recordFailure("b"), 1)
        XCTAssertEqual(pending.recordFailure("b"), 2)
        pending.remove("b")
        XCTAssertNil(pending.load("b"))
        XCTAssertTrue(pending.pending().isEmpty)
        try pending.save(capture("b"))
        XCTAssertEqual(pending.recordFailure("b"), 1)
    }

    func testPurgeEmptiesEverything() throws {
        let pending = SharePending(directory: dir)
        try pending.save(capture("c"))
        try pending.save(capture("d"))
        pending.purge()
        XCTAssertTrue(pending.pending().isEmpty)
    }

    func testAnIdCannotLeaveTheFolder() throws {
        let pending = SharePending(directory: dir)
        try pending.save(capture("../../x"))
        XCTAssertEqual(pending.pending().map(\.id), ["x"])
    }

    func testTheJournalKeepsTheLatestOutcomeAndOnlyTheLastFew() {
        let journal = ShareJournal(file: dir.appendingPathComponent("journal.json"))
        XCTAssertNil(journal.latest("s1"))
        journal.record("s1", .queued, now: 1)
        journal.record("S1", .sent, now: 2)
        XCTAssertEqual(journal.latest("s1")?.outcome, .sent)
        journal.record("s2", .failed, String(repeating: "x", count: 500), now: 3)
        XCTAssertEqual(journal.latest("s2")?.detail?.count, 200)
        for i in 0..<(ShareJournal.keep + 5) { journal.record("n\(i)", .queued, now: Double(10 + i)) }
        XCTAssertNil(journal.latest("s1"))
        XCTAssertNotNil(journal.latest("n\(ShareJournal.keep + 4)"))
        journal.clear()
        XCTAssertNil(journal.latest("n\(ShareJournal.keep + 4)"))
    }

    func testASessionSentAgainFromItsReportCarriesNoLiveParts() {
        let c = ShareCapture.fromStore(sessionID: "e", startedAt: Date(timeIntervalSince1970: 5))
        XCTAssertTrue(c.fromStore)
        XCTAssertTrue(c.lines.isEmpty)
        XCTAssertNil(c.attempt)
        XCTAssertFalse(c.moduleScanRan)
    }

    /// The module text is masked when the capture is written, because `VAGModuleResult` cannot go to disk
    /// and `build()` only ever sees the payload form. So the VIN it masks with has to be the one `build()`
    /// would have used — the vehicle's stored VIN first — and not merely the one the car answered with this
    /// session, which on a car whose VIN was read once and stored is nothing at all.
    func testAModuleIsMaskedWithTheStoredVINWhenTheCarDidNotSayItThisSession() throws {
        // Serial (characters 12-17): 123456.
        let c = Self.coded("b", vin: nil, coding: "12 34 123456 00")

        let withStored = try XCTUnwrap(c.persistable(storedVIN: "WAUZZZGYXRA123456").storedModules?.first)
        XCTAssertFalse(try XCTUnwrap(withStored.coding).contains("123456"),
                       "the stored VIN's serial is masked out of the module's coding")

        let without = try XCTUnwrap(c.persistable(storedVIN: nil).storedModules?.first)
        XCTAssertTrue(try XCTUnwrap(without.coding).contains("123456"),
                      "with no VIN to mask with there is nothing to find: this is what the stored VIN is for")
    }

    /// The VIN the car did report this session is masked too, the way `build()` passes it as `otherVIN`.
    func testTheSessionVINIsMaskedAsWellAsTheStoredOne() throws {
        let c = Self.coded("c", vin: "WAUZZZGYXRA999888", coding: "999888 and 123456")
        let m = try XCTUnwrap(c.persistable(storedVIN: "WAUZZZGYXRA123456").storedModules?.first)
        let coding = try XCTUnwrap(m.coding)
        XCTAssertFalse(coding.contains("999888"), "the VIN the car reported this session")
        XCTAssertFalse(coding.contains("123456"), "the VIN the database holds")
    }

    /// A capture of one module whose coding carries whatever the test wants to look for.
    private static func coded(_ id: String, vin: String?, coding: String) -> ShareCapture {
        let module = VAGModuleResult(
            req: "7E0", resp: "7E8", vagAddress: "01", friendlyName: "Engine", friendlyNameTR: "Motor",
            systemName: "ENGINE", partNumber: nil, software: nil, hardware: nil, vin: nil,
            coding: .bytes(coding), faults: [], faultsRead: true)
        return ShareCapture(
            sessionID: id, lines: [], marks: [], identity: [:], vin: vin,
            calibrationID: nil, calibrationVerification: nil,
            respondingECUs: [], supportedPids: [], supportedMids: [],
            modules: [module], moduleScanRan: true, startedAt: Date(timeIntervalSince1970: 90))
    }

    func testACheckpointCopyIsAdoptedUnlessItsSessionIsOpenOrAlreadyHandled() throws {
        let pending = SharePending(directory: dir.appendingPathComponent("pending"))
        try pending.saveCheckpoint(capture("open"))
        try pending.saveCheckpoint(capture("killed"))
        try pending.saveCheckpoint(capture("ended"))
        XCTAssertTrue(pending.holds("killed"))
        XCTAssertTrue(pending.pending().isEmpty)
        let moved = pending.adoptCheckpoints(except: "OPEN", skip: { $0 == "ended" })
        XCTAssertEqual(moved, ["killed"])
        XCTAssertEqual(pending.pending().map(\.id), ["killed"])
        XCTAssertEqual(pending.load("killed")?.lines.first?.text, "0100")
        // The open session's copy stays where it is; the stale one is gone.
        XCTAssertTrue(pending.holds("open"))
        XCTAssertFalse(pending.holds("ended"))
        pending.removeCheckpoint("open")
        XCTAssertFalse(pending.holds("open"))
    }

    func testAnUnsharedClosedSessionIsPickedUpAndNothingElse() throws {
        let path = dir.appendingPathComponent("db.sqlite").path
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let db = Database(path: path)
        try db.open()
        defer { db.close() }
        _ = try db.run("INSERT INTO vehicles (id, created_at, updated_at, manufacturer, model) VALUES ('v', 0, 0, 'Audi', 'A3')")
        func session(_ id: String, start: Double, end: Double?, source: String = "vehicle") throws {
            _ = try db.run("INSERT INTO diagnostic_sessions (id, vehicle_id, started_at, ended_at, data_source) VALUES (?, 'v', ?, ?, ?)",
                           [.text(id), .real(start), end.map { .real($0) } ?? .null, .text(source)])
        }
        let now = 10_000_000.0
        try session("lost", start: now - 3600, end: now - 3000)          // ended by a checkpoint, never shared
        try session("shared", start: now - 3500, end: now - 3400)        // has a journal entry
        try session("running", start: now - 100, end: now - 50)          // the open session
        try session("waiting", start: now - 2000, end: now - 1900)       // a pending copy exists
        try session("old", start: now - 8 * 86400, end: now - 8 * 86400 + 60)
        try session("before", start: now - 7200, end: now - 7100)        // before sharing was turned on
        try session("sim", start: now - 1000, end: now - 900, source: "simulator")
        try session("open-no-end", start: now - 500, end: nil)

        let pending = SharePending(directory: dir.appendingPathComponent("pending"))
        try pending.save(capture("waiting"))
        let queue = ShareQueue(directory: dir.appendingPathComponent("queue"))
        let journal = ShareJournal(file: dir.appendingPathComponent("journal.json"))
        journal.record("shared", .sent, now: now - 3300)

        let wasOn = ShareSettings.enabled, wasSince = ShareSettings.enabledSince
        defer { ShareSettings.enabled = wasOn; ShareSettings.enabledSince = wasSince }
        ShareSettings.enabled = true
        ShareSettings.enabledSince = now - 5000

        DataSharing.recoverUnshared(openSession: "RUNNING", installID: "i", client: .init(appVersion: "t", osVersion: "t", locale: "tr"),
                                    queue: queue, pending: pending, journal: journal, now: now, database: db)
        XCTAssertNotNil(journal.latest("lost"))
        for id in ["running", "waiting", "old", "before", "sim", "open-no-end"] { XCTAssertNil(journal.latest(id)) }
        XCTAssertEqual(journal.latest("shared")?.outcome, .sent)
    }

    // MARK: - Review fixes (2026-12-19)

    /// The journal keeps 200 entries; a busy week can push a session out while it is still inside the 7 days the
    /// unshared scan looks back. The handled marker is not capped, and only final outcomes and a queued payload set it.
    func testAHandledSessionStaysHandledAfterItsJournalEntryIsPushedOut() {
        let journal = ShareJournal(file: dir.appendingPathComponent("journal.json"))
        let now = Date().timeIntervalSince1970
        journal.record("S1", .sent, now: now)
        XCTAssertTrue(journal.isHandled("s1"))
        for i in 0..<(ShareJournal.keep + 5) { journal.record("n\(i)", .skipped, now: now) }
        XCTAssertNil(journal.latest("s1"))
        XCTAssertTrue(journal.isHandled("S1"))
        // A checkpoint copy that could not be saved, or a build to be tried again, is not on its way.
        journal.record("cp", .queued, "checkpoint copy not saved: disk full", now: now)
        XCTAssertFalse(journal.isHandled("cp"))
        journal.markHandled("cp", now: now)
        XCTAssertTrue(journal.isHandled("cp"))
        // Marks older than 8 days are dropped at the next write.
        journal.markHandled("old", now: now - ShareJournal.handledAge - 60)
        journal.markHandled("new", now: now)
        XCTAssertFalse(journal.isHandled("old"))
        journal.clear()
        XCTAssertFalse(journal.isHandled("S1"))
    }

    /// The unshared scan and the checkpoint adoption go by the handled marker, and skip a session whose end is
    /// being built right now; a failed checkpoint write leaves the session to be found.
    func testRecoveryGoesByTheHandledMarker() throws {
        let path = dir.appendingPathComponent("db.sqlite").path
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let db = Database(path: path)
        try db.open()
        defer { db.close() }
        _ = try db.run("INSERT INTO vehicles (id, created_at, updated_at, manufacturer, model) VALUES ('v', 0, 0, 'Audi', 'A3')")
        let now = 10_000_000.0
        for (k, id) in ["evicted", "cpfail", "building"].enumerated() {
            _ = try db.run("INSERT INTO diagnostic_sessions (id, vehicle_id, started_at, ended_at, data_source) VALUES (?, 'v', ?, ?, 'vehicle')",
                           [.text(id), .real(now - 3000 + Double(k)), .real(now - 2000)])
        }
        let pending = SharePending(directory: dir.appendingPathComponent("pending"))
        let queue = ShareQueue(directory: dir.appendingPathComponent("queue"))
        let journal = ShareJournal(file: dir.appendingPathComponent("journal.json"))
        journal.markHandled("evicted")                                   // its entry is gone, the marker is not
        journal.record("cpfail", .queued, "checkpoint copy not saved: disk full")
        ShareInFlight.shared.insert("BUILDING")
        defer { ShareInFlight.shared.remove("building") }

        let wasOn = ShareSettings.enabled, wasSince = ShareSettings.enabledSince
        defer { ShareSettings.enabled = wasOn; ShareSettings.enabledSince = wasSince }
        ShareSettings.enabled = true
        ShareSettings.enabledSince = now - 5000
        DataSharing.recoverUnshared(openSession: nil, installID: "i", client: .init(appVersion: "t", osVersion: "t", locale: "tr"),
                                    queue: queue, pending: pending, journal: journal, now: now, database: db)
        XCTAssertNil(journal.latest("evicted"))
        XCTAssertNil(journal.latest("building"))
        // Picked up: its entry is no longer the failed checkpoint's.
        XCTAssertNotNil(journal.latest("cpfail"))
        XCTAssertFalse(journal.latest("cpfail")?.detail == "checkpoint copy not saved: disk full")

        // Checkpoint copies: one handled (stale), one being built, one to adopt.
        try pending.saveCheckpoint(capture("evicted"))
        try pending.saveCheckpoint(capture("building"))
        try pending.saveCheckpoint(capture("killed"))
        let moved = pending.adoptCheckpoints(except: nil, skip: { journal.isHandled($0) || ShareInFlight.shared.contains($0) })
        XCTAssertEqual(moved, ["killed"])
        XCTAssertFalse(pending.holds("evicted"))
    }

    /// A session an earlier run never closed (killed in the foreground before any checkpoint) is closed at its
    /// last sample, or its start; the open session and this run's sessions are left alone.
    func testDanglingSessionsAreClosedAtTheirLastSample() throws {
        let path = dir.appendingPathComponent("db.sqlite").path
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let db = Database(path: path)
        try db.open()
        defer { db.close() }
        _ = try db.run("INSERT INTO vehicles (id, created_at, updated_at, manufacturer, model) VALUES ('v', 0, 0, 'Audi', 'A3')")
        for (id, start) in [("with-samples", 100.0), ("no-samples", 200.0), ("OPEN", 300.0), ("this-run", 2_000.0)] {
            _ = try db.run("INSERT INTO diagnostic_sessions (id, vehicle_id, started_at, data_source) VALUES (?, 'v', ?, 'vehicle')",
                           [.text(id), .real(start)])
        }
        _ = try db.run("INSERT INTO diagnostic_sessions (id, vehicle_id, started_at, ended_at, data_source) VALUES ('ended', 'v', 50, 60, 'vehicle')")
        for ts in [110.0, 150.0, 130.0] {
            _ = try db.run("INSERT INTO telemetry_samples (session_id, signal, ts, value) VALUES ('with-samples', 'rpm', ?, 800)", [.real(ts)])
        }
        XCTAssertEqual(DataSharing.closeDangling(except: "open", startedBefore: 1_000, database: db), 2)
        func end(_ id: String) throws -> Double? {
            try db.first("SELECT ended_at FROM diagnostic_sessions WHERE id = ?", [.text(id)])?["ended_at"]?.doubleValue
        }
        XCTAssertEqual(try end("with-samples"), 150)
        XCTAssertEqual(try end("no-samples"), 200)
        XCTAssertNil(try end("OPEN"))
        XCTAssertNil(try end("this-run"))
        XCTAssertEqual(try end("ended"), 60)
    }
}
