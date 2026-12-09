/// Drives one connection: connect, find out what the vehicle actually reports, then poll it.
///
/// What this app shows is what the vehicle answered. Nothing is inferred, nothing is filled in from a model
/// database: a signal appears only after the ECU's own support bitmap says it exists, and a value appears
/// only after the ECU sent it.
import Foundation

struct Reading: Identifiable {
    let key: String
    let name: String
    let value: Double
    let unit: String
    let ecu: String
    let at: Date
    var id: String { key }

    /// Never pad a value with precision it does not have.
    ///
    /// The old rule guessed the number of decimals from the unit, so coolant temperature — which PID 05
    /// reports in whole degrees, as `A - 40` — came back as "99.00 °C". Two decimal places on a sensor
    /// with one-degree resolution is the app inventing certainty the vehicle never claimed, which is the
    /// one thing it is not allowed to do. So: a value that decoded to a whole number is printed as one,
    /// and anything else keeps its decimals with the trailing zeros stripped. Small values keep a third
    /// decimal, because an oxygen-sensor current of a few thousandths of a milliamp is a real reading and
    /// rounding it to "0" would report a dead sensor.
    var display: String {
        if abs(value - value.rounded()) < 0.0005 { return String(format: "%.0f", value) }
        var s = String(format: abs(value) < 1 ? "%.3f" : "%.2f", value)
        while s.hasSuffix("0") { s.removeLast() }
        if s.hasSuffix(".") { s.removeLast() }
        return s
    }
}

struct ShakeMark: Identifiable {
    let id = UUID()
    let at: Date
    let elapsed: TimeInterval
    /// What the engine was doing at that instant, as reported.
    let snapshot: [String: String]
}

@MainActor
final class VehicleSession: ObservableObject {
    enum Phase: Equatable {
        case idle
        case connecting(String)
        case live
        case failed(String)
    }

    @Published var phase: Phase = .idle
    @Published var readings: [Reading] = []
    @Published var identity: [String: String] = [:]
    @Published var supportedPids: Set<UInt8> = []
    @Published var supportedMids: Set<UInt8> = []
    @Published var vin: String?
    @Published var vinNote: String?
    @Published var ecuNames: [String: String] = [:]
    /// What the vehicle said about itself, decoded from standard identifiers only.
    @Published var vehicleFacts = VehicleIdentity()
    /// Emissions self-test status since codes were last cleared (mode 01 PID 01).
    @Published var readiness: MonitorStatus?
    /// The same, for the current drive cycle only (mode 01 PID 41). Not every vehicle answers it.
    @Published var readinessThisCycle: MonitorStatus?
    @Published var readingReadiness = false
    /// What the adapter between the phone and the car can actually do.
    @Published var adapterCheck: AdapterCheck?
    @Published var checkingAdapter = false
    /// Set while the adapter check runs. The poll would otherwise sit in front of every timed request
    /// and the measurement would be of our own queue rather than of the adapter.
    private var pollPaused = false
    /// Silence is not zero. A vehicle that answers "no codes" and a vehicle that does not answer at all
    /// are different facts, and showing both as "none reported" hides the one that matters when a scanner
    /// elsewhere is finding codes.
    enum DTCOutcome: Equatable {
        /// The ECU answered. The list may be empty, which is a real answer.
        case answered([String])
        /// The request went out and nothing came back.
        case noAnswer
        case failed(String)
    }

