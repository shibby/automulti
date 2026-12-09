import Foundation
import XCTest
@testable import OpenCar

/// Label packs, PR codes, failure types and the fault environment — the same vectors as the desktop's
/// tests/test_vag_knowledge.py. The data files are read from the source tree, so this also runs outside Xcode
/// with `swiftc` and an XCTest shim.
final class VAGKnowledgeTests: XCTestCase {
    private func resource(_ name: String) throws -> Data {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        return try Data(contentsOf: root.appendingPathComponent("OpenCar/Resources/\(name)"))
    }

    let golf7 = "WVWZZZAUZHW000815"  // chassis AU = MQB
    let polo = "WVWZZZ6RZEY000815"  // 6R = PQ25

    func testFailureTypes() {
        XCTAssertEqual(FailureType.name(forCode: "P0005-74"), "Actuator slipping")
        XCTAssertEqual(FailureType.name(0x13), "Circuit open")
        XCTAssertNil(FailureType.name(0xF7))
        XCTAssertNil(FailureType.name(forCode: "P0005"))
    }

    func testEnvironmentBitwerkLayout() {
        let t = VWTimestamp.encode(year: 2025, month: 10, day: 9, hour: 8, minute: 53, second: 20)
        let km = 123_456
        let rec: [UInt8] = [0x01, 0x02, 7, 0x02, 0x00, UInt8(km >> 16), UInt8(km >> 8 & 0xFF), UInt8(km & 0xFF), 0, 0,
                            UInt8(t >> 24), UInt8(t >> 16 & 0xFF), UInt8(t >> 8 & 0xFF), UInt8(t & 0xFF)]
        let env = FaultEnvironment.parse(rec)
        XCTAssertEqual(env.priority, 2)
        XCTAssertEqual(env.occurrences, 7)
        XCTAssertEqual(env.mileageKm, 123_456)
        XCTAssertEqual(env.date, "2025-10-09T08:53:20Z")
        XCTAssertNil(VWTimestamp.decode(0))

        let dtc: [UInt8] = [0x00, 0x05, 0x74]
        XCTAssertEqual(FaultEnvironment.request(dtc: dtc), [0x19, 0x06, 0x00, 0x05, 0x74, 0xFF])
        let answer = [EcuResponse(source: "77D", payload: [0x59, 0x06] + dtc + [0x08, 0x01, 0x03, 0x05])]
        XCTAssertEqual(FaultEnvironment.from(answer, dtc: dtc)?.occurrences, 5)
        XCTAssertNil(FaultEnvironment.from([EcuResponse(source: "77D", payload: [0x7F, 0x19, 0x12])], dtc: dtc))
    }

    func testLabelPacksChosenByChassis() throws {
        let packs = try LabelPacks.decode(resource("vag-label-packs.json"))
        XCTAssertEqual(packs.count, 9)
        var bcm = [UInt8](repeating: 0, count: 30)
        bcm[11] = 0b100
        let mqb = try XCTUnwrap(LabelPacks.named(packs, vagAddress: "09", coding: bcm, vin: golf7))
        XCTAssertEqual(mqb.pack.id, "vibesodb2.mqb_bcm_0x09")
        XCTAssertEqual(mqb.bits.first { $0.label.byte == 11 && $0.label.bit == 2 }?.on, true)
        XCTAssertEqual(LabelPacks.named(packs, vagAddress: "09", coding: bcm, vin: polo)?.pack.id, "vibesodb2.pq25_bcm_0x09")
        // No VIN: three platforms fit, so nothing is named.
        XCTAssertNil(LabelPacks.named(packs, vagAddress: "09", coding: bcm, vin: nil))
        XCTAssertEqual(LabelPacks.candidates(packs, vagAddress: "09", codingLength: 30, vin: nil).count, 3)
        XCTAssertNil(LabelPacks.named(packs, vagAddress: "09", coding: Array(bcm.prefix(29)), vin: golf7))
        for p in packs { XCTAssertNil(VAGTools.safetyCritical(String(format: "%03X", p.requestID)), p.id) }
    }

    func testPRCodes() throws {
        let pr = try PRCodes(data: resource("vag-pr-codes.json"))
        XCTAssertEqual(pr.table.count, 14275)
        let r = try pr.decode("1KE 1lj, 7X2\n8T1 ZZZ 1KE")
        XCTAssertEqual(r.codes.map(\.code), ["1KE", "1LJ", "7X2", "8T1"])
        XCTAssertEqual(r.codes[0].family, "BAH")
        XCTAssertEqual(r.unknown, ["ZZZ"])
        XCTAssertThrowsError(try pr.decode("no codes here!"))
    }

