/// The manufacturer-specific (VAG) module scan — pure logic, no I/O.
///
/// Standard OBD (J1979) sees one emissions ECU through a fixed PID list. A modern car has twenty-odd control
/// modules — ABS, airbag, cluster, doors, radar — each with its own part number, software version and, above
/// all, its own fault memory. This drives a **read-only** scan of those modules over the manufacturer's UDS
/// (ISO 14229) services, through the same standard OBD port.
///
/// It is read-only by construction. The only services it will ever build are 0x22 (ReadDataByIdentifier) and
/// 0x19 (ReadDTCInformation); both are ISO 14229 *read* services and change nothing. `allowedServices` is the
/// contract, and the adapter enforces the same allowlist on the wire (`Elm327Adapter.readOnlyServices`), so a
/// write service cannot be sent even by mistake. Security access (0x27) and SFD unlock are never attempted:
/// if a module's coding is locked behind SFD it is shown as "locked" and left alone.
///
/// Follows `automulti.com/docs/manufacturer-diagnostics.md`. The decoders here are unit-tested against real
/// captures from an Audi A3 8Y.
import Foundation

enum VAGScan {
    // MARK: - Read-only contract

    /// The only services this scan is permitted to build. 0x22 ReadDataByIdentifier and 0x19
    /// ReadDTCInformation — both reads. No session control (0x10) is sent either: on the vehicles observed
    /// the reads succeed in the default session, so there is nothing to justify changing session state.
    /// Anything outside this set is refused here and, independently, on the wire by the adapter.
    static let allowedServices: Set<UInt8> = [0x22, 0x19]

    /// Whether a request may be sent. A write (0x2E/0x2F/0x31), a reset (0x11), erase (0x14), security
    /// access (0x27) or any other service is not in the set and is refused.
    static func isReadOnly(_ payload: [UInt8]) -> Bool {
        guard let service = payload.first else { return false }
        return allowedServices.contains(service)
    }

    // MARK: - Timing

    /// The adapter's own listening time for a module read: `ATST96` = 0x96 × 4 ms = 0.6 s. Only after it
    /// has passed with no frame does the ELM327 print `NO DATA` and its `>` prompt.
    static let adapterListenCommand = "ATST96"
    static let adapterListen: TimeInterval = 0.6
    /// The request going out and the `NO DATA` coming back over Bluetooth or Wi-Fi.
    static let linkAllowance: TimeInterval = 1.0

    /// How long the app waits for the prompt. It must outlast the adapter's own listening time, or every
    /// silent address ends in an app-side timeout rather than the adapter's `NO DATA`: an empty address
    /// then reads as a lost link, and the scan stops at the first one. That is how a 0.6 s probe against
    /// ATST96 ended the full sweep (and the every-address scan of other makes) at its first empty address.
    static func readDeadline(_ requested: TimeInterval) -> TimeInterval {
        max(requested, adapterListen + linkAllowance)
    }

    // MARK: - Identifiers read per module (each is a `22 <DID>`)

    /// The data identifiers read from every module, in order. F197 (system name) is authoritative: it is the
    /// module's own statement of what it is. The rest may be unsupported or SFD-locked, in which case the
    /// field is shown empty — never invented.
    enum DID: UInt16, CaseIterable {
        case systemName = 0xF197
        case partNumber = 0xF187
        case software = 0xF189
        case hardware = 0xF191
        case vin = 0xF190
        case coding = 0x0600
        /// The gateway's installation list (bitmap of fitted control units), and its older fallback DID.
        case installationList = 0x2A26
        case installationListFallback = 0x04A3

        /// `22 <hi> <lo>`.
        var request: [UInt8] { [0x22, UInt8(rawValue >> 8), UInt8(rawValue & 0xFF)] }
    }

    /// Service 0x19 sub-function 0x02, reportDTCByStatusMask, mask 0x2D — faults only (`UDS.readFaults`).
    static let dtcRequest: [UInt8] = UDS.readFaults
    /// Mask 0xFF, sent only when a module refuses 0x2D (`7F 19 xx`); its answer is filtered to the same bits.
    static let dtcRequestAll: [UInt8] = UDS.readByStatusMask