    @Published var dtcResults: [String: DTCOutcome] = [:]
    @Published var dtcError: String?
    @Published var readingDtcs = false
    /// Fault codes read with ISO 14229 service 0x19, which says whether each one is failing now.
    @Published var udsFaults: [UDSFault] = []
    @Published var udsNote: String?
    /// The manufacturer (VAG) module scan: a read-only pass over the control modules at their own CAN
    /// addresses, reading each one's declared identity, part/software/hardware numbers, coding and fault
    /// memory. Results stream in as each module completes, because the scan is slow.
    @Published var vagModules: [VAGModuleResult] = []
    @Published var vagScanning = false
    @Published var vagProgress: (done: Int, total: Int)?
    @Published var vagNote: String?
    /// Whether a module scan was started in this session at all. Stays true once set, so a scan that found
    /// nothing or was cancelled still marks the session as having been scanned — which is what decides
    /// whether the shared payload carries a (possibly empty) `modules` array.
    private var vagScanRan = false
    private var vagScanTask: Task<Void, Never>?
    private let vagCatalog = VAGCatalog.bundled()
    /// Reply headers that answered anything during discovery.
    private var respondingECUs: Set<String> = []
    @Published var marks: [ShakeMark] = []
    /// Whether this session shows the "share this session" tick box. Decided once, when it goes live, so
    /// the box does not vanish mid-session because it was the fifth time it was shown.
    @Published var shareOffered = false

    let log = TrafficLog()
    let store = SessionStore()
    /// The vehicle this connection belongs to, recognised from what it reported.
    @Published var vehicle: VehicleRecord?

    private var adapter: Elm327Adapter?
    private var loop: Task<Void, Never>?
    private var startedAt = Date()
    private var lastPoll: [String: Date] = [:]
    private var values: [String: Reading] = [:]

    var isLive: Bool { phase == .live }

    // MARK: - Connect

    func connect(ble device: BLEDevice) {
        start(stream: BLEStream(deviceID: device.id, label: device.name), what: device.name)
    }

    func connect(host: String, port: UInt16) {
        start(stream: TCPStream(host: host, port: port), what: "\(host):\(port)")
    }

    private func start(stream: ByteStream, what: String) {
        guard phase == .idle || isFailed else { return }
        log.clear()
        values = [:]
        readings = []
        lastPoll = [:]
        marks = []
        shareOffered = false
        dtcResults = [:]
        dtcError = nil
        vin = nil
        vinNote = nil
        ecuNames = [:]
        udsFaults = []
        udsNote = nil
        vagScanTask?.cancel()
        vagScanTask = nil
        vagModules = []
        vagScanning = false
        vagProgress = nil
        vagNote = nil
        vagScanRan = false
        respondingECUs = []
        vehicleFacts = VehicleIdentity()
        // Both of these describe the thing just unplugged, and a result from the last adapter shown
        // beside a different one is worse than no result at all.
        readiness = nil
        readinessThisCycle = nil
        adapterCheck = nil
        vehicle = nil
        supportedPids = []
        supportedMids = []
        startedAt = Date()
        phase = .connecting(what)

        let a = Elm327Adapter(stream: stream, log: log)
        adapter = a
        loop = Task { await self.run(a) }
    }

    private var isFailed: Bool {
        if case .failed = phase { return true }
        return false
    }

    /// iOS has put the app to sleep: close the session rather than let it rot.
    ///
    /// A suspended app keeps neither its socket nor its run loop. Left alone, the session's row never
    /// gets an end time — which is why a recording that was cut this way showed no length in the reports
    /// list — and the adapter is still holding a half-open connection it will not answer on, so the only
    /// way back was to unplug it. Closing properly writes the end time and hangs up on the adapter, so
    /// reconnecting is one tap and nothing has to be pulled out of the socket.
    func suspend() {
        guard isLive || isConnecting else { return }
        log.record(.error, String(localized: "SUSPENDED_NOTE"))
        disconnect()
        phase = .failed(String(localized: "SUSPENDED_NOTE"))
    }

    var isConnecting: Bool {
        if case .connecting = phase { return true }
        return false
    }

    func disconnect() {
        finishSession()
        loop?.cancel()
        loop = nil
        let a = adapter
        adapter = nil
        phase = .idle
        Task { await a?.disconnect() }
    }

