/// Signals learned on the desktop's Signal finder ("Front left door": control unit 40, DID, byte, bit), imported as
/// an `automulti.signals` v1 file and read live here. Pure logic, no I/O; the rules are the desktop's
/// `services/did_signals.py`. Finding signals takes tens of thousands of reads and stays on the desktop.
import Foundation

struct LearnedSignal: Codable, Equatable, Identifiable {
    struct Decode: Codable, Equatable {
        enum Kind: String, Codable { case bit, `enum`, number }
        let kind: Kind
        let byteOffset: Int
        var bitMask: UInt8?
        var states: [String: String]?
        var bytes: Int?
        var endian: String?
        var signed: Bool?
        var factor: Double?
        var offset: Double?
        var unit: String?

        enum CodingKeys: String, CodingKey {
            case kind, states, bytes, endian, signed, factor, offset, unit
            case byteOffset = "byte_offset"
            case bitMask = "bit_mask"
        }

        /// The value as text, or nil when the answer is too short for this signal.
        func text(_ data: [UInt8]) -> String? {
            let size = kind == .number ? (bytes ?? 1) : 1
            guard byteOffset >= 0, size > 0, byteOffset + size <= data.count else { return nil }
            guard kind == .number else {
                let v = data[byteOffset] & (bitMask ?? 0xFF)
                return states?[String(v)] ?? String(format: "0x%02X", v)
            }
            var slice = Array(data[byteOffset..<(byteOffset + size)])
            if endian == "little" { slice.reverse() }
            var raw = slice.reduce(Int64(0)) { $0 << 8 | Int64($1) }
            if signed == true, slice[0] & 0x80 != 0 { raw -= Int64(1) << Int64(8 * size) }
            let value = String(format: "%g", Double(raw) * (factor ?? 1) + (offset ?? 0))
            return [value, unit ?? ""].filter { !$0.isEmpty }.joined(separator: " ")
        }
    }

    let name: String
    let category: String
    let ecu: String
    let resp: String
    let did: UInt16
    let decode: Decode
    var series: String?

    var id: String { "\(series ?? "-"):\(ecu):\(did):\(decode.byteOffset):\(decode.bitMask ?? 0):\(decode.kind.rawValue)" }
    var request: [UInt8] { [0x22, UInt8(did >> 8), UInt8(did & 0xFF)] }

    /// CAN ids for this signal. A BMW unit is stored as its 2-digit address and asked over D-CAN.
    var address: (request: String, reply: String) {
        ecu.count == 2 ? ("6F1:\(ecu)", "6\(ecu):F1") : (ecu, resp)
    }

    /// The data of a positive `62 <DID>` answer to this signal's request.
    func data(in responses: [EcuResponse]) -> [UInt8]? {
        for r in responses where r.payload.count >= 3 && r.payload[0] == 0x62
            && r.payload[1] == request[1] && r.payload[2] == request[2] {
            return Array(r.payload.dropFirst(3))
        }
        return nil
    }
}

enum SignalLibrary {
    struct File: Codable {
        let format: String
        let version: Int
        let signals: [LearnedSignal]
    }

    enum Problem: Error { case notALibrary }

    static func decode(_ data: Data) throws -> [LearnedSignal] {
        guard let f = try? JSONDecoder().decode(File.self, from: data),
              f.format == "automulti.signals", f.version == 1, f.signals.count <= 5000,
              f.signals.allSatisfy(isValid) else { throw Problem.notALibrary }
        return f.signals
    }

    static func encode(_ signals: [LearnedSignal]) throws -> Data {
        try JSONEncoder().encode(File(format: "automulti.signals", version: 1, signals: signals))
    }

    /// `new` added to `old`; a signal at the same place is replaced.
    static func merge(_ old: [LearnedSignal], _ new: [LearnedSignal]) -> [LearnedSignal] {
        var byID: [String: LearnedSignal] = [:]
        for s in old + new { byID[s.id] = s }
        return byID.values.sorted { ($0.category, $0.name, $0.id) < ($1.category, $1.name, $1.id) }
    }

    private static func isValid(_ s: LearnedSignal) -> Bool {
        func matches(_ text: String) -> Bool {
            text.range(of: "^([0-9A-F]{2}|[0-7][0-9A-F]{2}|18DA[0-9A-F]{4})$", options: .regularExpression) != nil
        }
        return matches(s.ecu) && matches(s.resp) && !s.name.isEmpty && (0...4094).contains(s.decode.byteOffset)
            && [1, 2, 4].contains(s.decode.bytes ?? 1)
    }

    // MARK: - Storage (one file; signals hold no vehicle data)

    private static var url: URL? {
        try? FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
            .appendingPathComponent("learned-signals.json")
    }

    static func load() -> [LearnedSignal] {
        guard let url, let data = try? Data(contentsOf: url) else { return [] }
        return (try? decode(data)) ?? []
    }

    static func save(_ signals: [LearnedSignal]) throws {
        guard let url else { throw CocoaError(.fileNoSuchFile) }
        try encode(signals).write(to: url, options: .atomic)
    }
}
