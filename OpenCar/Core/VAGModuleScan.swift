/// One module of the manufacturer module scan, read start to finish — pure logic over an `ask` function, so the
/// same code runs against the adapter in the app and against a recorded capture in the tests.
///
/// Read-only: it builds only `22 <DID>` and `19 02` / `19 06` requests, and the adapter checks each one again on
/// the wire (`Elm327Adapter.scanModule`).
import Foundation

enum VAGModuleScan {
    /// Sends `reads` to one module and returns one reassembled answer per read (empty where it stayed silent).
    /// Throws when the link failed (a timeout with no prompt at all, a dropped connection).
    typealias Ask = (_ module: VAGModule, _ reads: [[UInt8]], _ timeout: TimeInterval) async throws -> [[EcuResponse]]

    /// Faults whose stored environment (19 06) is read; more would make one module take minutes.
    static let environmentLimit = 16

    /// Reads one module. Nil when nothing at the address answers `22 F197` (or answers only `7F 22 11`).
    ///
    /// A failure of the probe or of the identity reads is thrown — the caller treats it as a lost link. Once the
    /// identity is read, a failure of the coding or fault reads no longer loses the module: it is kept, with
    /// `readError` saying what failed (a real A3 8Y's BCM at 70E timed out on its fault memory and vanished).
    static func scanOne(_ module: VAGModule, vw: Bool, probeTimeout: TimeInterval,
                        ask: Ask) async throws -> VAGModuleResult? {
        let probe = try await ask(module, [VAGScan.DID.systemName.request], probeTimeout)
        let systemName = VAGScan.classify(probe.first ?? [], did: .systemName)
        guard VAGScan.isPresent(systemName) else { return nil }

        let identity: [VAGScan.DID] = [.partNumber, .software, .hardware, .vin]
        let answers = try await ask(module, identity.map(\.request), 2.0)
        func text(_ did: VAGScan.DID) -> String? {
            guard let i = identity.firstIndex(of: did), i < answers.count else { return nil }
            return VAGScan.text(VAGScan.classify(answers[i], did: did))
        }

        var coding: VAGScan.Coding = .unsupported
        var faults: [UDSFault] = []
        var faultsRead = false
        var notTested = 0
        var environments: [String: FaultEnvironment] = [:]
        var readError: String?
        do {
            if vw {
                let c = try await ask(module, [VAGScan.DID.coding.request], 2.0)
                coding = VAGScan.coding(VAGScan.classify(c.first ?? [], did: .coding))
            }
            // Faults only (mask 2D). A module that refuses that mask is asked with FF, filtered the same way.
            var d = try await ask(module, [VAGScan.dtcRequest], 2.0).first ?? []
            if VAGScan.faultReadRefused(d) {
                d = try await ask(module, [VAGScan.dtcRequestAll], 2.0).first ?? []
            }
            (faultsRead, faults, notTested) = VAGScan.realFaults(d)
            if vw { environments = try await readEnvironments(module, faults, ask: ask) }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            readError = (error as? LocalizedError)?.errorDescription ?? "\(error)"
        }

        let raw = VAGScan.text(systemName)
        let named = VAGScan.named(bySystemName: raw)
        return VAGModuleResult(
            req: module.req, resp: module.resp, vagAddress: module.vagAddress,
            friendlyName: named?.en ?? module.name, friendlyNameTR: named?.tr ?? module.nameTR,
            systemName: raw,
            partNumber: text(.partNumber), software: text(.software), hardware: text(.hardware), vin: text(.vin),
            coding: coding, faults: faults, faultsRead: faultsRead, environments: environments, vw: vw,
            notTested: notTested, readError: readError)
    }

    /// Fault environment (read-only 19 06 per fault): one probe first, so a module that does not offer it costs
    /// one timeout rather than one per fault; the rest in a single exchange. Silence is not an error here.
    private static func readEnvironments(_ module: VAGModule, _ faults: [UDSFault],
                                         ask: Ask) async throws -> [String: FaultEnvironment] {
        let withBytes: [(String, [UInt8])] =
            faults.prefix(environmentLimit).compactMap { f in VAGTools.hexBytes(f.raw).map { (f.raw, $0) } }
        guard let first = withBytes.first,
              let probe = try? await ask(module, [FaultEnvironment.request(dtc: first.1)], 1.5),
              let env = FaultEnvironment.from(probe.first ?? [], dtc: first.1) else { return [:] }
        var out = [first.0: env]
        let rest = Array(withBytes.dropFirst())
        if !rest.isEmpty,
           let more = try? await ask(module, rest.map { FaultEnvironment.request(dtc: $0.1) }, 1.5) {
            for (i, f) in rest.enumerated() where i < more.count {
                if let e = FaultEnvironment.from(more[i], dtc: f.1) { out[f.0] = e }
            }
        }
        return out
    }
}