    /// Closes the stored session and, if the person shares sessions, hands over what only memory holds.
    ///
    /// Taken here and nowhere later: the traffic log and the marks are cleared by the next connection,
    /// and the traffic is the most useful part of a shared session. Safe to call twice; the second call
    /// finds no open session and does nothing.
    private func finishSession() {
        guard let id = store.sessionID else { return }
        store.end()
        DataSharing.shared.sessionEnded(ShareCapture(
            sessionID: id,
            lines: log.lines.map { ShareCapture.Line(at: $0.at, dir: $0.direction.rawValue, text: $0.text) },
            marks: marks.map(\.at),
            identity: identity,
            vin: vin,
            calibrationID: vehicleFacts.calibrationID,
            calibrationVerification: vehicleFacts.calibrationVerification,
            respondingECUs: respondingECUs.sorted(),
            supportedPids: supportedPids,
            supportedMids: supportedMids,
            modules: vagModules,
            moduleScanRan: vagScanRan))
    }

    // MARK: - Run

    private func run(_ a: Elm327Adapter) async {
        do {
            phase = .connecting(String(localized: "PHASE_WAKING"))
            try await a.openAdapter()
            identity = await a.currentIdentity()
            phase = .connecting(String(localized: "PHASE_LOOKING"))
            try await a.detectVehicle()
            identity = await a.currentIdentity()

            phase = .connecting(String(localized: "PHASE_ASKING"))
            await discover(a)
            registerVehicle()
            phase = .live
            await poll(a)
            // The poll gives up when the link is gone. It used to leave the session open, so a recording
            // cut off this way had no end time; it ends here like any other.
            if !Task.isCancelled { finishSession() }
        } catch {
            if Task.isCancelled { return }
            let message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            log.record(.error, message)
            finishSession()
            phase = .failed(message)
            await a.disconnect()
            adapter = nil
        }
    }

    /// Reads the Mode 01 and Mode 06 support bitmaps, the VIN and the ECU names — i.e. asks the car what it has.
    private func discover(_ a: Elm327Adapter) async {
        for base in [UInt8(0x00), 0x20, 0x40, 0x60, 0x80, 0xa0] {
            guard let responses = try? await a.exchange([0x01, base]), let r = responses.first else { break }
            for resp in responses { respondingECUs.insert(resp.source) }
            guard let data = try? OBD.pidData(r.payload, pid: base),
                  let pids = try? OBD.supportedPids(data, base: base)
            else { break }
            supportedPids.formUnion(pids)
            // Bit 32 of each bitmap announces the next one; stop when it is not set.
            if !pids.contains(base &+ 0x20) { break }
        }
        log.record(.info, "the vehicle reports \(supportedPids.count) Mode 01 PIDs")

        for base in [UInt8(0x00), 0x20] {
            guard let r = try? await a.exchangeFirst([0x06, base]),
                  let mids = try? OBD.monitorBitmap(r.payload, base: base)
            else { break }
            supportedMids.formUnion(mids)
            if !mids.contains(base &+ 0x20) { break }
        }
        if !supportedMids.isEmpty {
            log.record(.info, "Mode 06 monitors: \(supportedMids.count)")
        }

        // VIN. Shown only when it has the ISO 3779 shape; a wrong VIN is worse than none.
        if let r = try? await a.exchangeFirst([0x09, 0x02]), let text = try? OBD.vehicleInfoText(r.payload, infoType: 0x02) {
            if OBD.isPlausibleVin(text) {
                vin = text
            } else if !text.isEmpty {
                vinNote = "the vehicle answered the VIN request with \(text.count) characters that are not a VIN shape"
            }
        } else {
            vinNote = "this vehicle did not answer the VIN request (Mode 09 02)"
        }

        if let responses = try? await a.exchange([0x09, 0x0a]) {
            for r in responses {
                if let name = try? OBD.vehicleInfoText(r.payload, infoType: 0x0a), !name.isEmpty {
                    ecuNames[r.source] = name
                }
            }
        }

        await readIdentity(a)
    }

