import XCTest
@testable import OpenCar

/// Tests for the read-only manufacturer (VAG) module scan.
///
/// The decoder cases are driven from real multi-frame captures of an Audi A3 8Y (the `.out` files bundled as
/// test resources), so a reply that decodes here is one that decoded on the car. The read-only enforcement
/// is proved twice: the pure allowlist in `VAGScan`, and the adapter refusing a write service on the wire.
///
/// The same assertions run outside Xcode from a scratch Swift program (see the PR notes): Xcode is not
/// installed in the authoring environment, so these were verified by compiling the pure Core sources with
/// `swiftc` and running the equivalent checks against the identical fixtures.
final class VAGScanTests: XCTestCase {

    // MARK: - Fixture plumbing

    /// Rebuilds, per (module request header, data command), the reassembly input the app would see: the
    /// first frame plus any indented continuation frames, fed through the app's own parser.
    private func parse(_ name: String) throws -> [String: [String: String]] {
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: name, withExtension: "out"),
                                "fixture \(name).out missing from the test bundle")
        let text = try String(contentsOf: url, encoding: .utf8)
        var out: [String: [String: String]] = [:]
        var curReq = ""
        var key: (String, String)?
        var buf: [String] = []
        func flush() {
            if let (r, c) = key { out[r, default: [:]][c] = buf.joined(separator: "\n") }
            key = nil; buf = []
        }
        func isHexCmd(_ s: String) -> Bool {
            s.count >= 4 && s.allSatisfy { "0123456789ABCDEF".contains($0) }
        }
        for rawLine in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.isEmpty { continue }
            if line.contains("→") {
                flush()
                let parts = line.components(separatedBy: "→")
                let cmd = parts[0].trimmingCharacters(in: .whitespaces)
                let result = parts.count > 1 ? parts[1].trimmingCharacters(in: .whitespaces) : ""
                if cmd.hasPrefix("ATSH") { curReq = String(cmd.dropFirst(4)) }
                if isHexCmd(cmd) { key = (curReq, cmd); buf = [result] }
            } else if key != nil {
                buf.append(line)
            }
        }
        flush()
        return out
    }

    private func responses(_ fx: [String: [String: String]], _ req: String, _ cmd: String) -> [EcuResponse] {
        guard let frames = fx[req]?[cmd] else { return [] }
        if frames.uppercased().contains("NO DATA") { return [] }
        return (try? Elm327.parseCanReply(Elm327.cleanLines(frames), headerLen: 3)) ?? []
    }

    private func outcome(_ fx: [String: [String: String]], _ req: String, _ did: VAGScan.DID) -> VAGScan.DIDOutcome {
        VAGScan.classify(responses(fx, req, String(format: "22%04X", did.rawValue)), did: did)
    }

    // MARK: - Read-only enforcement

    func testAllowlistIsReadOnly() {
        XCTAssertEqual(VAGScan.allowedServices, [0x22, 0x19])
        XCTAssertTrue(VAGScan.isReadOnly([0x22, 0xF1, 0x97]))
        XCTAssertTrue(VAGScan.isReadOnly([0x19, 0x02, 0xFF]))
        for write: UInt8 in [0x2E, 0x2F, 0x31, 0x27, 0x14, 0x11, 0x10, 0x28, 0x34, 0x3B, 0x85] {
            XCTAssertFalse(VAGScan.isReadOnly([write, 0x00]), "service 0x\(String(write, radix: 16)) must be refused")
        }
    }

    func testAdapterAllowlistExcludesWrites() {
        XCTAssertTrue(Elm327Adapter.readOnlyServices.contains(0x22))
        XCTAssertTrue(Elm327Adapter.readOnlyServices.contains(0x19))
        for write: UInt8 in [0x2E, 0x2F, 0x31, 0x27, 0x14, 0x11, 0x34, 0x3B, 0x85] {
            XCTAssertFalse(Elm327Adapter.readOnlyServices.contains(write))
        }
    }

    /// The real wire-level proof: a write service handed to `scanModule` is refused before anything is sent.
    ///
    /// On the main actor because `TrafficLog` is: it is observed by SwiftUI, so it may only be built there.
    @MainActor
    func testAdapterRefusesWriteService() async {
        let adapter = Elm327Adapter(stream: FakeStream(), log: TrafficLog())
        do {
            _ = try await adapter.scanModule(request: "713", reply: "77D", reads: [[0x2E, 0xF1, 0x90, 0x00]])
            XCTFail("a write (0x2E) must not be sent by the module scan")
        } catch {
            // Expected: the allowlist refuses it.
        }
    }

    // MARK: - Catalogue

    func testBundledCatalogueDecodes() throws {
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "vag-module-catalog", withExtension: "json"))
        let cat = try VAGCatalog.decode(Data(contentsOf: url))
        XCTAssertEqual(cat.family, "vag")
        XCTAssertEqual(cat.modules.count, 23)
        XCTAssertEqual(cat.modules.first { $0.req == "710" }?.resp, "77A")  // req + 0x6A
        XCTAssertEqual(cat.modules.first { $0.req == "7E0" }?.resp, "7E8")  // req + 0x08
        XCTAssertTrue(cat.modules.first { $0.req == "7E0" }?.obdRange ?? false)
    }

    func testSweepAddressing() {
        let sweep = VAGCatalog.sweep()
        XCTAssertEqual(sweep.count, 0x775 - 0x700 + 1)  // replies stay within 0x76A–0x7DF (11-bit)
        XCTAssertEqual(sweep.last?.resp, "7DF")
        XCTAssertEqual(sweep.first { $0.req == "757" }?.resp, "7C1")  // 0x757 + 0x6A
    }

    /// The sweep's 0.6 s probe used to be the app's whole wait, while ATST96 makes the adapter itself listen
    /// 0.6 s before NO DATA: the first empty address timed out on the app side and ended the scan.
    func testReadDeadlineOutlastsAdapterListening() {
        XCTAssertEqual(VAGScan.adapterListenCommand, "ATST96")
        XCTAssertEqual(VAGScan.adapterListen, Double(0x96) * 0.004, accuracy: 0.0001)
        for requested in [0, 0.6, 1.5, 2.0] {
            XCTAssertGreaterThan(VAGScan.readDeadline(requested), VAGScan.adapterListen + 0.5)
            XCTAssertGreaterThanOrEqual(VAGScan.readDeadline(requested), requested)
        }
        XCTAssertEqual(VAGScan.readDeadline(2.0), 2.0)  // the body reads keep their longer wait
    }

    // MARK: - Identity decoding (scan2.out)

    func testIdentityFields() throws {
        let fx = try parse("scan2")
        XCTAssertEqual(VAGScan.text(outcome(fx, "713", .systemName)), "ESC")
        XCTAssertEqual(VAGScan.text(outcome(fx, "713", .partNumber)), "5WA614517BM")
        XCTAssertEqual(VAGScan.text(outcome(fx, "713", .software)), "0133")
        XCTAssertEqual(VAGScan.text(outcome(fx, "713", .hardware)), "5WA614517P")
        // System name with internal spaces, trimmed only at the ends.
        XCTAssertEqual(VAGScan.text(outcome(fx, "746", .systemName)), "AC Automat")
        // System name with embedded NUL bytes dropped.
        XCTAssertEqual(VAGScan.text(outcome(fx, "70E", .systemName)), "BCM37w_M")
        XCTAssertEqual(VAGScan.text(outcome(fx, "710", .systemName)), "GW2020 High")
        XCTAssertEqual(VAGScan.text(outcome(fx, "715", .systemName)), "AirbagVW40")
        XCTAssertEqual(VAGScan.text(outcome(fx, "773", .systemName)), "MU-TH-ND-RW")
    }

    func testCodingReadLockedAndPresence() throws {
        let fx = try parse("scan2")
        if case .bytes = VAGScan.coding(outcome(fx, "713", .coding)) {} else { XCTFail("77D coding should read") }
        XCTAssertEqual(VAGScan.coding(outcome(fx, "70E", .coding)), .locked)   // BCM is SFD-locked (7F 22 31)

        // Engine answered NRC 0x11 to every UDS DID → not present via the manufacturer scan.
        XCTAssertEqual(outcome(fx, "7E0", .systemName), .negative(0x11))
        XCTAssertFalse(VAGScan.isPresent(outcome(fx, "7E0", .systemName)))
        // 776 was silent → not present.
        XCTAssertEqual(outcome(fx, "70C", .systemName), .silent)
        XCTAssertFalse(VAGScan.isPresent(outcome(fx, "70C", .systemName)))
        XCTAssertTrue(VAGScan.isPresent(outcome(fx, "713", .systemName)))
    }

    // MARK: - Fault memory, service 0x19 (scan3.out / scan4.out)

    func testFaultMemory() throws {
        let s3 = try parse("scan3")
        let s4 = try parse("scan4")

        let f7E9 = VAGScan.faults(responses(s3, "7E1", "1902FF"))
        XCTAssertTrue(f7E9.read); XCTAssertEqual(f7E9.faults.count, 0)   // pending then 59 02 FF

        let f7B0 = VAGScan.faults(responses(s4, "746", "190209"))
        XCTAssertTrue(f7B0.read); XCTAssertEqual(f7B0.faults.count, 0)   // 59 02 19, mask only

        let f77F = VAGScan.faults(responses(s4, "715", "190209"))
        XCTAssertEqual(f77F.faults.count, 5)
        XCTAssertEqual(f77F.faults.first?.code, "P1069-06")

        XCTAssertEqual(VAGScan.faults(responses(s4, "757", "190209")).faults.count, 4)

        let f7DD = VAGScan.faults(responses(s4, "773", "190209"))
        XCTAssertEqual(f7DD.faults.count, 1)
        XCTAssertEqual(f7DD.faults.first?.code, "P0015-99")
        XCTAssertEqual(f7DD.faults.first?.status.raw, 0x08)

        // A large multi-frame 59 02 must reassemble and decode without throwing.
        let f77D = VAGScan.faults(responses(s3, "713", "1902FF"))
        XCTAssertTrue(f77D.read)
        XCTAssertGreaterThan(f77D.faults.count, 10)
    }
}

/// A do-nothing byte stream for the read-only enforcement test: `scanModule` refuses a write before it ever
/// touches the transport, so the stream is never actually read from on that path.
private final class FakeStream: ByteStream {
    var streamDescription: String { "fake" }
    var details: [String: String] { [:] }
    func open() async throws {}
    func close() async {}
    func write(_ data: [UInt8]) async throws {}
    func readUntil(_ terminator: UInt8, timeout: TimeInterval) async throws -> [UInt8] {
        Array("OK\r>".utf8)
    }
}