    func testVINDecode() throws {
        let d = try VINDecoder(data: resource("vag-vin.json"))
        let golf = try d.decode(golf7, referenceYear: 2026)
        XCTAssertEqual(golf.title, "2017 Volkswagen Golf 7")
        XCTAssertEqual(golf.platform, "mqb")
        XCTAssertEqual(golf.checkDigit, .notUsed)
        XCTAssertEqual(golf.serial, "000815")
        XCTAssertEqual(VINDecoder.checkDigit("1M8GDM9AXKP042788"), "X")
        XCTAssertEqual(try d.decode("1M8GDM9AXKP042788", referenceYear: 2026).checkDigit, .valid)
        XCTAssertEqual(try d.decode("1M8GDM9A1KP042788", referenceYear: 2026).checkDigit, .invalid(expected: "X"))
        XCTAssertEqual(try d.decode("WAUZZZ8V0AA000001", referenceYear: 2026).modelYear, 2010)
        let unknown = try d.decode("WVWZZZ99ZLW000001", referenceYear: 2026)
        XCTAssertNil(unknown.model)
        XCTAssertEqual(unknown.platform, "mqb")
        XCTAssertTrue(unknown.platformInferred)
        XCTAssertThrowsError(try d.decode("WVWZZZAUZHW00081O"))
        // A real 2024 A3 8Y: its VIN carries model code GY, not 8Y.
        let a3 = try d.decode("WAUZZZGYXRA071921", referenceYear: 2026)
        XCTAssertEqual(a3.model, "A3 8Y")
        XCTAssertEqual(a3.platform, "mqb")
        XCTAssertFalse(a3.platformInferred)
        XCTAssertEqual(a3.modelYear, 2024)
        XCTAssertEqual(a3.checkDigit, .valid)
    }

    func testScanFamilyFromVIN() throws {
        XCTAssertEqual(ScanFamily.of(vin: golf7), .vag)
        XCTAssertEqual(ScanFamily.of(vin: "UU1HSDAG000000001"), .renault)  // Dacia
        XCTAssertEqual(ScanFamily.of(vin: "VF1RFB00000000001"), .renault)
        XCTAssertEqual(ScanFamily.of(vin: "WBA8E9C50GK000001"), .bmw)
        XCTAssertEqual(ScanFamily.of(vin: "JTDKB20U000000001"), .other)
        XCTAssertNil(ScanFamily.of(vin: nil))
        // Every maker code in the VIN table is a VW-group one.
        let d = try VINDecoder(data: resource("vag-vin.json"))
        for w in d.table.wmi.keys { XCTAssertTrue(ScanFamily.vagWMIs.contains(w), w) }
    }

    func testGenericPlanAnyMake() {
        let plan = VAGCatalog.generic()
        XCTAssertEqual(plan.first?.req, "700")
        XCTAssertEqual(plan.first?.resp, "708")
        XCTAssertEqual(plan.last?.req, "7F7")
        XCTAssertFalse(plan.contains { $0.req == "7DF" })
        XCTAssertEqual(plan.first { $0.req == "7E0" }?.resp, "7E8")
        XCTAssertEqual(plan.count, 247)
    }

    func testBMWDCANPlanAndExtendedFrames() throws {
        let plan = VAGCatalog.bmwDCAN()
        XCTAssertEqual(plan.first?.req, "6F1:01")
        XCTAssertEqual(plan.first { $0.req == "6F1:12" }?.resp, "612:F1")
        XCTAssertFalse(plan.contains { $0.req == "6F1:DF" })
        XCTAssertEqual(plan.count, 238)
        // 612 answers with F1 before each PCI: a single negative frame, then a multi-frame VIN.
        let single = try Elm327.parseCanReply(["612F1037F2231"], headerLen: 3, extRx: 0xF1)
        XCTAssertEqual(single.first?.payload, [0x7F, 0x22, 0x31])
        let vin: [UInt8] = [0x62, 0xF1, 0x90] + Array("WBA5R10000FH00001".utf8)
        let lines = ["612F11014" + Bytes.hex(Array(vin[0..<5])), "612F121" + Bytes.hex(Array(vin[5..<11])),
                     "612F122" + Bytes.hex(Array(vin[11..<17])), "612F123" + Bytes.hex(Array(vin[17...])) + "AAAAAA"]
        XCTAssertEqual(try Elm327.parseCanReply(lines, headerLen: 3, extRx: 0xF1).first?.payload, vin)
    }
}