    /// Asks the vehicle what it is, using only identifiers SAE J1979 defines. Nothing is inferred from a
    /// model database and nothing is asked of the user: a PID is requested only after the vehicle's own
    /// support bitmap said it answers that PID.
    private func readIdentity(_ a: Elm327Adapter) async {
        var id = VehicleIdentity()
        id.vin = vin
        if let v = vin { id.vinFacts = VehicleID.vinFacts(v) }

        if supportedPids.contains(0x51),
           let r = try? await a.exchangeFirst([0x01, 0x51]),
           let data = try? OBD.pidData(r.payload, pid: 0x51) {
            id.fuelType = VehicleID.fuelType(data)
        }

        if supportedPids.contains(0x1c),
           let r = try? await a.exchangeFirst([0x01, 0x1c]),
           let data = try? OBD.pidData(r.payload, pid: 0x1c) {
            id.obdStandard = VehicleID.obdStandard(data)
        }

        await readMonitorStatus(a)

        // Two layouts exist and a vehicle reports one of them: 0x13 for two banks, 0x1D for four.
        if supportedPids.contains(0x13),
           let r = try? await a.exchangeFirst([0x01, 0x13]),
           let data = try? OBD.pidData(r.payload, pid: 0x13) {
            id.oxygenSensors = VehicleID.oxygenSensorsTwoBanks(data)
        } else if supportedPids.contains(0x1d),
                  let r = try? await a.exchangeFirst([0x01, 0x1d]),
                  let data = try? OBD.pidData(r.payload, pid: 0x1d) {
            id.oxygenSensors = VehicleID.oxygenSensorsFourBanks(data)
        }

        if let r = try? await a.exchangeFirst([0x09, 0x04]),
           let text = try? OBD.vehicleInfoText(r.payload, infoType: 0x04), !text.isEmpty {
            id.calibrationID = text
        }
        if let r = try? await a.exchangeFirst([0x09, 0x06]),
           let text = try? OBD.vehicleInfoText(r.payload, infoType: 0x06), !text.isEmpty {
            id.calibrationVerification = text
        }

        vehicleFacts = id
        log.record(.info, "vehicle identity: \(id.fuelType?.label ?? "fuel type not reported"), \(id.obdStandard ?? "standard not reported")")
    }

    /// Recognises the car from what it just told us and opens a session against it. A failure here must
    /// never stop the diagnosis: the readings are the point, storing them is a convenience.
    private func registerVehicle() {
        do {
            try Database.shared.open()
            let (record, isNew) = try Garage.recognise(
                vin: vin, facts: vehicleFacts, ecus: Array(ecuNames.keys).sorted(), pids: supportedPids)
            vehicle = record
            log.record(.info, isNew ? "new vehicle recorded: \(record.title)" : "known vehicle: \(record.title)")
            try store.begin(
                vehicleID: record.id, dataSource: "vehicle",
                transport: identity["transport"], proto: identity["protocol"], identity: identity)
            store.recordECUs(ecuNames.map { ($0.key, $0.value, [], []) })
            shareOffered = DataSharing.shared.offerForNewSession()
        } catch {
            log.record(.error, "could not record this vehicle: \(error.localizedDescription)")
        }
    }