    // MARK: - Response classification

    /// One module's answer to one `22 <DID>` read, after ISO-TP reassembly.
    enum DIDOutcome: Equatable {
        /// `62 <hi> <lo>` followed by these bytes.
        case positive([UInt8])
        /// `7F 22 <nrc>`.
        case negative(UInt8)
        /// Nothing came back.
        case silent
    }

    /// Classifies the reassembled responses to one `22 <DID>`. A module under load first answers
    /// `7F 22 78` (requestCorrectlyReceived-ResponsePending) and the adapter resends automatically, so both
    /// the pending refusal and the real answer arrive from the same header; the positive one wins. A refusal
    /// other than "response pending" is reported as the negative it is.
    static func classify(_ responses: [EcuResponse], did: DID) -> DIDOutcome {
        let hi = UInt8(did.rawValue >> 8), lo = UInt8(did.rawValue & 0xFF)
        var negative: UInt8?
        for r in responses {
            let p = r.payload
            if p.count >= 3, p[0] == 0x62, p[1] == hi, p[2] == lo {
                return .positive(Array(p.dropFirst(3)))
            }
            if p.count >= 3, p[0] == 0x7F, p[1] == 0x22 {
                let nrc = p[2]
                // Keep the first substantive refusal; ignore "response pending", which is transient.
                if nrc != 0x78, negative == nil { negative = nrc }
            }
        }
        if let nrc = negative { return .negative(nrc) }
        return .silent
    }

    /// Whether a module exists at an address, from its answer to `22 F197`. Per the spec: present if it gave
    /// a positive response, or any negative response other than NRC 0x11 (serviceNotSupported). Silence, and
    /// a bare serviceNotSupported, mean nothing is there to answer the manufacturer UDS DIDs — which is how
    /// the engine behaves on the OBD port, and is not treated as an error.
    static func isPresent(_ systemName: DIDOutcome) -> Bool {
        switch systemName {
        case .positive: return true
        case .negative(let nrc): return nrc != 0x11
        case .silent: return false
        }
    }

    // MARK: - Field decoding

