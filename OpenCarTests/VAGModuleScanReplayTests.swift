import Foundation
import XCTest
@testable import OpenCar

/// The module scan replayed against a real full sweep of a 2024 Audi A3 8Y (Vgate iCar Pro, 2026-12-09): the
/// app's capture of every ELM327 command and reply, `Fixtures/a3-8y-sweep-2026-12-09-vgate.jsonl`. Same capture
/// and expectations as the desktop's `test_real_sweep_keeps_every_module_and_counts_only_faults`. The files are
/// read from the source tree, so this also runs outside Xcode with `swiftc` and an XCTest shim.
final class VAGModuleScanReplayTests: XCTestCase {
    private static let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()

    struct Timeout: LocalizedError { var errorDescription: String? { "the adapter did not answer within 2.0 s" } }

    /// Per request header: its reply filter and, per command sent, the reply lines (nil = never answered).
    private func capture() throws -> [String: (resp: String, cmds: [String: [String]?])] {
        let url = Self.root.appendingPathComponent("OpenCarTests/Fixtures/a3-8y-sweep-2026-12-09-vgate.jsonl")
        let rows = try String(contentsOf: url, encoding: .utf8).split(separator: "\n").dropFirst().map {
            try JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] ?? [:]
        }
        var out: [String: (resp: String, cmds: [String: [String]?])] = [:]
        var req = "", resp = ""
        for (i, r) in rows.enumerated() where r["dir"] as? String == "tx" {
            let cmd = (r["data"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if cmd.hasPrefix("ATSH") { req = String(cmd.dropFirst(4)); continue }
            if cmd.hasPrefix("ATCRA") { resp = String(cmd.dropFirst(5)); continue }
            if cmd.hasPrefix("AT") || cmd.hasPrefix("ST") || req.isEmpty || resp.isEmpty { continue }
            let next = i + 1 < rows.count ? rows[i + 1] : [:]
            let lines: [String]? = next["dir"] as? String == "rx"
                ? Elm327.cleanLines((next["data"] as? String ?? "").replacingOccurrences(of: ">", with: ""))
                : nil
            out[req, default: (resp, [:])].cmds[cmd] = lines
        }
        return out
    }

    private func catalogue() throws -> [VAGModule] {
        let url = Self.root.appendingPathComponent("OpenCar/Resources/vag-module-catalog.json")
        return try VAGCatalog.decode(Data(contentsOf: url)).modules
    }

    func testRealSweepKeepsEveryModuleAndCountsOnlyFaults() async throws {
        let blocks = try capture()
        var sent: [[UInt8]] = []
        let ask: VAGModuleScan.Ask = { module, reads, _ in
            sent.append(contentsOf: reads)
            guard let entry = blocks[module.req], entry.resp == module.resp else { return reads.map { _ in [] } }
            var out: [[EcuResponse]] = []
            for payload in reads {
                var cmd = Bytes.hex(payload).replacingOccurrences(of: " ", with: "")
                // The car was captured with mask FF; the scan asks 2D first. Same reply, filtered by the scan.
                if entry.cmds[cmd] == nil, cmd.hasPrefix("1902") {
                    cmd = entry.cmds.keys.first { $0.hasPrefix("1902") } ?? cmd
                }
                guard let answer = entry.cmds[cmd] else { out.append([]); continue }
                guard let lines = answer else { throw Timeout() }
                out.append((try? Elm327.parseCanReply(lines, headerLen: 3)) ?? [])
            }
            return out
        }

        var found: [String: VAGModuleResult] = [:]
        for module in VAGCatalog.fullPlan(try catalogue()) {
            if let r = try await VAGModuleScan.scanOne(module, vw: true, probeTimeout: 0.6, ask: ask) {
                found[r.req] = r
            }
        }

        XCTAssertEqual(found.count, 20, "modules found: \(found.keys.sorted())")
        for r in ["70A", "70E", "710", "712", "713", "714", "715", "731", "732", "73B", "741", "746", "74A", "74B",
                  "74F", "757", "767", "769", "773"] {
            XCTAssertTrue(found[r] != nil, r)
        }
        // The BCM's identity was read; its fault memory then timed out. It stays, marked incomplete.
        let bcm = try XCTUnwrap(found["70E"])
        XCTAssertTrue(bcm.partNumber != nil)
        XCTAssertTrue(bcm.readError != nil)
        XCTAssertEqual(bcm.coding, .locked)  // SFD
        // Named from the module's own F197 where it is a door; from the catalogue otherwise.
        XCTAssertEqual(found["74A"]?.friendlyName, "Door, driver")
        XCTAssertEqual(found["74B"]?.friendlyName, "Door, front passenger")
        XCTAssertEqual(found["74B"]?.friendlyNameTR, "Kapı, ön yolcu")
        XCTAssertFalse(found["714"]?.friendlyName.hasPrefix("Address") ?? true)
        // Only real faults are listed; tests that have not run are counted apart.
        for m in found.values {
            XCTAssertTrue(m.faults.allSatisfy { $0.status.raw & 0x2D != 0 }, m.req)
        }
        let mib = try XCTUnwrap(found["773"])
        XCTAssertTrue(mib.faults.count < 60, "MIB faults: \(mib.faults.count)")
        XCTAssertTrue(mib.notTested > 400, "MIB not tested: \(mib.notTested)")
        XCTAssertEqual(found["731"]?.faults.count, 0)
        XCTAssertEqual(found["731"]?.notTested, 6)
        // Read-only: nothing but 22 and 19 left the scan.
        XCTAssertEqual(Set(sent.compactMap(\.first)), [0x22, 0x19])
        XCTAssertTrue(sent.contains(UDS.readFaults))
    }

    func testFaultMaskFallsBackToFFWhenRefused() async throws {
        let abs = VAGModule(req: "713", resp: "77D", vagAddress: "03", name: "ABS", nameTR: "ABS", obdRange: false)
        var asked: [[UInt8]] = []
        let ask: VAGModuleScan.Ask = { _, reads, _ in
            asked.append(contentsOf: reads)
            return reads.map { r -> [EcuResponse] in
                switch r {
                case VAGScan.DID.systemName.request:
                    return [EcuResponse(source: "77D", payload: [0x62, 0xF1, 0x97, 0x45, 0x53, 0x43])]
                case UDS.readFaults: return [EcuResponse(source: "77D", payload: [0x7F, 0x19, 0x31])]
                case UDS.readByStatusMask:  // one fault (status 08) and one test not yet run (status 50)
                    return [EcuResponse(source: "77D", payload: [0x59, 0x02, 0xFF, 0x00, 0x55, 0x03, 0x08,
                                                                0x00, 0x56, 0x03, 0x50])]
                default: return []
                }
            }
        }
        let m = try await VAGModuleScan.scanOne(abs, vw: false, probeTimeout: 0.6, ask: ask)
        XCTAssertTrue(asked.contains(UDS.readByStatusMask))
        XCTAssertEqual(m?.faults.count, 1)
        XCTAssertEqual(m?.notTested, 1)
        XCTAssertNil(m?.readError)
    }

    func testFullPlanAsksEveryAddressNamedFirst() throws {
        let cat = try catalogue()
        let plan = VAGCatalog.fullPlan(cat)
        let reqs = plan.map(\.req)
        XCTAssertEqual(reqs.count, Set(reqs).count)
        XCTAssertEqual(Array(reqs.prefix(cat.count)), cat.map(\.req))
        for r in ["7E0", "7E1", "7E7", "700", "70A", "731", "741", "773", "775"] { XCTAssertTrue(reqs.contains(r), r) }
        XCTAssertFalse(reqs.contains("776"))
        XCTAssertFalse(reqs.contains("7DF"))
        XCTAssertEqual(plan.first { $0.req == "7E3" }?.resp, "7EB")
        XCTAssertEqual(plan.first { $0.req == "775" }?.resp, "7DF")
        XCTAssertFalse(plan.first { $0.req == "714" }?.name.hasPrefix("Address") ?? true)
    }

    func testDoorNamesFromSystemName() {
        XCTAssertEqual(VAGScan.named(bySystemName: "TSG HFS")?.en, "Door, rear (driver side)")
        XCTAssertEqual(VAGScan.named(bySystemName: " tsg  hbfs ")?.tr, "Kapı, arka (yolcu tarafı)")
        XCTAssertNil(VAGScan.named(bySystemName: "ESC"))
        XCTAssertNil(VAGScan.named(bySystemName: nil))
    }
}