    /// Round-robin poll, each signal at its own interval, only what the vehicle said it supports.
    ///
    /// Signals are grouped by the request that produces them. Several of the later PIDs carry more than
    /// one field — boost commanded and actual, both particulate filter temperatures, the two mass-flow
    /// sensors — and asking the same PID once per field would multiply the traffic on a link that is
    /// already the slow part. One request, every field that reads from it decoded off the same answer.
    private func poll(_ a: Elm327Adapter) async {
        let plan = Signals.pollable.filter { s in
            if let pid = s.pid { return supportedPids.contains(pid) }
            if let mid = s.mid { return supportedMids.contains(mid) }
            return false
        }
        if plan.isEmpty {
            log.record(.error, "the vehicle reported no signal this app knows how to read")
        }

        // Grouped by request, in the order the signals were defined, so the poll stays predictable.
        var order: [[UInt8]] = []
        var groups: [[UInt8]: [SignalDef]] = [:]
        for s in plan {
            let request: [UInt8] = s.pid != nil ? [0x01, s.pid!] : [0x06, s.mid!]
            if groups[request] == nil { order.append(request) }
            groups[request, default: []].append(s)
        }

        while !Task.isCancelled {
            if pollPaused {
                try? await Task.sleep(nanoseconds: 100_000_000)
                continue
            }
            var didWork = false
            for request in order {
                if Task.isCancelled { return }
                if pollPaused { break }
                let fields = groups[request] ?? []
                // The request goes out when the soonest of its fields is due.
                let due = fields.contains { s in
                    lastPoll[s.key].map { Date().timeIntervalSince($0) >= s.defaultInterval } ?? true
                }
                guard due else { continue }
                didWork = true

                let answer: EcuResponse?
                do {
                    answer = try await a.exchangeFirst(request)
                } catch let e as ElmError {
                    if case .adapter(let m) = e {
                        log.record(.error, "\(Bytes.hex(request)): \(m)")
                        // A transport-level fault means the link is gone; stop rather than spin.
                        if m.contains("disconnected") || m.contains("closed") { phase = .failed(m); return }
                    }
                    continue
                } catch let e as TransportError {
                    let m = e.errorDescription ?? "link failure"
                    log.record(.error, m)
                    phase = .failed(m)
                    return
                } catch {
                    log.record(.error, "\(Bytes.hex(request)): \(error.localizedDescription)")
                    continue
                }
                guard let r = answer else { continue }

                for s in fields {
                    lastPoll[s.key] = Date()
                    do {
                        let v = try Signals.decode(s, r.payload)
                        values[s.key] = Reading(
                            key: s.key, name: s.name, value: v, unit: s.unit, ecu: r.source, at: Date())
                        store.record(signal: s.key, value: v)
                    } catch {
                        // A field the ECU did not announce in its support byte is absent, not zero, and
                        // absent is the honest thing to record: nothing.
                        continue
                    }
                }
                readings = Signals.pollable.compactMap { values[$0.key] }
            }
            if !didWork { try? await Task.sleep(nanoseconds: 50_000_000) }
        }
    }

    // MARK: - On demand

    /// Reads the emissions self-test status: PID 01 since codes were cleared, PID 41 for this drive
    /// cycle. Both are plain mode 01 reads, so they are safe at any speed.
    private func readMonitorStatus(_ a: Elm327Adapter) async {
        if supportedPids.contains(0x01),
           let r = try? await a.exchangeFirst([0x01, 0x01]),
           let data = try? OBD.pidData(r.payload, pid: 0x01) {
            readiness = try? MonitorStatus(data: data, sinceCleared: true)
        }
        if supportedPids.contains(0x41),
           let r = try? await a.exchangeFirst([0x01, 0x41]),
           let data = try? OBD.pidData(r.payload, pid: 0x41) {
            readinessThisCycle = try? MonitorStatus(data: data, sinceCleared: false)
        }
    }

    /// Measures the adapter rather than the car: latency, dropped requests, whether a multi-frame reply
    /// survives, whether one ECU can be addressed. Polling pauses so the numbers are the adapter's own.
    func runAdapterCheck() {
        guard let a = adapter, isLive, !checkingAdapter else { return }
        checkingAdapter = true
        pollPaused = true
        Task { @MainActor in
            adapterCheck = await a.check()
            pollPaused = false
            checkingAdapter = false
        }
    }

    /// Re-reads it on request. A monitor finishing is exactly the thing a person sits in the car
    /// waiting for, so the screen has to be able to ask again without reconnecting.
    func refreshReadiness() {
        guard let a = adapter, isLive, !readingReadiness else { return }
        readingReadiness = true
        Task { @MainActor in
            await readMonitorStatus(a)
            readingReadiness = false
        }
    }


