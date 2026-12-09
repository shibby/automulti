/// ELM327/STN adapter over any byte stream (Bluetooth LE, Wi-Fi TCP).
///
/// Initialisation uses adapter-local AT commands, which do not reach the vehicle: ATZ, ATE0, ATL0, ATS0,
/// ATH1, ATSP0. The first OBD request (01 00) lets the adapter detect the bus protocol; ATDPN then reports
/// it. Only CAN protocols are accepted; on anything else we disconnect with an explanation rather than
/// guessing.
///
/// Port of opencar/src/adapters/elm327.ts. An `actor` because every command is a request/response pair on one
/// serial line: two overlapping commands would read each other's replies.
import Foundation

actor Elm327Adapter {
    /// Services this app is allowed to send. OBD-II read services only, plus nothing else — a write or an
    /// actuation would need the owner's explicit per-action approval through a logged path, which this
    /// release does not have, so the allowlist is the enforcement.
    /// 0x19 is ISO 14229 ReadDTCInformation: it returns fault memory and changes nothing. 0x22 is ISO 14229
    /// ReadDataByIdentifier, used by the manufacturer (VAG) module scan to read a module's part number,
    /// software, hardware and coding; it is a read and changes nothing. Both are enforced here so even the
    /// module scan cannot put a write service on the wire.
    static let readOnlyServices: Set<UInt8> = [0x01, 0x02, 0x03, 0x06, 0x07, 0x09, 0x0a, 0x19, 0x22]

    private let stream: ByteStream
    private let log: TrafficLog
    private var identity: [String: String] = [:]
    private(set) var headerLen = 3
    private(set) var connected = false
    /// Cheap clones overrun their own buffers if hammered; the desktop allows 10 requests/s.
    private let minInterval: TimeInterval = 0.1
    private var lastRequest = Date.distantPast

    init(stream: ByteStream, log: TrafficLog) {
        self.stream = stream
        self.log = log
        self.identity = ["transport": stream.streamDescription]
    }

    func currentIdentity() -> [String: String] { identity }

    // MARK: - Raw command

    /// One command at a time, start to finish.
    ///
    /// Being an actor is not enough. Swift actors are reentrant: at every `await` inside an actor method
    /// another call may start running. `cmd` awaits between writing the request and reading the reply, so
    /// without this a poll and a fault-code read interleave on one serial line and each reads the other's
    /// answer. That showed up as a vehicle reporting no fault codes while the adapter was plainly sending
    /// one.
    private var commandInFlight = false
    private var waiting: [CheckedContinuation<Void, Never>] = []

    private func acquire() async {
        while commandInFlight {
            await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                waiting.append(c)
            }
        }
        commandInFlight = true
    }

    private func release() {
        commandInFlight = false
        if !waiting.isEmpty { waiting.removeFirst().resume() }
    }

    private func cmd(_ command: String, timeout: TimeInterval = 2.0) async throws -> String {
        await acquire()
        defer { release() }
        return try await cmdRaw(command, timeout: timeout)
    }

    /// Caller already holds the queue. Used by sequences that must stay together, such as pointing the
    /// adapter at one ECU and putting it back afterwards.
    private func cmdRaw(_ command: String, timeout: TimeInterval = 2.0) async throws -> String {
        log.log(.tx, command)
        try await stream.write(Bytes.ascii(command + "\r"))
        let raw = try await stream.readUntil(elmPrompt, timeout: timeout)
        let text = Bytes.asciiString(raw)
        log.log(.rx, text.replacingOccurrences(of: "\r", with: " ").trimmingCharacters(in: .whitespacesAndNewlines))
        return text
    }

    // MARK: - Connect

    func connect() async throws {
        try await openAdapter()
        try await detectVehicle()
    }

    /// Opens the transport and initialises the adapter. Adapter-local AT commands only; nothing reaches the car.
    func openAdapter() async throws {
        do {
            try await stream.open()
            for (k, v) in stream.details { identity[k] = v }
            identity["transport"] = stream.streamDescription
            log.log(.info, "link up: \(stream.streamDescription)")

            var banner: [String]
            do {
                // BT clones: link setup plus reset took 3.7 s on the reference hardware, so ATZ gets a long timeout.
                banner = Elm327.cleanLines(try await cmd("ATZ", timeout: 10.0))
            } catch {
                // The advice is translated; the underlying error stays as the system reported it.
                throw TransportError.failed(
                    String(localized: "ADAPTER_SILENT") + " (\(error.localizedDescription))")
            }
            identity["elm_version"] = banner.first(where: { $0.uppercased().contains("ELM") }) ?? banner.last ?? "unknown"

            for c in ["ATE0", "ATL0", "ATS0", "ATH1", "ATSP0"] {
                let reply = Elm327.cleanLines(try await cmd(c))
                if reply.last == "?" { throw TransportError.failed("the adapter rejected \(c)") }
            }
            let sti = Elm327.cleanLines(try await cmd("STI"))
            if let v = sti.last, v != "?" { identity["stn_version"] = v }
            if let v = Elm327.parseVoltage(try await cmd("ATRV")) {
                identity["voltage_v"] = String(format: "%.1f", v)
            }
        } catch {
            await disconnect()
            throw error
        }
    }

    /// The first OBD request (01 00) lets the adapter detect the bus protocol; only CAN is accepted.
    func detectVehicle() async throws {
        connected = true
        do {
            do {
                _ = try await exchange([0x01, 0x00], search: true)
            } catch let e as ElmError {
                switch e {
                case .noData:
                    throw TransportError.failed(String(localized: "NO_VEHICLE"))
                case .adapter(let m) where m.contains("UNABLE TO CONNECT"):
                    throw TransportError.failed(String(localized: "NO_BUS"))
                case .adapter:
                    throw e
                }
            }
            let num = Elm327.parseProtocolNumber(try await cmd("ATDPN"))
            guard let num, let proto = Elm327.canProtocols[num] else {
                throw TransportError.failed(String(localized: "NOT_CAN"))
            }
            identity["protocol"] = proto.0
            headerLen = proto.1
            log.log(.info, "protocol: \(proto.0)")
        } catch {
            await disconnect()
            throw error
        }
    }

    func disconnect() async {
        connected = false
        await stream.close()
        log.log(.info, "link closed")
    }

    // MARK: - Exchange

    /// Sends one OBD request and returns every ECU's reassembled answer.
    func exchange(_ payload: [UInt8], search: Bool = false) async throws -> [EcuResponse] {
        guard let service = payload.first, Self.readOnlyServices.contains(service) else {
            throw TransportError.failed(
                "service 0x\(Bytes.hx(Int(payload.first ?? 0))) is not a read-only OBD service and will not be sent")
        }
        let wait = minInterval - Date().timeIntervalSince(lastRequest)
        if wait > 0 { try await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000)) }
        lastRequest = Date()

        let text = try await cmd(Bytes.hex(payload), timeout: search ? 10.0 : 3.0)
        return try Elm327.parseCanReply(Elm327.cleanLines(text), headerLen: headerLen)
    }

    // MARK: - Adapter check

    /// Measures the adapter itself: how fast it answers, whether it drops requests, whether a reply
    /// longer than one frame survives, and whether a single ECU can be addressed.
    ///
    /// Read-only throughout. The latency loop asks for the mode 01 support bitmap, which every OBD
    /// vehicle answers and which costs one frame; the multi-frame test asks for the VIN, which does not
    /// fit in one; the targeted test goes through the same path a per-ECU read would.
    func check(samples: Int = 12) async -> AdapterCheck {
        var device: String?
        var claimed: String?
        if let t = try? await cmd("ATI") { device = Elm327.cleanLines(t).first }
        if let t = try? await cmd("ATDP") { claimed = Elm327.cleanLines(t).first }

        var times: [TimeInterval] = []
        var unanswered = 0
        for _ in 0..<samples {
            // The pacing wait happens before the clock starts, so it measures the adapter and not our
            // own politeness towards it.
            let wait = minInterval - Date().timeIntervalSince(lastRequest)
            if wait > 0 { try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000)) }
            lastRequest = Date()
            let started = Date()
            do {
                let text = try await cmd(Bytes.hex([0x01, 0x00]), timeout: 3.0)
                let replies = try Elm327.parseCanReply(Elm327.cleanLines(text), headerLen: headerLen)
                if replies.isEmpty { unanswered += 1 } else { times.append(Date().timeIntervalSince(started)) }
            } catch {
                unanswered += 1
            }
        }

        var multiFrame: AdapterCheck.Outcome
        do {
            let replies = try await exchange([0x09, 0x02])
            let text = replies.first.flatMap { try? OBD.vehicleInfoText($0.payload, infoType: 0x02) }
            if let vin = text, OBD.isPlausibleVin(vin) {
                multiFrame = .worked(String(format: String(localized: "ADAPTER_MF_OK"), vin.count))
            } else if replies.isEmpty {
                multiFrame = .failed(String(localized: "ADAPTER_MF_SILENT"))
            } else if let vin = text, vin.count < 17 {
                // The classic single-frame truncation: the first frame arrived and the rest never did.
                multiFrame = .failed(String(format: String(localized: "ADAPTER_MF_PARTIAL"), vin.count))
            } else {
                // Full length but not a valid VIN, which means the bytes themselves came through wrong.
                multiFrame = .failed(String(localized: "ADAPTER_MF_CORRUPT"))
            }
        } catch {
            multiFrame = .failed(error.localizedDescription)
        }

        var targeted: AdapterCheck.Outcome
        do {
            let replies = try await exchangeTargeted([0x01, 0x00], to: "7E0", from: "7E8", timeout: 4.0)
            targeted = replies.isEmpty
                ? .failed(String(localized: "ADAPTER_TARGETED_SILENT"))
                : .worked(String(localized: "ADAPTER_TARGETED_OK"))
        } catch {
            targeted = .failed(error.localizedDescription)
        }

        return AdapterCheck(
            device: device, claimedProtocol: claimed,
            latency: AdapterCheck.Latency(samples: times, unanswered: unanswered),
            multiFrame: multiFrame, targeted: targeted, at: Date())
    }

    /// Sends one request to a single ECU instead of broadcasting it.
    ///
    /// Three things have to change for a physical request, and the third is easy to miss: the request
    /// header (ATSH), the receive filter (ATCRA), and the flow control header (ATFCSH). A multi-frame
    /// reply needs a flow control frame sent back to the *request* ID; the ELM default derives it as
    /// reply-8, which is right for 7E0/7E8 and wrong elsewhere, and the reply then simply stops after the
    /// first frame.
    ///
    /// The whole sequence holds the command queue, because a poll landing between ATSH and ATAR would be
    /// sent to the targeted ECU — and would leave the adapter filtered to it afterwards.
    func exchangeTargeted(_ payload: [UInt8], to request: String, from reply: String,
                          timeout: TimeInterval = 5.0) async throws -> [EcuResponse] {
        guard let service = payload.first, Self.readOnlyServices.contains(service) else {
            throw TransportError.failed("service 0x\(Bytes.hx(Int(payload.first ?? 0))) will not be sent")
        }
        guard headerLen == 3 else {
            throw TransportError.failed("targeted requests need 11-bit CAN")
        }
        await acquire()
        defer { release() }
        // `defer` cannot await, so the restore is written out on both paths: leaving the adapter
        // filtered to one ECU would break every request after this one.
        do {
            _ = try await cmdRaw("ATSH\(request)")
            _ = try await cmdRaw("ATCRA\(reply)")
            for at in ["ATFCSH\(request)", "ATFCSD300000", "ATFCSM1"] {
                if !(try await cmdRaw(at)).contains("OK") {
                    throw TransportError.failed("the adapter does not support \(at.prefix(6))")
                }
            }
            let text = try await cmdRaw(Bytes.hex(payload), timeout: timeout)
            let responses = try Elm327.parseCanReply(Elm327.cleanLines(text), headerLen: headerLen)
            await restoreBroadcast()
            return responses
        } catch {
            await restoreBroadcast()
            throw error
        }
    }

    /// Restores broadcast addressing. Always called after a targeted request.
    private func restoreBroadcast() async {
        _ = try? await cmdRaw("ATFCSM0")
        _ = try? await cmdRaw("ATSH7DF")
        _ = try? await cmdRaw("ATAR")
    }

    /// Convenience: the first ECU answer, or nil when nobody answered.
    func exchangeFirst(_ payload: [UInt8]) async throws -> EcuResponse? {
        try await exchange(payload).first
    }

    // MARK: - Manufacturer (VAG) module scan

    /// Reads a list of UDS identifiers from one module, read-only, over 11-bit CAN.
    ///
    /// Used by the manufacturer module scan. Every payload must be a permitted read service — the same
    /// `readOnlyServices` allowlist that guards every other path, plus the scan's own `VAGScan.isReadOnly`
    /// as a second gate — so a write service cannot leave here even if a caller asked for one. The whole
    /// exchange holds the command queue, because a poll landing between the header change and a read would
    /// be sent to this module and would leave the adapter filtered to it afterwards.
    ///
    /// Flow control is set per the scan contract: the request header (ATSH), the receive filter (ATCRA),
    /// and a flow-control frame (ATFCSH + ATFCSD 30 00 00 + ATFCSM1) sent back to the *request* ID so a
    /// multi-frame reply is not cut off after its first frame. ATST is lengthened because a quiet module can
    /// be slow to answer and a many-module scan should not give up on it too early; the app always waits
    /// longer than the adapter does (`VAGScan.readDeadline`), so a silent address comes back as the
    /// adapter's NO DATA rather than as an app-side timeout that would end the scan. The returned array is
    /// parallel to `reads`: one reassembled set of ECU responses per request, empty where the module stayed
    /// silent (which is not an error — most addresses hold nothing).
    func scanModule(request: String, reply: String, reads: [[UInt8]],
                    timeout: TimeInterval = 2.0) async throws -> [[EcuResponse]] {
        for payload in reads {
            guard let service = payload.first,
                  VAGScan.isReadOnly(payload), Self.readOnlyServices.contains(service) else {
                throw TransportError.failed(
                    "service 0x\(Bytes.hx(Int(payload.first ?? 0))) is not permitted by the module scan and will not be sent")
            }
        }
        guard headerLen == 3 else {
            throw TransportError.failed("the manufacturer module scan needs 11-bit CAN")
        }
        // "6F1:12" / "612:F1": CAN id plus an extended address byte (ISO 15765-2, BMW D-CAN).
        let txParts = request.split(separator: ":").map(String.init)
        let rxParts = reply.split(separator: ":").map(String.init)
        let txID = txParts[0], rxID = rxParts[0]
        let ext = txParts.count > 1 ? txParts[1] : nil
        let extRx = rxParts.count > 1 ? UInt8(rxParts[1], radix: 16) : nil
        await acquire()
        defer { release() }
        // `defer` cannot await, so the restore is written on both paths: leaving the adapter filtered to
        // one module would break every request after this one.
        do {
            _ = try await cmdRaw("ATSH\(txID)")
            if let ext, !(try await cmdRaw("ATCEA\(ext)")).contains("OK") {
                throw TransportError.failed("the adapter does not support CAN extended addressing (ATCEA), needed for BMW D-CAN")
            }
            _ = try await cmdRaw("ATCRA\(rxID)")
            _ = try await cmdRaw(VAGScan.adapterListenCommand)
            // With extended addressing the flow control frame carries the module's address byte first as well.
            for at in ["ATFCSH\(txID)", "ATFCSD\(ext ?? "")300000", "ATFCSM1"] {
                if !(try await cmdRaw(at)).contains("OK") {
                    throw TransportError.failed("the adapter does not support \(at.prefix(6))")
                }
            }
            var out: [[EcuResponse]] = []
            out.reserveCapacity(reads.count)
            for payload in reads {
                let wait = minInterval - Date().timeIntervalSince(lastRequest)
                if wait > 0 { try await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000)) }
                lastRequest = Date()
                let text: String
                do {
                    text = try await cmdRaw(Bytes.hex(payload), timeout: VAGScan.readDeadline(timeout))
                } catch TransportError.timeout(let m) {
                    // A late answer still ends in a prompt. Collect it before anything else is sent, or every
                    // later command (the broadcast restore, then the live poll) reads the previous one's reply.
                    // No prompt even then: the link is gone, and the scan stops as before.
                    guard let late = try? await stream.readUntil(elmPrompt, timeout: VAGScan.readDeadline(0)) else {
                        throw TransportError.timeout(m)
                    }
                    text = Bytes.asciiString(late)
                    log.log(.rx, "(late) " + text.replacingOccurrences(of: "\r", with: " ")
                        .trimmingCharacters(in: .whitespacesAndNewlines))
                }
                do {
                    out.append(try Elm327.parseCanReply(Elm327.cleanLines(text), headerLen: headerLen, extRx: extRx))
                } catch is ElmError {
                    // NO DATA, or a frame that would not reassemble: the module said nothing usable here.
                    // Not fatal to the scan — a transport failure still throws and ends it.
                    out.append([])
                }
            }
            if ext != nil { _ = try? await cmdRaw("ATCEA") }
            await restoreBroadcast()
            return out
        } catch {
            if ext != nil { _ = try? await cmdRaw("ATCEA") }
            await restoreBroadcast()
            throw error
        }
    }
}
