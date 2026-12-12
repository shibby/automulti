/// BMW ECU catalogue: which BMW ECU variants sit at a diagnostic address, per main series, loaded from the bundled
/// `bmw-ecu-catalog.json` (built from BMW PSdZData by the desktop's `engine/scripts/extract_bmw_ecus.py`; addressing
/// facts only: address, BMW variant name, codable). Same data and rules as the desktop's `services/bmw_catalog.py`.
///
/// One address can hold several variants (0x10 on S18A: BDC_GW, BDC_GW2, BDC_GW3, …): the generations of that unit
/// across the series. The car does not say which one it has (BMW units answer F197 with 7F 22 31), so the scan shows
/// them as candidates. The series is read from the car (`22 10 0B`, I-level); when it does not give it, it comes from
/// the chassis code the user types (G20 -> S18A). BMW keeps addresses stable across generations, so the answering
/// addresses cannot pick it.
import Foundation

struct BMWVariant: Decodable, Equatable {
    let name: String
    let longName: String?
    let codable: Bool

    enum CodingKeys: String, CodingKey {
        case name, codable
        case longName = "long_name"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        name = try c.decode(String.self, forKey: .name)
        longName = try c.decodeIfPresent(String.self, forKey: .longName)
        codable = try c.decodeIfPresent(Bool.self, forKey: .codable) ?? false
    }
}

struct BMWCatalog: Decodable {
    /// UserDefaults key of the chassis code the user typed on the Module scan screen (e.g. "G20").
    static let chassisKey = "bmwChassis"

    /// UserDefaults key of the series the car itself gave in the last BMW scan ("S18A"); cleared when a scan starts.
    static let readSeriesKey = "bmwSeriesRead"

    /// `22 10 0B` "I-Stufe" to the gateway (BMW ODX `VCM_UDS`): 24 bytes, three 8-byte records that each start with
    /// the main series in ASCII. The meaning of a record's other bytes is not in the ODX, so they are not shown.
    static let iLevelRequest: [UInt8] = [0x22, 0x10, 0x0B]
    static let gatewayAddresses: [UInt8] = [0x10, 0x40]

    /// The series all filled records agree on; nil for an unknown layout.
    static func series(fromILevels data: [UInt8], known: Set<String>) -> String? {
        var found: Set<String> = []
        for start in stride(from: 0, through: data.count - 8, by: 8) {
            if let name = String(bytes: data[start..<(start + 4)], encoding: .ascii), known.contains(name) {
                found.insert(name)
            }
        }
        return found.count == 1 ? found.first : nil
    }

    /// The series in use: what the car said, else what the typed chassis code selects.
    static var currentSeries: String? {
        let d = UserDefaults.standard
        return d.string(forKey: readSeriesKey) ?? bundled?.series(forChassis: d.string(forKey: chassisKey))
    }

    struct Series: Decodable {
        let istep: String
        /// Hex address ("40") -> variants at that address.
        let ecus: [String: [BMWVariant]]
    }

    let source: String
    let chassisToSeries: [String: String]
    let series: [String: Series]

    enum CodingKeys: String, CodingKey {
        case source, series
        case chassisToSeries = "chassis_to_series"
    }

    static func decode(_ data: Data) throws -> BMWCatalog {
        try JSONDecoder().decode(BMWCatalog.self, from: data)
    }

    /// The catalogue in the app bundle, decoded once; nil (and loud in debug) when missing or malformed.
    static let bundled: BMWCatalog? = {
        guard let url = Bundle.main.url(forResource: "bmw-ecu-catalog", withExtension: "json"),
              let data = try? Data(contentsOf: url) else {
            assertionFailure("bmw-ecu-catalog.json is not in the app bundle")
            return nil
        }
        do { return try decode(data) } catch {
            assertionFailure("bmw-ecu-catalog.json did not decode: \(error)")
            return nil
        }
    }()

    /// "G20", "G020", "g20 LCI" or "F30 320d" -> the main series; nil when no token in the text is known.
    func series(forChassis text: String?) -> String? {
        guard let text, !text.isEmpty else { return nil }
        let regex = try! NSRegularExpression(pattern: #"\b([A-Z]{1,2})(\d{2,3})\b"#)
        let s = text.uppercased()
        for m in regex.matches(in: s, range: NSRange(s.startIndex..., in: s)) {
            guard let pr = Range(m.range(at: 1), in: s), let nr = Range(m.range(at: 2), in: s),
                  let num = Int(s[nr]) else { continue }
            let prefix = String(s[pr])
            let code = prefix.count == 1 ? prefix + String(format: "%03d", num) : prefix + String(format: "%02d", num)
            if let series = chassisToSeries[code] { return series }
        }
        return nil
    }

    func candidates(series: String, address: Int) -> [BMWVariant] {
        self.series[series]?.ecus[String(format: "%02X", address)] ?? []
    }

    /// The label for one address: "BDC_BODY3 · Body Domain Controller…" when the catalogue has exactly one variant,
    /// "BDC_GW / BDC_GW3 / …" for several, nil when it has none (the caller keeps the plain address).
    func label(series: String, address: Int) -> String? {
        let c = candidates(series: series, address: address)
        if c.count == 1, let only = c.first {
            return only.longName.map { "\(only.name) · \($0)" } ?? only.name
        }
        return c.isEmpty ? nil : c.map(\.name).joined(separator: " / ")
    }
}