    /// Asks every ECU in the standard OBD address range for its fault memory.
    ///
    /// The range is the one ISO 15765-4 assigns (0x7E0-0x7E7), not a sweep of invented addresses. An ECU
    /// that already answered during discovery gets the normal timeout; one that never spoke gets a short
    /// one, because most of those addresses hold nothing and waiting on each in turn would take minutes.
    func readUDSFaults() {
        guard let a = adapter, isLive, !readingDtcs else { return }
        readingDtcs = true
        udsNote = nil
        Task {
            var found: [UDSFault] = []
            var refused = 0
            var silent = 0
            for request in UDS.standardRequestAddresses {
                if Task.isCancelled { break }
                guard let value = Int(request, radix: 16) else { continue }
                let reply = String(format: "%03X", value + 8)
                let known = respondingECUs.contains(reply)
                do {
                    let responses = try await a.exchangeTargeted(
                        UDS.readByStatusMask, to: request, from: reply, timeout: known ? 5.0 : 1.5)
                    for r in responses {
                        found.append(contentsOf: (try? UDS.faults(r.payload, ecu: r.source)) ?? [])
                    }
                } catch let e as ObdError {
                    // A refusal is an answer: the ECU is there and does not offer this service.
                    if case .negative = e { refused += 1 }
                } catch {
                    silent += 1
                }
            }
            udsFaults = found.sorted { ($0.status.isActive ? 0 : 1, $0.code) < ($1.status.isActive ? 0 : 1, $1.code) }
            udsNote = String(
                format: String(localized: "UDS_SUMMARY"),
                UDS.standardRequestAddresses.count, UDS.standardRequestAddresses.count - silent, refused)
            let stored = found.map {
                StoredDTC(code: $0.code, raw: $0.raw, kind: $0.status.isActive ? "active" : "archived",
                          ecu: $0.ecu, statusByte: $0.status.raw, proto: "UDS 0x19")
            }
            try? store.recordDTCs(stored, kinds: ["uds"], errors: [], dataSource: "vehicle")
            log.record(.info, "UDS 0x19: \(found.count) code(s) across the standard address range")
            readingDtcs = false
        }
    }

    /// The scan is offered only on ISO 15765-4 CAN 11-bit, which is what VAG uses. On 29-bit or non-CAN the
    /// fixed request IDs and the `req + 0x6A` addressing do not apply, so the screen is hidden rather than
    /// shown and failing.
    var vagApplicable: Bool { identity["protocol"]?.contains("11 bit") ?? false }

    /// The car's VIN names a maker outside the VW group: the scan then reads every standard address with the
    /// standard UDS identity and fault reads, without the VW catalogue, gateway list, coding or fault environment.
    /// No VIN read keeps the VW-group scan, as before.
    var vagOtherMake: Bool { ScanFamily.of(vin: vin).map { $0 != .vag } ?? false }

