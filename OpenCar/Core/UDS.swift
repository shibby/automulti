/// ISO 14229-1 service 0x19, ReadDTCInformation — fault codes from any ECU that speaks UDS.
///
/// Mode 03 only reaches emissions-related ECUs and only returns codes that are confirmed. This service is
/// the general one: it returns every stored code with a status byte that says whether the fault is failing
/// right now or merely remembered. That distinction — active or archived — is what Mode 03 cannot express.
///
/// This is a read. ISO 14229 defines 0x19 as a diagnostic *read* service: it returns the ECU's fault memory
/// and changes nothing. No session is opened and no identifier is swept: the ECUs asked are the ones that
/// already answered the standard functional request, plus the physical address range ISO 15765-4 itself
/// assigns to OBD (0x7E0-0x7E7). Nothing here is guessed.
import Foundation

/// ISO 14229-1 Annex D, DTC status bits. One byte, eight independent facts about one code.
struct DTCStatus: Equatable {
    let raw: UInt8

    /// The test failed the last time it ran. This is what "active" means.
    var testFailed: Bool { raw & 0x01 != 0 }
    var testFailedThisCycle: Bool { raw & 0x02 != 0 }
    var pending: Bool { raw & 0x04 != 0 }
    /// The ECU has committed the fault to memory. Still set long after the fault stops happening.
    var confirmed: Bool { raw & 0x08 != 0 }
    var testNotCompletedSinceClear: Bool { raw & 0x10 != 0 }
    var testFailedSinceClear: Bool { raw & 0x20 != 0 }
    var testNotCompletedThisCycle: Bool { raw & 0x40 != 0 }
    /// The ECU is asking for a warning lamp.
    var warningIndicator: Bool { raw & 0x80 != 0 }

    /// Present now, or remembered from before. The single question an owner actually asks.
    var isActive: Bool { testFailed || testFailedThisCycle }

    /// The key is looked up in the strings file.
    var summaryKey: String {
        if isActive { return "DTC_ACTIVE" }
        if confirmed { return "DTC_ARCHIVED" }
        if pending { return "DTC_PENDING" }
        return "DTC_RECORDED"
    }

    /// Every bit that is set, named. Shown under the code so the summary above can be checked.
    var setBits: [String] {
        var out: [String] = []
        if testFailed { out.append("testFailed") }
        if testFailedThisCycle { out.append("testFailedThisOperationCycle") }
        if pending { out.append("pendingDTC") }
        if confirmed { out.append("confirmedDTC") }
        if testNotCompletedSinceClear { out.append("testNotCompletedSinceLastClear") }
        if testFailedSinceClear { out.append("testFailedSinceLastClear") }
        if testNotCompletedThisCycle { out.append("testNotCompletedThisOperationCycle") }
        if warningIndicator { out.append("warningIndicatorRequested") }
        return out
    }
}

struct UDSFault: Identifiable, Equatable {
    /// e.g. "P0171-1C" — the J2012 code plus the failure type byte UDS adds.
    let code: String
    /// The three DTC bytes as the ECU sent them.
    let raw: String
    let status: DTCStatus
    let ecu: String

    var id: String { "\(ecu)-\(code)" }

    /// SAE J2012 groups codes by their first digits. Naming the area is honest where naming the fault is
    /// not: the text for a specific code is manufacturer data this app does not have a licence for.
    var area: String {
        guard let letter = code.first, let second = code.dropFirst().first else { return "UNKNOWN_AREA" }
        switch (letter, second) {
        case ("P", "0"), ("P", "2"): return powertrainArea
        case ("P", _): return "AREA_P_MANUFACTURER"
        case ("B", "0"): return "AREA_BODY"
        case ("B", _): return "AREA_BODY_MANUFACTURER"
        case ("C", "0"): return "AREA_CHASSIS"
        case ("C", _): return "AREA_CHASSIS_MANUFACTURER"
        case ("U", "0"): return "AREA_NETWORK"
        case ("U", _): return "AREA_NETWORK_MANUFACTURER"
        default: return "UNKNOWN_AREA"
        }
    }

    /// J2012 assigns the third character of a P0/P2 code to a subsystem.
    private var powertrainArea: String {
        let chars = Array(code)
        guard chars.count > 2 else { return "UNKNOWN_AREA" }
        switch chars[2] {
        case "0", "1", "2": return "AREA_FUEL_AIR"
        case "3": return "AREA_IGNITION"
        case "4": return "AREA_EMISSION"
        case "5": return "AREA_SPEED_IDLE"
        case "6": return "AREA_COMPUTER"
        case "7", "8", "9": return "AREA_TRANSMISSION"
        case "A", "B", "C": return "AREA_HYBRID"
        default: return "UNKNOWN_AREA"
        }
    }
}

enum UDS {
    /// Service 0x19 sub-function 0x02, reportDTCByStatusMask. 0xFF asks for every code whatever its state,
    /// which is what "archived or active" needs.
    static let readByStatusMask: [UInt8] = [0x19, 0x02, 0xFF]

    /// The status bits that make a record a fault: testFailed, pendingDTC, confirmedDTC,
    /// testFailedSinceLastClear. A record with none of them only says a test has not run yet (0x10/0x40/0x50).
    static let faultBits: UInt8 = 0x2D

    /// reportDTCByStatusMask asking only for faults. With 0xFF a module also lists every test that has not
    /// run: a real A3 8Y's gateway returned 115 such records and its infotainment 529, nearly all status 0x50,
    /// against 13 real faults in the whole car.
    static let readFaults: [UInt8] = [0x19, 0x02, faultBits]

    /// Decodes a positive response: `59 02 <availability mask> [3 DTC bytes + 1 status byte]…`
    static func faults(_ payload: [UInt8], ecu: String) throws -> [UDSFault] {
        guard payload.count >= 3 else { throw ObdError.unexpected("UDS reply too short") }
        if payload.count >= 3, payload[0] == 0x7f, payload[1] == 0x19 {
            throw ObdError.negative(service: 0x19, nrc: payload[2])
        }
        guard payload[0] == 0x59, payload[1] == 0x02 else {
            throw ObdError.unexpected(
                "unexpected reply \(Bytes.hex(payload).lowercased()) to service 0x19")
        }
        var out: [UDSFault] = []
        var i = 3  // skip 59 02 and the availability mask
        while i + 3 < payload.count + 1 && i + 4 <= payload.count {
            let hi = payload[i], mid = payload[i + 1], lo = payload[i + 2], status = payload[i + 3]
            i += 4
            if hi == 0 && mid == 0 && lo == 0 { continue }  // padding
            let code = OBD.j2012Code(hi, mid) + "-" + String(format: "%02X", lo)
            out.append(UDSFault(
                code: code,
                raw: Bytes.hex([hi, mid, lo]),
                status: DTCStatus(raw: status),
                ecu: ecu))
        }
        return out
    }

    /// The physical request addresses ISO 15765-4 assigns to OBD on 11-bit CAN. Not a guess: the standard
    /// names this range, and an ECU's reply comes back eight higher.
    static let standardRequestAddresses: [String] =
        (0..<8).map { String(format: "%03X", 0x7E0 + $0) }

    /// The address to send to, for an ECU whose reply arrived from `responseHeader`.
    static func requestAddress(forReply responseHeader: String) -> String? {
        guard let v = Int(responseHeader, radix: 16), (0x7E8...0x7EF).contains(v) else { return nil }
        return String(format: "%03X", v - 8)
    }
}
