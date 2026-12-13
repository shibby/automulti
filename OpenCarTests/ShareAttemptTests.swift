import XCTest
@testable import OpenCar

/// Contact that never became a session (share v3), and the pieces it shares with a session: the reason it ended,
/// and the traffic, all without the VIN's serial or the adapter's address.
///
/// Xcode is not installed in the authoring environment, so the same assertions were also compiled with `swiftc` and
/// run from a scratch program; see the PR notes.
final class ShareAttemptTests: XCTestCase {
    private let vin = "VF1HJD20X12345678"
    private let client = SharePayload.Client(appVersion: "1.5", osVersion: "26.1", locale: "tr-TR")

    private func capture(host: String? = "192.168.0.10", vin: String? = nil) -> ShareCapture {
        ShareCapture(
            sessionID: "11111111-2222-4333-8444-555555555555",
            lines: [
                .init(at: Date(timeIntervalSince1970: 1), dir: "tx", text: "0902"),
                .init(at: Date(timeIntervalSince1970: 2), dir: "rx", text: "49 02 01 56 46"),
                .init(at: Date(timeIntervalSince1970: 3), dir: "error",
                      text: "192.168.0.10:35000 refused; peripheral 0F0E0D0C-1111-2222-3333-444455556666"),
                .init(at: Date(timeIntervalSince1970: 4), dir: "tx", text: "0100"),
                .init(at: Date(timeIntervalSince1970: 5), dir: "rx", text: "41 00 BE"),
            ],
            marks: [], identity: ["elm_version": "ELM327 v1.5"], vin: vin, calibrationID: nil,
            calibrationVerification: nil, respondingECUs: [], supportedPids: [], supportedMids: [], modules: [],
            moduleScanRan: false, startedAt: Date(timeIntervalSince1970: 0),
            endReason: "no answer from 192.168.0.10", host: host, attempt: "connect_failed", transport: "wifi")
    }

    func testFailedConnection() throws {
        let p = try XCTUnwrap(try ShareBuilder.build(capture(), installID: "i", client: client))
        XCTAssertEqual(p.record, "attempt")
        XCTAssertEqual(p.shareVersion, 3)
        XCTAssertEqual(p.attempt, .init(event: "connect_failed", detail: "no answer from [host]"))
        XCTAssertEqual(p.session.transport, "wifi")
        XCTAssertEqual(p.adapter.identity, "ELM327 v1.5")
        XCTAssertEqual(p.traffic.map(\.text),
                       ["0902", VINRedaction.redacted, "[host]:35000 refused; peripheral [uuid]", "0100", "41 00 BE"])
        let json = String(decoding: try ShareEncoding.encoder().encode(p), as: UTF8.self)
        XCTAssertTrue(json.contains("\"record\":\"attempt\"") && json.contains("\"share_version\":3"))
        XCTAssertFalse(json.contains("\"modules\"") || json.contains("192.168"))
    }

    func testFakeAdapterIsNeverSent() throws {
        XCTAssertNil(try ShareBuilder.build(capture(host: "127.0.0.1"), installID: "i", client: client))
        XCTAssertNil(try ShareBuilder.build(capture(vin: "VF1TESTVAN1234567"), installID: "i", client: client))
    }

    /// A payload an earlier version left in the queue has none of the new keys and must still be sent.
    func testPayloadQueuedByAnEarlierVersionStillDecodes() throws {
        let p = try XCTUnwrap(try ShareBuilder.build(capture(), installID: "i", client: client))
        var d = try XCTUnwrap(JSONSerialization.jsonObject(with: ShareEncoding.encoder().encode(p)) as? [String: Any])
        for k in ["record", "attempt", "writes", "dtc_reads", "share_version"] { d[k] = nil }
        let old = try JSONDecoder().decode(SharePayload.self, from: JSONSerialization.data(withJSONObject: d))
        XCTAssertNil(old.record)
        XCTAssertEqual(old.traffic, p.traffic)
    }

    // MARK: - Text a control unit stored about the owner (PrivateText)

    /// The shape a BMW head unit stored (2026-12-13): a MAC address and a phone's name inside a fault snapshot.
    func testSnapshotTextIsMasked() {
        let name = Array("Ali iPhone\u{2019}u".utf8)
        let bytes: [UInt8] = [0x01, 0x0C, 0x17, 0xEC] + Array("70:22:FE:5E:99:F0".utf8) + [0x17, 0xD5, 0x00, 0x00, 0x17, 0xD1]
            + name + [0x17, 0x50, 0x77, 0x17, 0x51, 0x19]
        let hex = bytes.map { String(format: "%02X", $0) }.joined(separator: " ")
        let masked = PrivateText.maskTextRuns(hex)
        XCTAssertTrue(masked.hasPrefix("01 0C 17 EC XX"))
        XCTAssertTrue(masked.hasSuffix("XX 17 50 77 17 51 19"))
        XCTAssertFalse(masked.contains("37 30 3A") || masked.contains("69 50 68"), masked)
        XCTAssertEqual(masked.split(separator: " ").count, bytes.count, "same length")
        // Contiguous hex too; short or binary runs are kept.
        XCTAssertEqual(PrivateText.maskTextRuns("0141424344"), "01XXXXXXXX")
        XCTAssertEqual(PrivateText.maskTextRuns("01 17 50 77 17"), "01 17 50 77 17")
        XCTAssertEqual(PrivateText.maskTextRuns("not hex"), "not hex")
    }

    func testSnapshotRepliesAreRedactedInTheTraffic() {
        let lines: [SharePayload.TrafficLine] = [
            .init(ts: "1", dir: "tx", text: "1904031790FF"),
            .init(ts: "2", dir: "rx", text: "663F110605904031790 663F1216C010C17EC37"),
            .init(ts: "3", dir: "tx", text: "19 06 03 17 93 FF"),
            .init(ts: "4", dir: "rx", text: "59 06 03 17 93"),
            .init(ts: "5", dir: "tx", text: "19022D"),
            .init(ts: "6", dir: "rx", text: "59 02 2D"),
        ]
        XCTAssertEqual(PrivateText.redactSnapshots(lines).map(\.text),
                       ["1904031790FF", PrivateText.redactedSnapshot, "19 06 03 17 93 FF", PrivateText.redactedSnapshot,
                        "19022D", "59 02 2D"])
    }

    func testOwnerKeyIsTrimmedAndClearable() {
        let before = ShareSettings.ownerKey
        defer { ShareSettings.ownerKey = before }
        ShareSettings.ownerKey = "  k123 \n"
        XCTAssertEqual(ShareSettings.ownerKey, "k123")
        ShareSettings.ownerKey = "   "
        XCTAssertNil(ShareSettings.ownerKey)
    }
}