    /// Runs the manufacturer (VAG) module scan: for each module in the catalogue (or, when `sweep` is set,
    /// every address in 0x700–0x7DF), probe `22 F197` to see whether anything is there, and if so read its
    /// identity, part/software/hardware numbers, VIN, coding and fault memory. Read-only throughout — only
    /// services 0x22 and 0x19 are sent, enforced both here (`VAGScan`) and on the wire
    /// (`Elm327Adapter.scanModule`). Results stream in as each module completes, and the scan can be
    /// cancelled; the poll is paused while it runs so the two do not fight over the one serial line.
    func runVAGScan(sweep: Bool = false) {
        guard let a = adapter, isLive, vagApplicable, !vagScanning else { return }
        vagScanning = true
        vagScanRan = true
        vagModules = []
        vagNote = nil
        pollPaused = true

        // Identity (F187/F189/F191/F190/F197) and 19 02 are ISO 14229 standard: any make can be read. A VW-group car
        // also gets its catalogue, the gateway list, coding and the fault environment.
        let vw = !vagOtherMake
        let catalogue = ScanFamily.of(vin: vin) == .bmw ? VAGCatalog.bmwDCAN()
            : !vw ? VAGCatalog.generic() : (sweep ? VAGCatalog.sweep() : vagCatalog.modules)
        let wide = sweep || !vw
        let known = vagCatalog.modules
        // F197 is read in the probe; these are the rest, in display order, plus the fault-memory read.
        let bodyDIDs: [VAGScan.DID] = vw ? [.partNumber, .software, .hardware, .vin, .coding]
                                          : [.partNumber, .software, .hardware, .vin]
        let reads = bodyDIDs.map(\.request) + [VAGScan.dtcRequest]
        vagProgress = (0, catalogue.count)

        vagScanTask = Task { @MainActor in
            var modules = catalogue
            // Ask the gateway which control units the car was built with (read-only 22 2A26 / 04A3) and scan
            // exactly those. No list, or an empty one, keeps the catalogue; the full sweep never uses the list.
            if vw, !sweep,
               let answers = try? await a.scanModule(request: VAGGateway.request, reply: VAGGateway.reply,
                                                     reads: VAGGateway.listDIDs.map(\.request), timeout: 1.5),
               let ids = VAGGateway.listed(from: answers) {
                modules = VAGGateway.plan(listed: ids, catalog: known)
                vagProgress = (0, modules.count)
                log.record(.info, "gateway lists \(ids.count) control units")
            }
            var present = 0
            for (i, module) in modules.enumerated() {
                if Task.isCancelled { break }
                vagProgress = (i, modules.count)
                do {
                    // A cheap one-request probe. An empty address costs the adapter's own listening time
                    // (ATST96, 0.6 s) and then answers NO DATA; the app always waits past that
                    // (`VAGScan.readDeadline`), so a silent address is skipped, never mistaken for a lost link.
                    let probe = try await a.scanModule(
                        request: module.req, reply: module.resp,
                        reads: [VAGScan.DID.systemName.request],
                        timeout: wide ? 0.6 : 1.5)
                    let systemName = VAGScan.classify(probe[0], did: .systemName)
                    guard VAGScan.isPresent(systemName) else { continue }

                    let answers = try await a.scanModule(
                        request: module.req, reply: module.resp, reads: reads, timeout: 2.0)
                    func outcome(_ did: VAGScan.DID) -> VAGScan.DIDOutcome {
                        guard let idx = bodyDIDs.firstIndex(of: did) else { return .silent }
                        return VAGScan.classify(answers[idx], did: did)
                    }
                    let dtc = VAGScan.faults(answers[bodyDIDs.count])
                    // Fault environment (read-only 19 06 per fault): one probe first, so a module that does not
                    // offer it costs one timeout rather than one per fault; the rest in a single exchange.
                    var environments: [String: FaultEnvironment] = [:]
                    let withBytes: [(String, [UInt8])] = !vw ? [] :
                        dtc.faults.prefix(16).compactMap { f in VAGTools.hexBytes(f.raw).map { (f.raw, $0) } }
                    if let first = withBytes.first,
                       let probeEnv = try? await a.scanModule(request: module.req, reply: module.resp,
                                                              reads: [FaultEnvironment.request(dtc: first.1)], timeout: 1.5),
                       let env = FaultEnvironment.from(probeEnv[0], dtc: first.1) {
                        environments[first.0] = env
                        let rest = Array(withBytes.dropFirst())
                        if !rest.isEmpty, let more = try? await a.scanModule(
                            request: module.req, reply: module.resp,
                            reads: rest.map { FaultEnvironment.request(dtc: $0.1) }, timeout: 1.5) {
                            for (i, f) in rest.enumerated() where i < more.count {
                                if let e = FaultEnvironment.from(more[i], dtc: f.1) { environments[f.0] = e }
                            }
                        }
                    }
                    vagModules.append(VAGModuleResult(
                        req: module.req, resp: module.resp, vagAddress: module.vagAddress,
                        friendlyName: module.name, friendlyNameTR: module.nameTR,
                        systemName: VAGScan.text(systemName),
                        partNumber: VAGScan.text(outcome(.partNumber)),
                        software: VAGScan.text(outcome(.software)),
                        hardware: VAGScan.text(outcome(.hardware)),
                        vin: VAGScan.text(outcome(.vin)),
                        coding: VAGScan.coding(outcome(.coding)),
                        faults: dtc.faults, faultsRead: dtc.read, environments: environments, vw: vw))
                    present += 1
                } catch is CancellationError {
                    break
                } catch {
                    // A transport failure means the link is gone; stop rather than grind through the rest.
                    let m = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                    log.record(.error, "module scan stopped: \(m)")
                    vagNote = m
                    break
                }
            }
            if !Task.isCancelled {
                vagProgress = (modules.count, modules.count)
                if vagNote == nil {
                    vagNote = String(format: String(localized: "VAG_SCAN_SUMMARY"), modules.count, present)
                }
            }
            log.record(.info, "VAG module scan: \(present) module(s) answered of \(modules.count) addresses")
            pollPaused = false
            vagScanning = false
        }
    }

