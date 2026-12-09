/// The VAG (VW / Audi / Seat / Škoda / Cupra) module catalogue: the known request/response CAN IDs and a
/// friendly label for each, loaded from the bundled `vag-module-catalog.json`.
///
/// The catalogue is community knowledge, read offline and shipped in the bundle — the request ID and the
/// friendly name are a best-effort hint, not a guarantee. The one authoritative field is read live from the
/// module itself (DID F197), so a module whose friendly name here is wrong still shows what it actually
/// calls itself. Addressing rule, from the spec: `resp = req + 0x6A` in the VAG range (0x700–0x7DF), and
/// `resp = req + 0x08` in the OBD-legal range (0x7E0–0x7E7). See the JSON's own `note` and
/// `automulti.com/docs/manufacturer-diagnostics.md`.
import Foundation

/// One addressable control module. `req`/`resp` are 11-bit CAN IDs as uppercase hex, e.g. "710"/"77A".
struct VAGModule: Decodable, Identifiable, Equatable {
    let req: String
    let resp: String
    /// The VAG "address word" (01 = engine, 03 = ABS/ESP, …). Best-effort; nil when uncertain.
    let vagAddress: String?
    /// English friendly label. The module's own declaration (F197) is authoritative and read live.
    let name: String
    /// Turkish friendly label.
    let nameTR: String
    /// True for the two ISO 15765-4 OBD-legal addresses (7E0/7E1), where `resp = req + 0x08`.
    let obdRange: Bool

    var id: String { req }

    enum CodingKeys: String, CodingKey {
        case req, resp, name
        case vagAddress = "vag_address"
        case nameTR = "name_tr"
        case obdRange = "obd_range"
    }

    init(req: String, resp: String, vagAddress: String?, name: String, nameTR: String, obdRange: Bool) {
        self.req = req
        self.resp = resp
        self.vagAddress = vagAddress
        self.name = name
        self.nameTR = nameTR
        self.obdRange = obdRange
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        req = try c.decode(String.self, forKey: .req).uppercased()
        resp = try c.decode(String.self, forKey: .resp).uppercased()
        vagAddress = try c.decodeIfPresent(String.self, forKey: .vagAddress)
        name = try c.decode(String.self, forKey: .name)
        nameTR = try c.decodeIfPresent(String.self, forKey: .nameTR) ?? name
        obdRange = try c.decodeIfPresent(Bool.self, forKey: .obdRange) ?? false
    }
}

struct VAGCatalog: Decodable, Equatable {
    let family: String
    let modules: [VAGModule]

    enum CodingKeys: String, CodingKey { case family, modules }

    static func decode(_ data: Data) throws -> VAGCatalog {
        try JSONDecoder().decode(VAGCatalog.self, from: data)
    }

    /// The catalogue shipped in the app bundle. An empty catalogue is returned if the resource is missing
    /// or malformed rather than crashing: a scan with no catalogue simply finds nothing, which is harmless,
    /// whereas a crash on first use is not. In a debug build the failure is still made loud with
    /// `assertionFailure`, so a packaging mistake is caught before release.
    static func bundled(_ bundle: Bundle = .main) -> VAGCatalog {
        guard let url = bundle.url(forResource: "vag-module-catalog", withExtension: "json"),
              let data = try? Data(contentsOf: url) else {
            assertionFailure("vag-module-catalog.json is not in the app bundle")
            return VAGCatalog(family: "vag", modules: [])
        }
        do {
            return try decode(data)
        } catch {
            assertionFailure("vag-module-catalog.json did not decode: \(error)")
            return VAGCatalog(family: "vag", modules: [])
        }
    }

    init(family: String, modules: [VAGModule]) {
        self.family = family
        self.modules = modules
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        family = try c.decodeIfPresent(String.self, forKey: .family) ?? "vag"
        modules = try c.decode([VAGModule].self, forKey: .modules)
    }

    /// Every standard 11-bit physical address for a car of any make: request 0x700–0x7F7 (not the 0x7DF
    /// broadcast) answering on `req + 8`, the common ISO 15765 pairing (7E0/7E8 is the OBD case). Each module that
    /// answers names itself via F197; what uses another pairing is not found. Same plan as the desktop engine.
    static func generic() -> [VAGModule] {
        (0x700...0x7F7).filter { $0 != 0x7DF }.map { req in
            VAGModule(
                req: String(format: "%03X", req),
                resp: String(format: "%03X", req + 8),
                vagAddress: nil,
                name: "Address \(String(format: "%03X", req))",
                nameTR: "Adres \(String(format: "%03X", req))",
                obdRange: false)
        }
    }

    /// BMW over D-CAN (the OBD port's CAN, an ELM327 with ATCEA such as a Vgate iCar Pro): request id 6F1 with the
    /// module's address as the first data byte, reply on 600 + address starting with F1. Addresses 0x01–0xEF
    /// without the functional DF — the desktop's ENET/D-CAN set. Shown by address; names are not guessed.
    static func bmwDCAN() -> [VAGModule] {
        (0x01...0xEF).filter { $0 != 0xDF }.map { a in
            VAGModule(
                req: String(format: "6F1:%02X", a),
                resp: String(format: "6%02X:F1", a),
                vagAddress: nil,
                name: "BMW 0x\(String(format: "%02X", a))",
                nameTR: "BMW 0x\(String(format: "%02X", a))",
                obdRange: false)
        }
    }

    /// Every request id in the VAG proprietary band, each paired with its `req + 0x6A` reply. 0x700–0x775, not
    /// the 0x700–0x7DF the spec text names: above 0x775 the reply lands on the OBD band (0x7E0+), and above
    /// 0x795 past the 11-bit limit (0x7FF), so those requests could never be answered. The real A3 8Y capture
    /// swept 0x700–0x775 too; same band as the desktop engine.
    static func sweep() -> [VAGModule] {
        (0x700...0x775).map { req in
            VAGModule(
                req: String(format: "%03X", req),
                resp: String(format: "%03X", req + 0x6A),
                vagAddress: nil,
                name: "Address \(String(format: "%03X", req))",
                nameTR: "Adres \(String(format: "%03X", req))",
                obdRange: false)
        }
    }

    /// The OBD band 7E0–7E7 (engine, gearbox, … answer on req + 8), outside the proprietary band.
    static func obdBand() -> [VAGModule] {
        (0x7E0...0x7E7).map { req in
            VAGModule(
                req: String(format: "%03X", req),
                resp: String(format: "%03X", req + 8),
                vagAddress: nil,
                name: "Address \(String(format: "%03X", req))",
                nameTR: "Adres \(String(format: "%03X", req))",
                obdRange: true)
        }
    }

    /// The VW-group scan: every address, named where the catalogue knows it. The catalogue first, whole, then
    /// every other request id of the OBD band and the proprietary band. It no longer narrows itself to the
    /// gateway's installation list: on a real A3 8Y (2024) that list named 28 ids, only 5 of them answered, and
    /// the cluster, ABS, airbag and infotainment (714/713/715/773) were not in it.
    static func fullPlan(_ catalogue: [VAGModule]) -> [VAGModule] {
        var pairs = Set<String>()
        var out: [VAGModule] = []
        for m in catalogue where pairs.insert(m.req + "/" + m.resp).inserted { out.append(m) }
        var seen = Set(out.map(\.req))
        for m in obdBand() + sweep() where seen.insert(m.req).inserted { out.append(m) }
        return out
    }
}
