import Foundation

/// NOT USED BY THE SCAN: on a real A3 8Y (2024) this bitmap listed 28 ids, only 5 of them answered, and the
/// cluster, ABS, airbag and infotainment (714/713/715/773) were not in it. Our reading of the list is wrong for
/// at least that car, so the VW scan asks every address instead (`VAGCatalog.fullPlan`). Kept, with its tests,
/// for the record — as on the desktop.
///
/// The gateway installation list: the gateway (address 19, request 710 / reply 77A) knows which control units
/// the car was built with. DID 2A26 (fallback 04A3) is a bitmap; bit n, LSB first, byte by byte, is a control
/// unit at request id 0x700 + n. Reading it first turns a probe of every catalogue address into exactly the
/// modules that exist.
///
/// Source: K1ngOfPugs/Bitwerk VAGKit `VWAddressing` / `VehicleScanner` (MIT), reimplemented; the same rules
/// and test vector as the desktop's `module_scan`. Confidence "reported" (one source), so a scan that gets no
/// list, or an empty one, falls back to the catalogue, and the full sweep stays available. Read-only: the
/// list is an ordinary `22` read.
enum VAGGateway {
    static let request = "710"
    static let reply = "77A"
    static let listDIDs: [VAGScan.DID] = [.installationList, .installationListFallback]
    /// Listed, but not addressable with the +0x6A rule: 700 is the functional broadcast; 776/777 + 0x6A land
    /// on the engine and gearbox request ids.
    static let unaddressable: Set<Int> = [0x700, 0x776, 0x777]
    /// Engine and gearbox sit in the OBD band and are not in the bitmap; the gateway itself is always read.
    static let alwaysScanned = [0x7E0, 0x7E1, 0x710]

    /// VAG 11-bit addressing: the OBD band 7E0–7E7 answers on +8, the VW band 700–795 on +0x6A.
    static func responseID(_ req: Int) -> Int? {
        switch req {
        case 0x7E0...0x7E7: return req + 8
        case 0x700...0x795: return req + 0x6A
        default: return nil
        }
    }

    static func decode(_ bitmap: [UInt8]) -> [Int] {
        var ids: [Int] = []
        for (index, byte) in bitmap.enumerated() where byte != 0 {
            for bit in 0..<8 where (byte >> UInt8(bit)) & 1 == 1 {
                let id = 0x700 + index * 8 + bit
                if id <= 0x7BF { ids.append(id) }
            }
        }
        return ids
    }

    static func encode(_ ids: [Int], length: Int = 24) -> [UInt8] {
        var out = [UInt8](repeating: 0, count: length)
        for id in ids {
            let n = id - 0x700
            if n >= 0, n < length * 8 { out[n / 8] |= 1 << UInt8(n % 8) }
        }
        return out
    }

    /// Modules to scan for a listed set: engine, gearbox, gateway, then every listed id — named from the
    /// catalogue where it is known, generic otherwise; ids without a reply rule are skipped.
    static func plan(listed: [Int], catalog: [VAGModule]) -> [VAGModule] {
        var known: [Int: VAGModule] = [:]
        for m in catalog { if let r = Int(m.req, radix: 16) { known[r] = m } }
        var seen = Set<Int>()
        var out: [VAGModule] = []
        for id in alwaysScanned + listed where !unaddressable.contains(id) && seen.insert(id).inserted {
            if let m = known[id] { out.append(m); continue }
            guard let resp = responseID(id) else { continue }
            let hex = String(format: "%03X", id)
            out.append(VAGModule(req: hex, resp: String(format: "%03X", resp), vagAddress: nil,
                                 name: "Address \(hex)", nameTR: "Adres \(hex)", obdRange: false))
        }
        return out
    }

    /// The listed ids from the gateway's answers to `22 2A26` and `22 04A3` (in that order); nil when neither
    /// gave a non-empty bitmap.
    static func listed(from answers: [[EcuResponse]]) -> [Int]? {
        for (did, responses) in zip(listDIDs, answers) {
            if case .positive(let bitmap) = VAGScan.classify(responses, did: did) {
                let ids = decode(bitmap)
                if !ids.isEmpty { return ids }
            }
        }
        return nil
    }
}