    /// Stops a running scan. The in-flight adapter call restores broadcast addressing itself.
    func cancelVAGScan() {
        vagScanTask?.cancel()
        vagScanTask = nil
        pollPaused = false
        vagScanning = false
    }

    func readDTCs() {
        guard let a = adapter, isLive, !readingDtcs else { return }
        readingDtcs = true
        dtcError = nil
        Task {
            var results: [String: DTCOutcome] = [:]
            var problems: [String] = []
            for kind in DTCKind.allCases {
                do {
                    let responses = try await a.exchange([kind.mode])
                    var codes: [String] = []
                    for r in responses {
                        codes.append(contentsOf: (try? OBD.dtcs(r.payload, kind: kind)) ?? [])
                    }
                    results[kind.rawValue] = .answered(codes)
                    log.record(.info, "\(kind.rawValue): the vehicle answered with \(codes.count) code(s)")
                } catch let e as ElmError {
                    if case .noData = e {
                        // The request went out and nothing came back. Not the same as a zero count.
                        results[kind.rawValue] = .noAnswer
                        log.record(.info, "\(kind.rawValue): no answer from the vehicle")
                    } else {
                        let m = e.errorDescription ?? "failed"
                        results[kind.rawValue] = .failed(m)
                        problems.append("\(kind.title): \(m)")
                    }
                } catch {
                    results[kind.rawValue] = .failed(error.localizedDescription)
                    problems.append("\(kind.title): \(error.localizedDescription)")
                }
            }
            dtcResults = results
            dtcError = problems.isEmpty ? nil : problems.joined(separator: "\n")
            let stored = results.flatMap { kind, outcome -> [StoredDTC] in
                guard case .answered(let codes) = outcome else { return [] }
                return codes.map {
                    StoredDTC(code: $0, raw: $0, kind: kind, ecu: "", statusByte: nil,
                              proto: identity["protocol"] ?? "OBD-II")
                }
            }
            // The kinds that actually answered, so a snapshot of nothing is not read later as a clean car.
            let answered = results.compactMap { k, v -> String? in
                if case .answered = v { return k } else { return nil }
            }
            try? store.recordDTCs(stored, kinds: answered, errors: problems, dataSource: "vehicle")
            readingDtcs = false
        }
    }

    /// The signature moment: the instant the car shakes, stamp it against what the engine was reporting.
    func mark() {
        var snapshot: [String: String] = [:]
        for r in readings { snapshot[r.key] = "\(r.display) \(r.unit)" }
        marks.append(ShakeMark(at: Date(), elapsed: Date().timeIntervalSince(startedAt), snapshot: snapshot))
        log.record(.info, "MARK at +\(String(format: "%.1f", Date().timeIntervalSince(startedAt))) s")
    }

    var elapsed: TimeInterval { Date().timeIntervalSince(startedAt) }
}
