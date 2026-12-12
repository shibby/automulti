import Foundation
import XCTest
@testable import OpenCar

/// The `automulti.signals` file of the desktop's Signal finder, and the I-level the car names its series with.
final class LearnedSignalsTests: XCTestCase {
    private let file = """
    {"format":"automulti.signals","version":1,"signals":[
     {"name":"Door","category":"body.door","series":"S18A","chassis":"G20","ecu_variant":"BDC_BODY3","sw_hint":null,
      "ecu":"40","resp":"40","did":53264,"notes":null,"decode":{"kind":"bit","byte_offset":1,"bit_mask":4,
      "states":{"0":"Closed","4":"Open"},"bytes":1,"endian":"big","signed":false,"factor":1.0,"offset":0.0,"unit":""}},
     {"name":"Temp","category":"climate","ecu":"714","resp":"77E","did":4660,
      "decode":{"kind":"number","byte_offset":1,"bytes":2,"signed":true,"factor":0.1,"offset":-40,"unit":"°C"}}]}
    """

    func testImportAndDecode() throws {
        let s = try SignalLibrary.decode(Data(file.utf8))
        XCTAssertEqual(s[0].address.request, "6F1:40")
        XCTAssertEqual(s[0].address.reply, "640:F1")
        XCTAssertEqual(s[0].request, [0x22, 0xD0, 0x10])
        let answer = EcuResponse(source: "640", payload: [0x62, 0xD0, 0x10, 0x99, 0xFD])
        XCTAssertEqual(s[0].data(in: [answer]).flatMap(s[0].decode.text), "Open")
        XCTAssertEqual(s[0].decode.text([0x99, 0xF9]), "Closed")
        XCTAssertNil(s[0].decode.text([0x99]))
        XCTAssertNil(s[1].data(in: [answer]))
        XCTAssertEqual(s[1].address.request, "714")
        XCTAssertEqual(s[1].decode.text([0, 0xFF, 0xF6]), "-41 °C")
        XCTAssertEqual(SignalLibrary.merge(s, s).count, 2)
        XCTAssertEqual(try SignalLibrary.decode(SignalLibrary.encode(s)), s)
        XCTAssertThrowsError(try SignalLibrary.decode(Data("{}".utf8)))
    }

    func testSeriesFromILevels() {
        let known: Set<String> = ["S18A", "F020"]
        let s18a = Array("S18A".utf8) + [20, 11, 2, 18]
        XCTAssertEqual(BMWCatalog.series(fromILevels: s18a + s18a + [UInt8](repeating: 0, count: 8), known: known), "S18A")
        XCTAssertNil(BMWCatalog.series(fromILevels: s18a + Array("F020".utf8) + [0, 0, 0, 0], known: known))
        XCTAssertNil(BMWCatalog.series(fromILevels: [UInt8](repeating: 0xFF, count: 24), known: known))
    }
}