    /// An ASCII identifier field (part number, software, hardware, system name, VIN). Non-printable and
    /// padding bytes are dropped and the result trimmed; an empty field returns nil rather than "".
    static func asciiField(_ bytes: [UInt8]) -> String? {
        var out = ""
        for b in bytes where b >= 0x20 && b < 0x7F { out.append(Character(UnicodeScalar(b))) }
        let trimmed = out.trimmingCharacters(in: .whitespaces)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// The ASCII value of a DID whose outcome is already classified, or nil if it was not a positive answer.
    static func text(_ outcome: DIDOutcome) -> String? {
        guard case .positive(let bytes) = outcome else { return nil }
        return asciiField(bytes)
    }

    /// Long coding (DID 0x0600). Raw bytes when readable; `.locked` when the module answers NRC 0x31, which
    /// on a 2020+ VAG car is the SFD lock; `.unsupported` for any other refusal or silence. The lock is
    /// never challenged — this feature only reads.
    enum Coding: Equatable {
        case bytes(String)
        case locked
        case unsupported

        var localizationKey: String {
            switch self {
            case .bytes: return "VAG_CODING_READ"
            case .locked: return "VAG_CODING_LOCKED"
            case .unsupported: return "VAG_CODING_UNSUPPORTED"
            }
        }
    }

    static func coding(_ outcome: DIDOutcome) -> Coding {
        switch outcome {
        case .positive(let bytes):
            return bytes.isEmpty ? .unsupported : .bytes(Bytes.hex(bytes))
        case .negative(0x31):
            return .locked
        default:
            return .unsupported
        }
    }

    // MARK: - Fault memory (service 0x19)

    /// Decodes a module's `19 02 FF` answer into faults. The ECU may send `7F 19 78` (response pending) then
    /// the real `59 02 …`; both arrive, so the first response that decodes is the answer. `read` is true only
    /// when a positive `59 02` was seen — so an empty fault list means "the module reported none", distinct
    /// from "the module did not offer this service", which leaves `read` false.
    static func faults(_ responses: [EcuResponse]) -> (read: Bool, faults: [UDSFault]) {
        for r in responses {
            if let decoded = try? UDS.faults(r.payload, ecu: r.source) {
                return (true, decoded)
            }
        }
        return (false, [])
    }

    /// The decoded records split into real faults (a status bit of 0x2D set) and the count of records that
    /// only say a test has not run yet. Those are not faults and are shown only as a count.
    static func realFaults(_ responses: [EcuResponse]) -> (read: Bool, faults: [UDSFault], notTested: Int) {
        let all = faults(responses)
        let real = all.faults.filter { $0.status.raw & UDS.faultBits != 0 }
        return (all.read, real, all.faults.count - real.count)
    }

    /// The module refused the fault read (`7F 19 <nrc>`, not "response pending") and answered nothing usable:
    /// then the 0xFF mask is tried.
    static func faultReadRefused(_ responses: [EcuResponse]) -> Bool {
        guard !faults(responses).read else { return false }
        return responses.contains { p in
            p.payload.count >= 3 && p.payload[0] == 0x7F && p.payload[1] == 0x19 && p.payload[2] != 0x78
        }
    }

    // MARK: - Names a module gives itself

    /// Door modules sit on different request ids per platform (a 2024 A3 8Y: 74A = TSG FS, 74B = TSG BFS,
    /// 73E = TSG HFS, 73F = TSG HBFS, where the MQB catalogue names 73E the driver's door). The module's own
    /// F197 name says which door it is, so it wins over the catalogue. TSG = Türsteuergerät; FS / BFS = driver /
    /// front passenger side; H = rear. Same table as the desktop engine.
    static let systemNames: [String: (en: String, tr: String)] = [
        "TSG FS": ("Door, driver", "Kapı, sürücü"),
        "TSG BFS": ("Door, front passenger", "Kapı, ön yolcu"),
        "TSG HFS": ("Door, rear (driver side)", "Kapı, arka (sürücü tarafı)"),
        "TSG HBFS": ("Door, rear (passenger side)", "Kapı, arka (yolcu tarafı)"),
    ]

    static func named(bySystemName name: String?) -> (en: String, tr: String)? {
        guard let name else { return nil }
        return systemNames[name.split(whereSeparator: \.isWhitespace).joined(separator: " ").uppercased()]
    }
}

/// Everything one module reported, decoded. The authoritative identity is `systemName` (DID F197), stated by
/// the module itself; `friendlyName`/`friendlyNameTR` are the catalogue's best-effort labels. A field left
/// nil was not readable — unsupported or SFD-locked — and is shown as such, never guessed.
struct VAGModuleResult: Identifiable, Equatable {
    let req: String
    let resp: String
    let vagAddress: String?
    let friendlyName: String
    let friendlyNameTR: String
    /// DID F197, authoritative.
    let systemName: String?
    /// DID F187.
    let partNumber: String?
    /// DID F189.
    let software: String?
    /// DID F191.
    let hardware: String?
    /// DID F190. Shown as read: this app shows the owner their own car, and does not mask the local display.
    let vin: String?
    let coding: VAGScan.Coding
    let faults: [UDSFault]
    /// True when service 0x19 returned a positive answer, so an empty `faults` means "none reported".
    let faultsRead: Bool
    /// What the module stored with each fault (19 06), keyed by the fault's raw DTC bytes.
    var environments: [String: FaultEnvironment] = [:]
    /// Read as a VW-group unit (coding 0600, named bits, fault environment). False on another make's generic scan.
    var vw: Bool = true
    /// Records the module listed with no fault bit set: tests that have not run yet. Not faults; a count only.
    var notTested: Int = 0
    /// Set when the identity was read but a later read (coding, fault memory) failed: the module is kept and
    /// this says what went wrong, instead of the module vanishing from the result.
    var readError: String? = nil

    var id: String { req }

    /// Faults that are failing now, ordered first in the UI.
    var activeFaults: Int { faults.filter { $0.status.isActive }.count }
}
