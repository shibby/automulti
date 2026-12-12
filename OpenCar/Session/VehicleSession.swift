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
    /// What the number means, for an enumerated value such as fuel system status. Nil for a quantity.
    var label: String? = nil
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
    /// False when the ECU answered but said "not available" for this value.
    var available: Bool { value.isFinite }

    var display: String {
        if !available { return "–" }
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
    /// A ZEVonUDS vehicle (SAE J1979-3): no readiness groups, freeze frames, permanent codes or Mode 06;
    /// its battery and drive values are read from the ZEV DIDs instead.
    @Published var zev = false
    /// The same, for the current drive cycle only (mode 01 PID 41). Not every vehicle answers it.
    @Published var readinessThisCycle: MonitorStatus?
    @Published var readingReadiness = false
    /// The freeze frame, read only when asked for (`readFreezeFrame`).
    @Published private(set) var freezeFrame: FreezeFrameRead?
    @Published private(set) var readingFreezeFrame = false
    /// Mode 06 monitor test results in physical units, read only when asked for (`readMonitorTests`).
    @Published private(set) var monitorTests: [MonitorTest]?
    @Published private(set) var readingMonitorTests = false
    /// Brand modules of the data package: what was read from each (module id → result), which one is
    /// being read, and the modules chosen by hand for this vehicle.
    @Published private(set) var brandResults: [String: BrandModuleResult] = [:]
    @Published private(set) var readingBrand: String?
    @Published private(set) var brandChosen: Set<String> = []
    /// One line per brand file, loaded in the background (`loadBrandIndex`). Empty until then.
    @Published private(set) var brandIndex: [BrandIndexEntry] = []
    private var brandIndexLoading = false
    /// The one module whose rows are decoded: the one whose screen is open.
    @Published private(set) var brandOpen: BrandModule?
    @Published private(set) var brandOpening: String?
    /// Module id → rows that were asked for and are waiting for the next run.
    @Published private(set) var brandRemaining: [String: [String]] = [:]
    @Published private(set) var brandProgress: BrandProgress?
    /// Silent control units and rows this vehicle does not have, for as long as the connection lasts.
    private var brandMemory = BrandRun.Memory()
    private var brandTask: Task<Void, Never>?
    /// Counts connections, so that a run cut off by a disconnect writes nothing into the next one.
    private var brandConnection = 0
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
    /// The same reads per ECU, by kind: which ECU reported each code, and which could not be read.
    @Published private(set) var dtcReads: [String: OBDFaultRead] = [:]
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
    /// Signals learned on the desktop, watched live: text by `LearnedSignal.id`.
    @Published private(set) var signalValues: [String: String] = [:]
    @Published private(set) var watchingSignals = false
    @Published private(set) var signalNote: String?
    private var signalTask: Task<Void, Never>?
    private let vagCatalog = VAGCatalog.bundled()
    /// Reply headers that answered anything during discovery.
    private var respondingECUs: Set<String> = []
    /// Which ECU announced which Mode 01 PID / Mode 06 monitor. `supportedPids` and `supportedMids` are
    /// the unions; these say whose answer to use when more than one ECU replies.
    @Published private(set) var pidSupport = SupportMap()
    /// Per ECU, its PID 4F / 50 maximum values when it reported any that change a default scaling.
    private(set) var scaling: [String: ScalingOverride] = [:]
    @Published private(set) var midSupport = SupportMap()
    /// The PID set as earlier versions discovered it (first answer only). Used for nothing but recognising
    /// a vehicle that gives no VIN, whose stored fingerprint was made from that set.
    private var fingerprintPids: Set<UInt8> = []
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
    /// Readings written to the store this session. What the review gate judges "it worked" by.
    private var samplesRead = 0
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
        marks = []
        shareOffered = false
        dtcResults = [:]
        dtcReads = [:]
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
        signalTask?.cancel()
        signalTask = nil
        signalValues = [:]
        watchingSignals = false
        signalNote = nil
        respondingECUs = []
        vehicleFacts = VehicleIdentity()
        // Both of these describe the thing just unplugged, and a result from the last adapter shown
        // beside a different one is worse than no result at all.
        readiness = nil
        readinessThisCycle = nil
        zev = false
        freezeFrame = nil
        monitorTests = nil
        brandTask?.cancel()
        brandTask = nil
        brandConnection += 1
        brandResults = [:]
        brandChosen = []
        brandRemaining = [:]
        brandProgress = nil
        readingBrand = nil
        brandMemory = BrandRun.Memory()
        brandOpen = nil
        brandOpening = nil
        DataPackage.bundled.releaseBrandModule()
        adapterCheck = nil
        vehicle = nil
        supportedPids = []
        supportedMids = []
        pidSupport = SupportMap()
        scaling = [:]
        midSupport = SupportMap()
        fingerprintPids = []
        startedAt = Date()
        samplesRead = 0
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
    private func finishSession(failed: Bool = false) {
        guard let id = store.sessionID else { return }
        store.end()
        ReviewPrompt.record(span: Date().timeIntervalSince(startedAt), samples: samplesRead, failed: failed)
        DataSharing.shared.sessionEnded(ShareCapture(
            sessionID: id,
            lines: log.archived.map { ShareCapture.Line(at: $0.at, dir: $0.direction.rawValue, text: $0.text) },
            linesDropped: log.dropped,
            marks: marks.map(\.at),
            identity: identity,
            vin: vin,
            calibrationID: vehicleFacts.calibrationID,
            calibrationVerification: vehicleFacts.calibrationVerification,
            calibrationIDsAll: vehicleFacts.calibrationIDsAll,
            cvnsAll: vehicleFacts.cvnsAll,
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
            try await a.detectVehicle(chosen: ProtocolDetect.chosen(UserDefaults.standard.string(forKey: ProtocolDetect.choiceKey)))
            identity = await a.currentIdentity()
            zev = await a.isZEV
            if zev { log.record(.info, "ZEVonUDS vehicle (SAE J1979-3): battery and drive values from the ZEV data identifiers") }

            phase = .connecting(String(localized: "PHASE_ASKING"))
            await discover(a)
            registerVehicle()
            loadBrandChoice()
            loadBrandIndex()
            phase = .live
            await poll(a)
            // The poll gives up when the link is gone. It used to leave the session open, so a recording
            // cut off this way had no end time; it ends here like any other.
            if !Task.isCancelled { finishSession() }
        } catch {
            if Task.isCancelled { return }
            let message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            log.record(.error, message)
            finishSession(failed: true)
            phase = .failed(message)
            await a.disconnect()
            adapter = nil
        }
    }

    /// Reads the Mode 01 and Mode 06 support bitmaps, the VIN and the ECU names — i.e. asks the car what it has.
    private func discover(_ a: Elm327Adapter) async {
        // Every ECU's bitmap, kept under the ECU that sent it (see `SupportMap`). The walk follows each
        // bitmap's own "there is more" bit, up to E0.
        let pids = await Discovery.walk(service: 0x01) { try await a.exchange($0) }
        respondingECUs.formUnion(pids.responders)
        pidSupport = pids.support
        fingerprintPids = pids.firstResponder
        supportedPids = pids.support.all
        log.record(.info, "the vehicle reports \(supportedPids.count) Mode 01 PIDs across \(pids.support.byECU.count) ECU(s)")
        await readScaling(a)

        // A ZEV has no Mode 06 equivalent (J1979-3 has no F6xx): not asked.
        let mids = zev ? Discovery.Result() : await Discovery.walk(service: 0x06) { try await a.exchange($0) }
        respondingECUs.formUnion(mids.responders)
        midSupport = mids.support
        supportedMids = mids.support.all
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

    /// PIDs 4F and 50, once, from the ECUs that announced them: a non-zero byte changes how that ECU's
    /// lambda, O2 voltage / current, MAP and MAF are scaled (`ScalingOverride`).
    private func readScaling(_ a: Elm327Adapter) async {
        var f4: [String: [UInt8]] = [:], f50: [String: [UInt8]] = [:]
        for (pid, keep) in [(UInt8(0x4F), true), (UInt8(0x50), false)] where supportedPids.contains(pid) {
            for r in (try? await a.exchange([0x01, pid])) ?? [] where pidSupport.byECU[r.source]?.contains(pid) ?? true {
                guard let data = try? OBD.pidData(r.payload, pid: pid) else { continue }
                if keep { f4[r.source] = data } else { f50[r.source] = data }
            }
        }
        for ecu in Set(f4.keys).union(f50.keys) {
            let o = ScalingOverride(pid4F: f4[ecu], pid50: f50[ecu])
            if !o.isDefault {
                scaling[ecu] = o
                log.record(.info, "ECU \(ecu) reports its own maximum values (PID 4F/50); its lambda, O2, MAP and MAF are scaled with them")
            }
        }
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

        // Mode 09 00 first: which info types each ECU offers. An ECU that announces nothing (or a car
        // that does not answer 09 00) is still asked for its calibrations, as before.
        // Every bitmap (00, 20 … E0) while one says there is more: the J1979-DA records live past 40.
        for base in Discovery.bases {
            guard let rs = try? await a.exchange([0x09, base]) else { break }
            var more = false
            for r in rs {
                guard let types = try? OBD.supportedInfoTypes(r.payload, base: base) else { continue }
                id.infoTypesByECU[r.source, default: []].formUnion(types.subtracting(SupportMap.bitmapIDs))
                if base < 0xE0, types.contains(base &+ 0x20) { more = true }
            }
            if !more { break }
        }
        let announced = id.infoTypesByECU.values.reduce(into: Set<UInt8>()) { $0.formUnion($1) }
        func offered(_ type: UInt8) -> Bool { id.infoTypesByECU.isEmpty || announced.contains(type) }

        // Every ECU that answers has its own calibrations; the engine ECU (7E8, else the first) is the headline.
        if offered(0x04), let rs = try? await a.exchange([0x09, 0x04]) {
            let sorted = rs.sorted { $0.source < $1.source }
            for r in sorted { for c in (try? OBD.calibrationIDs(r.payload)) ?? [] { id.calibrationIDsAll.append("\(r.source) \(c)") } }
            let engine = sorted.first { $0.source == "7E8" } ?? sorted.first
            id.calibrationID = engine.flatMap { try? OBD.calibrationIDs($0.payload) }?.first
        }
        if offered(0x06), let rs = try? await a.exchange([0x09, 0x06]) {
            let sorted = rs.sorted { $0.source < $1.source }
            for r in sorted { for c in (try? OBD.cvns(r.payload)) ?? [] { id.cvnsAll.append("\(r.source) \(c)") } }
            let engine = sorted.first { $0.source == "7E8" } ?? sorted.first
            id.calibrationVerification = engine.flatMap { try? OBD.cvns($0.payload) }?.first
        }

        // Record InfoTypes (SAE J1979-DA Annex G): asked one per request, of the ECUs that announced them.
        for type in announced.sorted() {
            guard let def = DataPackage.bundled.infoType(type),
                  def.format == "record", !def.fields.isEmpty, type != 0x02 else { continue }
            if let rs = try? await a.exchange([0x09, type]) {
                for r in rs.sorted(by: { $0.source < $1.source }) where id.infoTypesByECU[r.source]?.contains(type) ?? true {
                    if let record = try? OBD.infoRecord(r.payload, def: def, ecu: r.source) { id.infoRecords.append(record) }
                }
            }
        }

        // In-use performance tracking: asked only of a car that announced it (09 00), spark or compression.
        for type: UInt8 in [0x08, 0x0B] where announced.contains(type) {
            let names = DataPackage.bundled.infoType(type)?.counterNames ?? []
            if let rs = try? await a.exchange([0x09, type]) {
                for r in rs.sorted(by: { $0.source < $1.source }) {
                    id.inUseCounters += (try? OBD.inUseCounters(r.payload, infoType: type, names: names, ecu: r.source)) ?? []
                }
            }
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
                vin: vin, facts: vehicleFacts, ecus: Array(ecuNames.keys).sorted(), pids: fingerprintPids)
            vehicle = record
            log.record(.info, isNew ? "new vehicle recorded: \(record.title)" : "known vehicle: \(record.title)")
            try store.begin(
                vehicleID: record.id, dataSource: "vehicle",
                transport: identity["transport"], proto: identity["protocol"], identity: identity)
            // One row per ECU that answered, with what it announced — not only the ECUs that gave a name.
            let addresses = Set(ecuNames.keys).union(pidSupport.byECU.keys).union(midSupport.byECU.keys).sorted()
            store.recordECUs(addresses.map {
                ($0, ecuNames[$0], (pidSupport.byECU[$0] ?? []).sorted(), (midSupport.byECU[$0] ?? []).sorted())
            })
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
        let udsDialect = await a.dialect == .obdOnUds
        let udsResponders = await a.udsResponders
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
        // The hand-picked signals keep their cadence; the PIDs the data package adds share a small budget
        // per pass, and a PID that stays silent is asked less often (`PollScheduler`).
        let longTailKeys = Set(Signals.packOnly.map(\.key))
        var scheduler = PollScheduler(entries: order.map { request in
            let fields = groups[request] ?? []
            return PollScheduler.Entry(
                request: request,
                // The request goes out when the soonest of its fields is due.
                interval: fields.map(\.defaultInterval).min() ?? 10,
                longTail: !fields.isEmpty && fields.allSatisfy { longTailKeys.contains($0.key) })
        })

        // ZEV: the battery / charging / motor DIDs, per ECU that announced them, at their tier's pace.
        let zevPlan = zev ? ZEVLive.plan(supported: supportedPids, classicPids: Set(Signals.pollable.compactMap(\.pid))) : []
        var zevDue: [UInt16: Date] = [:]
        var zevValues: [String: Reading] = [:]
        if zev { log.record(.info, "ZEV data identifiers to read: \(zevPlan.count)") }

        while !Task.isCancelled {
            if pollPaused {
                try? await Task.sleep(nanoseconds: 100_000_000)
                continue
            }
            if !zevPlan.isEmpty {
                let now = Date()
                let due = zevPlan.filter { (zevDue[$0.id] ?? .distantPast) <= now }
                var byECU: [String: [UdsDIDDef]] = [:]
                for d in due {
                    let ecu = pidSupport.ecus(supporting: UInt8(d.id & 0xFF)).first ?? udsResponders.first
                    zevDue[d.id] = ZEVLive.interval(d.tier).map { now.addingTimeInterval($0) } ?? .distantFuture
                    if let ecu { byECU[ecu, default: []].append(d) }
                }
                for (ecu, defs) in byECU.sorted(by: { $0.key < $1.key }) {
                    guard let got = try? await a.readDIDs(defs.map(\.id), ecu: ecu) else { continue }
                    for d in defs {
                        guard let data = got[d.id] else { continue }
                        for item in ZEVLive.items(d, data) {
                            zevValues[item.key] = Reading(key: item.key, name: item.name, value: item.value, unit: item.unit,
                                                          ecu: ecu, at: Date(), label: item.label)
                            store.record(signal: item.key, value: item.value)
                            samplesRead += 1
                        }
                    }
                }
                if !due.isEmpty {
                    readings = Signals.pollable.compactMap { values[$0.key] } + zevValues.values.sorted { $0.key < $1.key }
                }
            }
            let pass = scheduler.nextPass(at: Date())
            // OBD on UDS: the pass's PIDs asked of each ECU up to six DIDs per physical request
            // (J1979-2), not one request per PID; each answer is then handled as the classic one.
            var prefetched: [[UInt8]: EcuResponse] = [:]
            if udsDialect, !pollPaused {
                var byECU: [String: [UInt8]] = [:]
                for request in pass where request[0] == 0x01 {
                    guard let ecu = pidSupport.ecus(supporting: request[1]).first ?? udsResponders.first else { continue }
                    byECU[ecu, default: []].append(request[1])
                }
                for (ecu, pids) in byECU.sorted(by: { $0.key < $1.key }) {
                    guard let got = try? await a.readDIDs(pids.map { ObdOnUds.pidBase | UInt16($0) }, ecu: ecu) else { continue }
                    for pid in pids {
                        if let data = got[ObdOnUds.pidBase | UInt16(pid)] {
                            prefetched[[0x01, pid]] = EcuResponse(source: ecu, payload: [0x41, pid] + data)
                        }
                    }
                }
            }
            for request in pass {
                if Task.isCancelled { return }
                if pollPaused { break }
                let fields = groups[request] ?? []

                let answer: EcuResponse?
                if udsDialect, request[0] == 0x01 {
                    answer = prefetched[request]
                } else { do {
                    // Several ECUs may answer one request. The value shown is from an ECU that announced
                    // this identifier, not from whichever frame happened to arrive first.
                    let responses = try await a.exchange(request)
                    let support = request[0] == 0x06 ? midSupport : pidSupport
                    answer = support.choose(responses, for: request[1])
                } catch let e as ElmError {
                    scheduler.missed(request)
                    // An adapter error is about one request; a lost link arrives as TransportError below.
                    if let m = e.adapterMessage { log.record(.error, "\(Bytes.hex(request)): \(m)") }
                    continue
                } catch let e as TransportError {
                    let m = e.errorDescription ?? "link failure"
                    log.record(.error, m)
                    phase = .failed(m)
                    return
                } catch {
                    scheduler.missed(request)
                    log.record(.error, "\(Bytes.hex(request)): \(error.localizedDescription)")
                    continue
                } }
                guard let r = answer else {
                    scheduler.missed(request)
                    continue
                }

                var decoded = false
                for s in fields {
                    do {
                        var v = try Signals.decode(s, r.payload)
                        if let pid = s.pid, let o = scaling[r.source], let data = try? OBD.pidData(r.payload, pid: pid),
                           let scaled = o.value(pid: pid, key: s.key, data) {
                            v = scaled
                        }
                        values[s.key] = Reading(
                            key: s.key, name: s.name, value: v, unit: s.unit, ecu: r.source, at: Date(),
                            label: Signals.label(s, v))
                        store.record(signal: s.key, value: v)
                        samplesRead += 1
                        decoded = true
                    } catch {
                        // A field the ECU did not announce in its support byte is absent, not zero, and
                        // absent is the honest thing to record: nothing. One that was shown before now
                        // reads "–" (the ECU says "not available"), never its last number and never 0.
                        if let old = values[s.key], old.ecu == r.source {
                            values[s.key] = Reading(key: s.key, name: s.name, value: .nan, unit: s.unit, ecu: r.source, at: Date())
                        }
                        continue
                    }
                }
                // An answer nothing could be read from (a refusal, another PID) is a miss too.
                if decoded { scheduler.answered(request) } else { scheduler.missed(request) }
                if scheduler.misses(request) == scheduler.missLimit {
                    log.record(.info, "\(Bytes.hex(request)): announced but not answered; asking less often")
                }
                readings = Signals.pollable.compactMap { values[$0.key] } + zevValues.values.sorted { $0.key < $1.key }
            }
            if pass.isEmpty { try? await Task.sleep(nanoseconds: 50_000_000) }
        }
    }

    // MARK: - On demand

    /// Reads the emissions self-test status: PID 01 since codes were cleared, PID 41 for this drive
    /// cycle. Both are plain mode 01 reads, so they are safe at any speed.
    private func readMonitorStatus(_ a: Elm327Adapter) async {
        // Every ECU answers for itself; the one that runs the most monitors is shown (`ReadinessRead`).
        // The model year only where the VIN states it as a fact (`VehicleID.statedModelYear`).
        guard !zev else { return }  // J1979-3 has no readiness groups
        let modelYear = VehicleID.statedModelYear(vin)
        var shown: String?
        if await a.dialect == .obdOnUds {
            // F501 (J1979-DA): 24 monitors instead of PID 01's 11; F401 below stays the fallback.
            var byECU: [String: MonitorStatus] = [:]
            for ecu in await a.udsResponders {
                if let data = (try? await a.readDIDs([ObdOnUds.readinessDID], ecu: ecu))?[ObdOnUds.readinessDID],
                   let status = try? MonitorStatus(f501: data) {
                    byECU[ecu] = status
                }
            }
            if let best = byECU.sorted(by: { ($1.value.supported.count, $0.key) < ($0.value.supported.count, $1.key) }).first {
                shown = best.key
                readiness = best.value
            }
        }
        if shown == nil, supportedPids.contains(0x01), let responses = try? await a.exchange([0x01, 0x01]) {
            let read = ReadinessRead(responses, pid: 0x01)
            shown = read.primaryECU
            readiness = read.primary?.adjusted(modelYear: modelYear)
            if !read.othersWithFaults.isEmpty {
                log.record(.info, "monitor status: shown from ECU \(shown ?? "?"); \(read.othersWithFaults.joined(separator: ", ")) also report(s) the warning light or stored codes")
            }
        }
        if supportedPids.contains(0x41), let responses = try? await a.exchange([0x01, 0x41]) {
            let read = ReadinessRead(responses, pid: 0x41)
            // The same ECU as above where it answered, so the two panels describe one control unit.
            readinessThisCycle = (shown.flatMap { read.byECU[$0] } ?? read.primary)?.adjusted(modelYear: modelYear)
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


    // MARK: - Freeze frame and monitor tests (on demand)

    /// Reads freeze frame 00 from every ECU that holds one. Never automatic: it is a few dozen requests,
    /// and it is asked for by the person looking at a stored code.
    func readFreezeFrame() {
        guard let a = adapter, isLive, !readingFreezeFrame, !readingDtcs else { return }
        readingFreezeFrame = true
        pollPaused = true
        Task {
            let read: FreezeFrameRead
            if await a.dialect == .obdOnUds {
                // J1979-2: `19 04 <DTC> 00 / F0` per stored DTC, asked of each ECU physically.
                read = await FreezeFrame.readUDS(responders: await a.udsResponders) { wire, ecu in
                    try await a.readUDS(wire, ecu: ecu)
                }
            } else {
                read = await FreezeFrame.read { try await a.exchange($0) }
            }
            freezeFrame = read
            log.record(.info, "freeze frame: \(read.frames.count) frame(s) from \(read.answered.count) ECU(s)")
            pollPaused = false
            readingFreezeFrame = false
        }
    }

    /// Reads every monitor the vehicle announced (Mode 06) and scales the results with the package's unit
    /// table. Each monitor is asked once; the answer used is from an ECU that announced it.
    func readMonitorTests() {
        guard let a = adapter, isLive, !readingMonitorTests else { return }
        readingMonitorTests = true
        pollPaused = true
        let mids = supportedMids.subtracting(SupportMap.bitmapIDs).subtracting([0x00]).sorted()
        let support = midSupport
        Task {
            var tests: [MonitorTest] = []
            for mid in mids {
                if Task.isCancelled || !isLive { break }
                guard let responses = try? await a.exchange(Mode06.request(mid: mid)),
                      let answer = support.choose(responses, for: mid),
                      let decoded = try? Mode06.tests(answer.payload, mid: mid) else { continue }
                tests.append(contentsOf: decoded)
            }
            monitorTests = tests
            log.record(.info, "Mode 06: \(tests.count) test result(s) from \(mids.count) monitor(s)")
            pollPaused = false
            readingMonitorTests = false
        }
    }

    // MARK: - Brand modules (data package)

    typealias BrandModuleResult = BrandRun.Result

    struct BrandProgress: Equatable {
        let module: String
        var asked: Int
        let total: Int
    }

    /// The package's brand modules. Read through the adapter's CAN addressing, so only on a CAN vehicle.
    /// An address table (`renault/can_ecus`: control units, no rows) is not a module to read.
    var brandModulesAvailable: Bool { vagApplicable && brandIndex.contains { !$0.isAddressingTable } }

    /// Gets the index of the brand files into memory, off the main actor: the first start after an
    /// update reads every brand file once to make it, later starts read one small cached file.
    func loadBrandIndex() {
        guard brandIndex.isEmpty, !brandIndexLoading else { return }
        if DataPackage.bundled.brandIndexReady {
            brandIndex = DataPackage.bundled.brandIndex
            return
        }
        brandIndexLoading = true
        Task.detached(priority: .utility) { [weak self] in
            let index = DataPackage.bundled.brandIndex
            await MainActor.run { [weak self] in
                self?.brandIndex = index
                self?.brandIndexLoading = false
            }
        }
    }

    /// The modules for the connected vehicle: those its VIN selects and those chosen by hand. Several
    /// can match one vehicle (a hand-made file and three share-alike packs for a Volkswagen).
    var brandModules: [BrandIndexEntry] {
        BrandSelection.modules(vin: vin, chosen: brandChosen, in: brandIndex.filter { !$0.isAddressingTable })
    }

    /// Every module that is not already selected, for the "add by hand" list.
    var otherBrandModules: [BrandIndexEntry] {
        let selected = Set(brandModules.map(\.id))
        return brandIndex.filter { !$0.isAddressingTable && !selected.contains($0.id) }
    }

    func brandIsAutomatic(_ module: BrandIndexEntry) -> Bool { BrandSelection.isAutomatic(module, vin: vin) }

    /// What is known of the vehicle that a row's `models` / `years` can be held against. The model year
    /// only where the VIN states it as a fact.
    var brandVehicle: BrandApplies.Vehicle {
        BrandApplies.Vehicle(make: vehicle?.manufacturer, model: vehicle?.model,
                             year: vehicle?.modelYear ?? VehicleID.statedModelYear(vin))
    }

    /// Where the hand choice is kept: per vehicle when it gave a VIN, otherwise for vehicles without one.
    private var brandChoiceKey: String { "brandModules.\(vin ?? "no-vin")" }

    private func loadBrandChoice() {
        brandChosen = Set(UserDefaults.standard.stringArray(forKey: brandChoiceKey) ?? [])
    }

    /// Adds or removes a module by hand. The choice is remembered for this vehicle.
    func chooseBrandModule(_ id: String, _ on: Bool) {
        if on {
            brandChosen.insert(id)
        } else {
            brandChosen.remove(id)
            brandResults[id] = nil
            brandRemaining[id] = nil
        }
        UserDefaults.standard.set(brandChosen.sorted(), forKey: brandChoiceKey)
    }

    /// Decodes one module for its screen, off the main actor, and keeps only that one: opening another
    /// lets go of the rows of the first. What was read from a module stays (`brandResults`).
    func openBrandModule(_ id: String) {
        if brandOpen?.id == id { return }
        brandOpen = nil
        brandOpening = id
        Task.detached(priority: .userInitiated) { [weak self] in
            let module = DataPackage.bundled.brandModule(id: id)
            await MainActor.run { [weak self] in
                guard let self, self.brandOpening == id else { return }
                self.brandOpen = module
                self.brandOpening = nil
                if module == nil { self.log.record(.error, "\(id): the module could not be read from the data package") }
            }
        }
    }

    /// Lets go of the decoded module when its screen closes. A run that is under way keeps its own copy.
    func closeBrandModule(_ id: String) {
        guard brandOpen?.id == id || brandOpening == id else { return }
        brandOpen = nil
        brandOpening = nil
        DataPackage.bundled.releaseBrandModule()
    }

    /// Reads rows of a brand module: the rows named, never the whole of a large module. Read-only — the
    /// requests are the file's own bytes and only services 01, 21, 22 and 1A (`BrandRead`, checked again
    /// in the adapter). Rows that need the extended session are asked inside `10 03` only because the
    /// policy lets a read session go without approval, after a fresh speed check, and never in the
    /// airbag unit without Pro mode; otherwise they are skipped with that reason.
    ///
    /// One run asks at most `BrandRun.cap` rows. What is left is kept in `brandRemaining` and is asked
    /// only when the person continues. A control unit that answers nothing is given up after three rows
    /// and not asked again on this connection; a row the vehicle says it does not have (`7F 22 31`, or
    /// no data from a unit that answers) is not asked again either.
    func readBrandRows(_ module: BrandModule, keys: [String]) {
        guard let a = adapter, isLive, readingBrand == nil, !vagScanning, !keys.isEmpty else { return }
        let full = BrandRead.plan(module, headerLen: is29Bit ? 8 : 3,
                                  extendedSessionPermitted: WritePolicy.isAllowedWithoutApproval(BrandRead.extendedSession),
                                  pro: proMode, only: Set(keys))
        let (plan, later) = BrandRun.take(full, module: module.id, memory: brandMemory)
        var result = brandResults[module.id] ?? BrandModuleResult()
        result.at = Date()
        // A reason for not asking does not replace what the vehicle already answered for the row.
        for (key, reason) in plan.skipped where result.outcomes[key] == nil { result.skipped[key] = reason }
        brandResults[module.id] = result
        let total = plan.ecus.map { $0.steps.count + $0.extendedSteps.count }.reduce(0, +)
        guard total > 0 else {
            brandRemaining[module.id] = later.isEmpty ? nil : later
            return
        }
        readingBrand = module.id
        brandProgress = BrandProgress(module: module.id, asked: 0, total: total)
        pollPaused = true
        let connection = brandConnection
        brandTask = Task {
            var left: [String] = []
            var asked = 0
            for ecu in plan.ecus {
                guard connection == brandConnection else { return }
                let steps = ecu.steps + ecu.extendedSteps
                if Task.isCancelled || !isLive {
                    left += steps.map(\.parameter)
                    continue
                }
                do {
                    let answers = try await a.readBrand(ecu)
                    guard connection == brandConnection else { return }
                    left += BrandRun.fold(ecu, answers: answers.answers, sessionRefused: answers.sessionRefused,
                                          blocked: answers.sessionBlocked, cancelled: Task.isCancelled,
                                          module: module, result: &result, memory: &brandMemory)
                    asked += answers.answers.count
                } catch {
                    guard connection == brandConnection else { return }
                    let message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                    log.record(.error, "\(module.id) \(ecu.ecu): \(message)")
                    for step in steps { result.outcomes[step.parameter] = .unreadable(message) }
                    asked += steps.count
                }
                brandResults[module.id] = result
                brandProgress?.asked = asked
            }
            brandResults[module.id] = result
            // What is still to be asked, in the order it was asked for.
            let waiting = Set(left).union(later)
            let remaining = keys.filter(waiting.contains)
            brandRemaining[module.id] = remaining.isEmpty ? nil : remaining
            let read = plan.ecus.flatMap { $0.steps + $0.extendedSteps }.filter {
                if case .values? = result.outcomes[$0.parameter] { return true }
                return false
            }.count
            log.record(.info, "\(module.id): \(read) of \(asked) row(s) asked gave a value; \(remaining.count) left for the next run")
            pollPaused = false
            readingBrand = nil
            brandProgress = nil
            brandTask = nil
        }
    }

    /// The next run of what the last one left.
    func continueBrandRead(_ module: BrandModule) {
        guard let keys = brandRemaining[module.id], !keys.isEmpty else { return }
        readBrandRows(module, keys: keys)
    }

    /// Stops the run after the row that is on the wire. What was not asked stays in `brandRemaining`.
    func cancelBrandRead() { brandTask?.cancel() }

    /// Drops what is left of a selection without asking it.
    func dropBrandRemaining(_ id: String) { brandRemaining[id] = nil }

    /// Whether anything is remembered that keeps rows of this module from being asked.
    func brandRemembers(_ module: BrandModule) -> Bool {
        !(brandMemory.notOnVehicle[module.id] ?? []).isEmpty || !brandMemory.silences.isEmpty
    }

    /// Forgets the silent control units and the rows this vehicle said it does not have, so that they
    /// are asked again (the ignition may have been off the first time).
    func forgetBrandMemory(_ id: String) { brandMemory.forget(module: id) }

    /// Asks every ECU in the standard OBD address range for its fault memory.
    ///
    /// The range is the one ISO 15765-4 assigns (0x7E0-0x7E7), not a sweep of invented addresses. An ECU
    /// that already answered during discovery gets the normal timeout; one that never spoke gets a short
    /// one, because most of those addresses hold nothing and waiting on each in turn would take minutes.
    func readUDSFaults() {
        guard let a = adapter, isLive, !readingDtcs else { return }
        readingDtcs = true
        pollPaused = true  // dedicate the adapter to the fault read; live polling would compete for it
        udsNote = nil
        Task {
            var found: [UDSFault] = []
            var refused = 0
            var silent = 0
            for (request, reply) in UDS.physicalPairs(responders: respondingECUs.sorted(), headerLen: is29Bit ? 8 : 3) {
                if Task.isCancelled { break }
                let known = respondingECUs.contains { $0.replacingOccurrences(of: " ", with: "").uppercased() == reply }
                do {
                    // The format first (19 01); an ECU that does not answer it has its codes shown as hex.
                    let format = (try? await a.exchangeTargeted(UDS.formatRequest, to: request, from: reply,
                                                                 timeout: known ? 2.0 : 1.0)).flatMap(UDS.dtcFormat)
                    let responses = try await a.exchangeTargeted(
                        UDS.readByStatusMask, to: request, from: reply, timeout: known ? 5.0 : 1.5)
                    for r in responses {
                        found.append(contentsOf: (try? UDS.faults(r.payload, ecu: r.source, format: format)) ?? [])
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
            pollPaused = false
            readingDtcs = false
        }
    }

    /// The scan is offered only on ISO 15765-4 CAN 11-bit, which is what VAG uses. On 29-bit or non-CAN the
    /// fixed request IDs and the `req + 0x6A` addressing do not apply, so the screen is hidden rather than
    /// shown and failing.
    /// The module scan runs on ISO 15765-4 CAN. A 29-bit car gets the generic 18DAxxF1 scan; the VW-group
    /// catalogue and BMW D-CAN are 11-bit.
    var vagApplicable: Bool { Self.canIDBits(identity) != nil }
    var is29Bit: Bool { Self.canIDBits(identity) == 29 }

    /// 11 or 29 on an ISO 15765-4 CAN vehicle, nil otherwise: from the protocol number the adapter
    /// reported, not from the words of its description (AUD-53). An identity without a number (an older
    /// stored session) falls back to the description.
    static func canIDBits(_ identity: [String: String]) -> Int? {
        if let id = identity["protocol_id"], !id.isEmpty {
            let settings = ProtocolDetect.settings(id, protocols: DataPackage.bundled.elmProtocols)
            return settings.can && ["6", "7", "8", "9"].contains(id.uppercased()) ? settings.idBits : nil
        }
        guard let p = identity["protocol"] else { return nil }
        return p.contains("29 bit") ? 29 : p.contains("11 bit") ? 11 : nil
    }

    /// The car's VIN names a maker outside the VW group: the scan then reads every standard address with the
    /// standard UDS identity and fault reads, without the VW catalogue, gateway list, coding or fault environment.
    /// Without a VIN there is no make to go by, so the generic ISO 14229 scan runs, not the VW-group one
    /// (whose catalogue and gateway list would be guesses about the car; AUD-54).
    var vagOtherMake: Bool { ScanFamily.of(vin: vin).map { $0 != .vag } ?? true }

    /// Runs the manufacturer (VAG) module scan: for each module in the catalogue (or, when `sweep` is set,
    /// every request id 0x700–0x775), probe `22 F197` to see whether anything is there, and if so read its
    /// identity, part/software/hardware numbers, VIN, coding and fault memory. Read-only throughout — only
    /// services 0x22 and 0x19 are sent, enforced both here (`VAGScan`) and on the wire
    /// (`Elm327Adapter.scanModule`). Results stream in as each module completes, and the scan can be
    /// cancelled; the poll is paused while it runs so the two do not fight over the one serial line.
    func runVAGScan(sweep: Bool = false) {
        guard let a = adapter, isLive, vagApplicable, !vagScanning, !watchingSignals else { return }
        vagScanning = true
        vagScanRan = true
        vagModules = []
        vagNote = nil
        pollPaused = true
        if ScanFamily.of(vin: vin) == .bmw, !is29Bit {
            runBMWScan(a)
            return
        }

        // Identity (F187/F189/F191/F190/F197) and 19 02 are ISO 14229 standard: any make can be read. A VW-group car
        // also gets its catalogue, the gateway list, coding and the fault environment.
        let vw = !vagOtherMake && !is29Bit
        let catalogue = !vw ? VAGCatalog.generic(headerLen: is29Bit ? 8 : 3)
                            : (sweep ? VAGCatalog.sweep() : vagCatalog.modules)
        let wide = sweep || !vw
        let known = vagCatalog.modules
        // F197 is read in the probe; these are the rest, in display order, plus the fault-memory read.
        let bodyDIDs: [VAGScan.DID] = vw ? [.partNumber, .software, .hardware, .vin, .coding]
                                          : [.partNumber, .software, .hardware, .vin, .supplier, .serial]
        // 19 01 first: its DTCFormatIdentifier says whether the 19 02 codes are J2012 codes or the
        // manufacturer's own three-byte numbers (`UDS.render`).
        let reads = bodyDIDs.map(\.request) + [UDS.formatRequest, VAGScan.dtcRequest]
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
            var failures = 0
            for (i, module) in modules.enumerated() {
                if Task.isCancelled { break }
                vagProgress = (i, modules.count)
                do {
                    // A cheap one-request probe. A sweep across empty addresses gets a short timeout; the
                    // catalogue's known modules are given longer, because a present module may be slow.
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
                    let dtcFormat = UDS.dtcFormat(answers[bodyDIDs.count])
                    var dtcAnswer = answers[bodyDIDs.count + 1]
                    var dtcMask = "2D"
                    if VAGScan.refused(dtcAnswer), let all = try? await a.scanModule(
                        request: module.req, reply: module.resp, reads: [VAGScan.dtcRequestAll], timeout: 2.0) {
                        dtcAnswer = all[0]
                        dtcMask = "FF"
                    }
                    let dtc = VAGScan.faultsCounted(dtcAnswer, format: dtcFormat)
                    let moduleVIN = VAGScan.text(outcome(.vin))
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
                    let snapshots = vw ? [:] : await Self.readSnapshots(a, request: module.req, reply: module.resp,
                                                                         faults: dtc.faults, timeout: 1.5)
                    vagModules.append(VAGModuleResult(
                        req: module.req, resp: module.resp, vagAddress: module.vagAddress,
                        friendlyName: module.name, friendlyNameTR: module.nameTR,
                        systemName: VAGScan.text(systemName),
                        partNumber: VAGScan.text(outcome(.partNumber)),
                        software: VAGScan.text(outcome(.software)),
                        hardware: VAGScan.text(outcome(.hardware)),
                        vin: VAGScan.isZeroVIN(moduleVIN) ? nil : moduleVIN,
                        coding: VAGScan.coding(outcome(.coding)),
                        faults: dtc.faults, faultsRead: dtc.read, environments: environments,
                        snapshots: snapshots, vw: vw,
                        dtcMask: dtc.read ? dtcMask : nil, dtcRecords: dtc.read ? dtc.records : nil, dtcFormat: dtcFormat,
                        vinStored: moduleVIN.map { !VAGScan.isZeroVIN($0) },
                        supplier: Self.supplierText(outcome(.supplier)), serial: VAGScan.text(outcome(.serial))))
                    present += 1
                } catch is CancellationError {
                    break
                } catch {
                    // One late or garbled module is skipped (the adapter resynchronises itself); a run of
                    // failures means the link is gone, so stop rather than grind through the rest.
                    let m = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                    failures += 1
                    log.record(.error, "module \(module.req): \(m)")
                    if failures >= 5 {
                        log.record(.error, "module scan stopped: \(m)")
                        vagNote = m
                        break
                    }
                    continue
                }
                failures = 0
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

    /// F18A as text where the module sends text, else its hex code (some makes send a numeric supplier code).
    /// Fault snapshots (read-only 19 04 per fault, any make). One probe first, so a module that does not offer
    /// them costs one timeout rather than one per fault; the rest in a single exchange. At most 16 faults.
    static func readSnapshots(_ a: Elm327Adapter, request: String, reply: String, faults: [UDSFault],
                              timeout: TimeInterval) async -> [String: FaultSnapshot] {
        let withBytes: [(String, [UInt8])] = faults.prefix(16).compactMap { f in VAGTools.hexBytes(f.raw).map { (f.raw, $0) } }
        guard let first = withBytes.first,
              let probe = try? await a.scanModule(request: request, reply: reply,
                                                  reads: [FaultSnapshot.request(dtc: first.1)], timeout: timeout),
              let snap = FaultSnapshot.from(probe[0], dtc: first.1) else { return [:] }
        var out = [first.0: snap]
        let rest = Array(withBytes.dropFirst())
        if !rest.isEmpty, let more = try? await a.scanModule(request: request, reply: reply,
                                                             reads: rest.map { FaultSnapshot.request(dtc: $0.1) },
                                                             timeout: timeout) {
            for (i, f) in rest.enumerated() where i < more.count {
                if let s = FaultSnapshot.from(more[i], dtc: f.1) { out[f.0] = s }
            }
        }
        return out
    }

    static func supplierText(_ o: VAGScan.DIDOutcome) -> String? {
        guard case .positive(let b) = o, !b.isEmpty else { return nil }
        if b.allSatisfy({ ($0 >= 0x20 && $0 < 0x7F) || $0 == 0 }), let t = VAGScan.asciiField(b) { return t }
        return Bytes.hex(b)
    }

    /// The BMW / MINI scan over D-CAN (see `BMWScan`). First a quick presence sweep of every extended address
    /// (one read each, in batches so progress shows and Cancel works), then, for each module that answered,
    /// its identification DIDs and fault memory. Read-only: 22 and 19 only.
    private func runBMWScan(_ a: Elm327Adapter) {
        let all = BMWScan.addresses
        // The BMW catalogue (PSdZData) names each address for the series the car gives, else for the typed chassis
        // code (G20 -> S18A); without either the community table's typical role stays the label.
        let catalog = BMWCatalog.bundled
        UserDefaults.standard.removeObject(forKey: BMWCatalog.readSeriesKey)  // may be another car's
        vagProgress = (0, all.count)
        vagScanTask = Task { @MainActor in
            defer {
                pollPaused = false
                vagScanning = false
            }
            var present: [UInt8] = []
            var failures = 0
            // 1. Presence.
            var i = 0
            while i < all.count, !Task.isCancelled {
                let batch = Array(all[i..<min(i + 12, all.count)])
                do {
                    let found = try await a.sweepExtended(txID: "6F1", addresses: batch, probe: BMWScan.probe)
                    present += batch.filter { found[$0] != nil }
                    failures = 0
                } catch {
                    let m = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                    log.record(.error, "BMW sweep \(String(format: "%02X", batch[0]))…: \(m)")
                    failures += 1
                    if failures >= 3 { vagNote = m; break }
                    continue  // retry the same batch once the adapter is back
                }
                i += batch.count
                vagProgress = (i, all.count + present.count)
            }
            log.record(.info, "BMW sweep: \(present.count) module(s) at \(present.map { String(format: "%02X", $0) }.joined(separator: " "))")

            // The gateway's I-level names the series. A clone that loses multi-frame answers leaves it unread.
            if let catalog {
                for addr in BMWCatalog.gatewayAddresses where present.contains(addr) && !Task.isCancelled {
                    let hex = String(format: "%02X", addr)
                    guard let answers = try? await a.scanModule(request: "6F1:\(hex)", reply: "6\(hex):F1",
                                                                reads: [BMWCatalog.iLevelRequest], timeout: 1.0),
                          let p = answers[0].map(\.payload).first(where: { $0.starts(with: [0x62, 0x10, 0x0B]) }),
                          let read = BMWCatalog.series(fromILevels: Array(p.dropFirst(3)), known: Set(catalog.series.keys))
                    else { continue }
                    UserDefaults.standard.set(read, forKey: BMWCatalog.readSeriesKey)
                    log.record(.info, "BMW series from the car: \(read)")
                    break
                }
            }
            let series = BMWCatalog.currentSeries

            // 2. Identification and fault memory of each module found.
            let reads = BMWScan.DID.allCases.map(\.request) + [VAGScan.dtcRequest]
            for (n, addr) in present.enumerated() {
                if Task.isCancelled { break }
                vagProgress = (all.count + n, all.count + present.count)
                let hex = String(format: "%02X", addr)
                do {
                    let answers = try await a.scanModule(request: "6F1:\(hex)", reply: "6\(hex):F1",
                                                         reads: reads, timeout: 0.5)
                    var ident: [(did: BMWScan.DID, value: String)] = []
                    for (k, did) in BMWScan.DID.allCases.enumerated() {
                        if let v = BMWScan.ident(did, BMWScan.classify(answers[k], did: did)) { ident.append((did, v)) }
                    }
                    var dtcAnswer = answers[BMWScan.DID.allCases.count]
                    var dtcMask = "2D"
                    if VAGScan.refused(dtcAnswer), let all = try? await a.scanModule(
                        request: "6F1:\(hex)", reply: "6\(hex):F1", reads: [VAGScan.dtcRequestAll], timeout: 0.5) {
                        dtcAnswer = all[0]
                        dtcMask = "FF"
                    }
                    let dtc = BMWScan.faults(dtcAnswer)
                    let vinOutcome = BMWScan.classify(answers[BMWScan.DID.allCases.firstIndex(of: .vin)!], did: .vin)
                    var vinStored: Bool?
                    if case .positive(let bytes) = vinOutcome { vinStored = !VAGScan.isZeroVIN(VAGScan.asciiField(bytes)) }
                    let label = "BMW 0x\(hex)"
                    let catalogName = series.flatMap { catalog?.label(series: $0, address: Int(addr)) }
                    let snapshots = await Self.readSnapshots(a, request: "6F1:\(hex)", reply: "6\(hex):F1",
                                                             faults: dtc.faults, timeout: 0.5)
                    vagModules.append(VAGModuleResult(
                        req: "6F1:\(hex)", resp: "6\(hex):F1", vagAddress: nil,
                        friendlyName: catalogName ?? BMWScan.typicalName(addr, turkish: false) ?? label,
                        friendlyNameTR: catalogName ?? BMWScan.typicalName(addr, turkish: true) ?? label,
                        systemName: nil, partNumber: nil, software: nil, hardware: nil,
                        vin: ident.first { $0.did == .vin }?.value,
                        coding: .unsupported, faults: dtc.faults, faultsRead: dtc.read, snapshots: snapshots, vw: false,
                        bmw: BMWModuleInfo(address: addr, ident: ident, faultRecords: dtc.records),
                        dtcMask: dtc.read ? dtcMask : nil, dtcRecords: dtc.read ? dtc.records : nil,
                        vinStored: vinStored))
                } catch is CancellationError {
                    break
                } catch {
                    let m = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                    log.record(.error, "BMW module \(hex): \(m)")
                }
            }
            if !Task.isCancelled {
                vagProgress = (all.count + present.count, all.count + present.count)
                if vagNote == nil {
                    let faults = vagModules.reduce(0) { $0 + $1.faults.count }
                    vagNote = String(format: String(localized: "BMW_SCAN_SUMMARY"), all.count, vagModules.count, faults)
                }
            }
            log.record(.info, "BMW module scan: \(vagModules.count) module(s) read")
        }
    }

    /// Reads the learned signals again and again until stopped. Only `22 <DID>` is built here; signals that share a
    /// DID share its request, and a control unit's requests go out in one exchange.
    func watchSignals(_ signals: [LearnedSignal]) {
        guard let a = adapter, isLive, !vagScanning, !watchingSignals, !pollPaused, !signals.isEmpty else { return }
        watchingSignals = true
        signalNote = nil
        signalValues = [:]
        pollPaused = true
        let units = Dictionary(grouping: signals, by: \.ecu).sorted { $0.key < $1.key }.map(\.value)
        signalTask = Task { @MainActor in
            var failures = 0
            while !Task.isCancelled, isLive, failures < 3 {
                for unit in units where !Task.isCancelled {
                    let dids = Array(Set(unit.map(\.did))).sorted()
                    let reads = dids.map { [0x22, UInt8($0 >> 8), UInt8($0 & 0xFF)] }
                    do {
                        let answers = try await a.scanModule(request: unit[0].address.request, reply: unit[0].address.reply,
                                                             reads: reads, timeout: 0.5)
                        if Task.isCancelled { break }
                        failures = 0
                        for s in unit {
                            guard let i = dids.firstIndex(of: s.did) else { continue }
                            signalValues[s.id] = s.data(in: answers[i]).flatMap(s.decode.text)
                        }
                    } catch {
                        failures += 1
                        if !Task.isCancelled { signalNote = error.localizedDescription }
                    }
                }
                try? await Task.sleep(for: .milliseconds(300))
            }
            // Stopped from outside: `stopWatchingSignals` (or a new connection) has already reset the state.
            if !Task.isCancelled {
                watchingSignals = false
                pollPaused = false
            }
        }
    }

    func stopWatchingSignals() {
        guard watchingSignals else { return }
        signalTask?.cancel()
        signalTask = nil
        watchingSignals = false
        pollPaused = false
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
        pollPaused = true  // dedicate the adapter to the DTC read; live polling would compete for it
        Task {
            await readDTCsNow(a)
            pollPaused = false
            readingDtcs = false
        }
    }

    /// One read of every OBD fault-code kind, stored as a snapshot. Caller has paused the poll.
    private func readDTCsNow(_ a: Elm327Adapter) async {
            dtcError = nil
            var results: [String: DTCOutcome] = [:]
            var reads: [String: OBDFaultRead] = [:]
            var problems: [String] = []
            // ZEVonUDS has no permanent codes (no 19 55): not asked, not shown as "none".
            for kind in DTCKind.allCases where !(zev && kind == .permanent) {
                do {
                    // Each ECU answers for itself; every answer is kept under its ECU, and one that does
                    // not decode is reported rather than counted as "no codes" (see `OBDFaultRead`).
                    let read = OBD.faultRead(try await a.exchange([kind.mode]), kind: kind)
                    reads[kind.rawValue] = read
                    if read.undecodable {
                        results[kind.rawValue] = .failed(read.problemText)
                        problems.append("\(kind.title): \(read.problemText)")
                        log.record(.error, "\(kind.rawValue): no ECU's answer could be read (\(read.problemText))")
                    } else if read.answered.isEmpty {
                        results[kind.rawValue] = .noAnswer
                        log.record(.info, "\(kind.rawValue): no answer from the vehicle")
                    } else {
                        results[kind.rawValue] = .answered(read.codes)
                        if !read.problems.isEmpty { problems.append("\(kind.title): \(read.problemText)") }
                        log.record(.info, "\(kind.rawValue): \(read.answered.count) ECU(s) answered with \(read.codes.count) code(s)")
                    }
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
            dtcReads = reads
            dtcError = problems.isEmpty ? nil : problems.joined(separator: "\n")
            // One row per code per ECU that reported it.
            let stored = results.flatMap { kind, outcome -> [StoredDTC] in
                guard case .answered = outcome else { return [] }
                return (reads[kind]?.faults ?? []).map {
                    StoredDTC(code: $0.code, raw: $0.code, kind: kind, ecu: $0.ecu, statusByte: nil,
                              proto: identity["protocol"] ?? "OBD-II")
                }
            }
            // The kinds that actually answered, so a snapshot of nothing is not read later as a clean car.
            let answered = results.compactMap { k, v -> String? in
                if case .answered = v { return k } else { return nil }
            }
            try? store.recordDTCs(stored, kinds: answered, errors: problems, dataSource: "vehicle")
    }

    // MARK: - Pro-mode writes (coding / adaptation / any DID)

    @Published private(set) var writeJournal = WriteJournal()
    @Published var writingModule: String?

    enum WriteBlock: LocalizedError {
        case proOff, moving, speedUnknown, safetyAck(String), guardrail([String]), busy
        var errorDescription: String? {
            switch self {
            case .proOff: return String(localized: "WRITE_NEEDS_PRO")
            case .moving: return String(localized: "WRITE_STATIONARY")
            case .speedUnknown: return String(localized: "WRITE_SPEED_UNKNOWN")
            case .safetyAck(let system): return String(format: String(localized: "WRITE_SAFETY_ACK"), system)
            case .guardrail(let problems): return problems.joined(separator: "\n")
            case .busy: return String(localized: "WRITE_BUSY")
            }
        }
    }

    /// Writes one data identifier of a scanned module (Pro mode, stationary, confirmed on screen). The value it
    /// replaces is stored in the write journal before the write is sent, so it can be undone. A safety-relevant
    /// module (engine, gearbox, steering, brakes, airbag…) also needs the user's explicit acknowledgement; a VW
    /// coding that breaks a module's known consistency rules (MK60EC1 checksums / VIN bytes) is not sent.
    func writeModuleDID(_ m: VAGModuleResult, did: UInt16, value: [UInt8], expectOld: [UInt8]?, loginCode: UInt32?,
                        safetyAcknowledged: Bool, undoOf: UUID? = nil) async throws -> CodingWrite.Result {
        guard let a = adapter, isLive else { throw TransportError.failed(String(localized: "NOT_CONNECTED")) }
        guard proMode else { throw WriteBlock.proOff }
        guard writingModule == nil else { throw WriteBlock.busy }
        // Claimed before the first await: two taps must not both get past the speed check.
        writingModule = m.req
        defer { writingModule = nil }
        switch await standingStill(a) {
        case .stationary: break
        case .moving: throw WriteBlock.moving
        case .unknown: throw WriteBlock.speedUnknown
        }
        if let system = VAGTools.safetyCritical(m.req), !safetyAcknowledged { throw WriteBlock.safetyAck(system) }
        if did == CodingWrite.codingDID, m.vw, let old = expectOld {
            let problems = VAGTools.codingWriteGuard(vagAddress: m.vagAddress, oldHex: VAGTools.spaced(old),
                                                     newHex: VAGTools.spaced(value), vin: vin)
            if !problems.isEmpty { throw WriteBlock.guardrail(problems) }
        }
        let entryID = UUID()
        let base = WriteJournal.Entry(id: entryID, vin: vin, req: m.req, resp: m.resp, module: m.friendlyName,
                                      did: String(format: "%04X", Int(did)), oldHex: "", newHex: VAGTools.spaced(value),
                                      undoOf: undoOf)
        var begun: Bool { writeJournal.entries.contains { $0.id == entryID } }
        do {
            let result = try await a.writeDID(
                request: m.req, reply: m.resp, did: did, value: value, expectOld: expectOld, loginCode: loginCode,
                pro: proMode, confirmed: true,
                onBackup: { @MainActor old in
                    var e = base
                    e.oldHex = VAGTools.spaced(old)
                    try self.writeJournal.begin(e)
                })
            if begun { writeJournal.finish(entryID, verified: result.verified, outcome: result.verified ? .verified : .unverified) }
            log.record(result.verified || result.unchanged ? .info : .error,
                       String(format: "%@: DID %04X ", m.req, Int(did))
                       + (result.unchanged ? "already had this value" : result.verified ? "written and verified" : "written, read-back differs"))
            if result.verified, !result.unchanged, did == CodingWrite.codingDID,
               let i = vagModules.firstIndex(where: { $0.req == m.req }) {
                vagModules[i].coding = .bytes(VAGTools.spaced(value))
            }
            return result
        } catch {
            // What the journal says must be what is known: a module that refused did not change, a module
            // that never gave a final answer may have. Neither is recorded as the other.
            if begun {
                switch error as? CodingWrite.Refusal {
                case .writeRefused(.some): writeJournal.finish(entryID, verified: false, outcome: .refused)
                case .outcomeUnknown: writeJournal.finish(entryID, verified: false, outcome: .unknown)
                default: writeJournal.finish(entryID, verified: false, outcome: .unverified)
                }
            }
            log.record(.error, String(format: "%@: DID %04X not written: ", m.req, Int(did))
                       + ((error as? LocalizedError)?.errorDescription ?? error.localizedDescription))
            throw error
        }
    }

    /// Writes an entry's old value back (the module must still hold what the entry wrote).
    func undoWrite(_ entry: WriteJournal.Entry, module m: VAGModuleResult, loginCode: UInt32?,
                   safetyAcknowledged: Bool) async throws -> CodingWrite.Result {
        guard let did = UInt16(entry.did, radix: 16), let old = VAGTools.hexBytes(entry.oldHex),
              let new = VAGTools.hexBytes(entry.newHex) else { throw TransportError.failed("unreadable journal entry") }
        return try await writeModuleDID(m, did: did, value: old, expectOld: new, loginCode: loginCode,
                                        safetyAcknowledged: safetyAcknowledged, undoOf: entry.id)
    }

    // MARK: - Clearing fault codes

    /// Pro mode (Profile): widens what may be approved — module fault clearing here. Off by default.
    static let proModeKey = "proMode"
    var proMode: Bool { UserDefaults.standard.bool(forKey: Self.proModeKey) }

    @Published var clearingCodes = false
    @Published var clearNote: String?
    @Published var clearingModules: Set<String> = []

    /// Standing still as far as the last polled speed says. False when there is no recent speed reading:
    /// a speed that is not known is not a speed of zero. A write or a clear does not rely on this — it asks
    /// the car again (`standingStill`); this is for showing or hiding a control.
    var isStationary: Bool {
        let speed = readings.first { $0.key == "vehicle_speed" && $0.available }
        return Stationary.verdict(speed: speed?.value, takenAt: speed?.at).allowsWrites
    }

    /// Asks the car for its speed now (`01 0D`), immediately before something is written or cleared.
    private func standingStill(_ a: Elm327Adapter) async -> Stationary.Verdict {
        let verdict = (try? await a.exchange(Stationary.request)).map(Stationary.verdict) ?? .unknown
        if verdict != .stationary {
            log.record(.info, "speed check before a write: \(verdict == .unknown ? "the vehicle gave no speed" : "the vehicle is moving")")
        }
        return verdict
    }

    /// OBD Mode 04 on every ECU, after the user confirmed it on screen. The codes are read (and stored) just
    /// before and after, so what was cleared stays on record, as on the desktop. Stationary only.
    func clearOBDCodes() {
        guard let a = adapter, isLive, !clearingCodes, !readingDtcs else { return }
        clearingCodes = true
        readingDtcs = true
        pollPaused = true
        clearNote = nil
        Task {
            let standing = await standingStill(a)
            guard standing.allowsWrites else {
                clearNote = String(localized: standing == .unknown ? "CLEAR_SPEED_UNKNOWN" : "CLEAR_STOP_FIRST")
                pollPaused = false
                readingDtcs = false
                clearingCodes = false
                return
            }
            await readDTCsNow(a)
            do {
                let answers = try await a.clearEmissionCodes(confirmed: true)
                let ok = answers.filter { $0.payload.first == 0x44 }.count
                let engineRunning = answers.contains { $0.payload.count >= 3 && $0.payload[0] == 0x7F && $0.payload[2] == 0x22 }
                log.record(.info, "Mode 04: \(ok) of \(answers.count) ECU(s) confirmed the clear")
                if ok > 0 {
                    clearNote = String(format: String(localized: "CLEAR_DONE"), ok)
                } else {
                    clearNote = String(localized: engineRunning ? "CLEAR_ENGINE_RUNNING" : "CLEAR_NO_ANSWER")
                }
            } catch {
                clearNote = error.localizedDescription
                log.record(.error, "Mode 04 failed: \(error.localizedDescription)")
            }
            await readDTCsNow(a)
            pollPaused = false
            readingDtcs = false
            clearingCodes = false
        }
    }

    /// Every ISO 14229-1 identification DID (F180–F19F) a scanned module answers. Read-only: one exchange of
    /// `22 <DID>` requests holding the adapter. DIDs the module refuses or ignores are left out.
    func readModuleIdent(_ m: VAGModuleResult) async throws -> [UDSIdent.Entry] {
        guard let a = adapter, isLive else { throw TransportError.failed(String(localized: "NOT_CONNECTED")) }
        let dids = UDSIdent.dids.map(\.0)
        let answers = try await a.scanModule(request: m.req, reply: m.resp, reads: dids.map(UDSIdent.request),
                                             timeout: m.bmw != nil ? 0.5 : 1.0)
        return zip(dids, answers).compactMap { did, replies in
            UDSIdent.data(replies, did: did).map { UDSIdent.entry(did, $0) }
        }
    }

    /// One `22 <DID>` from a scanned module (read-only). Returns the data of a positive answer, or the refusal.
    enum DIDRead: Equatable {
        case value(UDSIdent.Entry)
        case refused(UInt8)
        case silent
    }

    func readModuleDID(_ m: VAGModuleResult, did: UInt16) async throws -> DIDRead {
        guard let a = adapter, isLive else { throw TransportError.failed(String(localized: "NOT_CONNECTED")) }
        let answers = try await a.scanModule(request: m.req, reply: m.resp, reads: [UDSIdent.request(did)],
                                             timeout: m.bmw != nil ? 0.5 : 1.5)
        if let data = UDSIdent.data(answers[0], did: did) { return .value(UDSIdent.entry(did, data)) }
        if let p = answers[0].map(\.payload).last(where: { $0.count >= 3 && $0[0] == 0x7F && $0[2] != 0x78 }) {
            return .refused(p[2])
        }
        return .silent
    }

    /// Clears the fault memory of the given scanned modules, one at a time (Pro mode, confirmed by the user), then
    /// reads each module's faults again so the list shows what came back.
    func clearModules(_ targets: [VAGModuleResult]) {
        guard let a = adapter, isLive, proMode, clearingModules.isEmpty, !vagScanning else { return }
        clearingModules = Set(targets.map(\.req))
        pollPaused = true
        clearNote = nil
        Task {
            let standing = await standingStill(a)
            guard standing.allowsWrites else {
                clearNote = String(localized: standing == .unknown ? "CLEAR_SPEED_UNKNOWN" : "CLEAR_STOP_FIRST")
                clearingModules = []
                pollPaused = false
                return
            }
            var cleared = 0
            for m in targets {
                defer { clearingModules.remove(m.req) }
                do {
                    switch try await a.clearModuleFaults(request: m.req, reply: m.resp, pro: proMode, confirmed: true) {
                    case .cleared:
                        cleared += 1
                        log.record(.info, "\(m.req): fault memory cleared")
                    case .refused(let nrc):
                        log.record(.error, "\(m.req): not cleared (\(OBD.nrcLabel(nrc)))")
                    case .unknown:
                        // Sent, and no final answer: not a refusal. The faults read below say what is there now.
                        log.record(.error, "\(m.req): the clear was sent but the module gave no final answer; "
                                   + "the outcome is unknown, see the fault list read again below")
                    }
                    // Read the faults again: what is still there (or set again at once) is shown.
                    let isBMW = m.bmw != nil
                    if let again = try? await a.scanModule(request: m.req, reply: m.resp, reads: [VAGScan.dtcRequest],
                                                           timeout: isBMW ? 0.5 : 2.0),
                       let i = vagModules.firstIndex(where: { $0.req == m.req }) {
                        let r = isBMW ? BMWScan.faults(again[0])
                            : VAGScan.faultsCounted(again[0], format: vagModules[i].dtcFormat)
                        vagModules[i].faults = r.faults
                        vagModules[i].faultsRead = r.read
                        vagModules[i].dtcRecords = r.read ? r.records : nil
                        vagModules[i].dtcMask = r.read ? "2D" : nil
                        vagModules[i].environments = vagModules[i].environments.filter { k, _ in r.faults.contains { $0.raw == k } }
                        vagModules[i].snapshots = vagModules[i].snapshots.filter { k, _ in r.faults.contains { $0.raw == k } }
                    }
                } catch {
                    log.record(.error, "\(m.req): clear failed: \(error.localizedDescription)")
                }
            }
            clearNote = String(format: String(localized: "CLEAR_MODULES_DONE"), cleared, targets.count)
            pollPaused = false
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
