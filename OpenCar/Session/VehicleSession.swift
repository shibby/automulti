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
    /// The ECU the readiness summary is from, and what every other ECU that answered reports.
    @Published private(set) var readinessECU: String?
    @Published private(set) var readinessOthers: [ReadinessRead.Entry] = []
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
        /// Nothing came back to Mode 0A while the stored / pending reads were answered: the vehicle does not
        /// offer permanent codes (SAE J1979: an ECU that does not support a service stays silent). Not an
        /// error of the read. Seen on the owner's Audi A3 8Y (2026-12-11).
        case notSupported

        /// What silence to a fault read means, given what the reads before it on this pass came to.
        static func silence(kind: DTCKind, earlier: [String: DTCOutcome]) -> DTCOutcome {
            guard kind == .permanent else { return .noAnswer }
            let heard = earlier.values.contains { if case .answered = $0 { return true } else { return false } }
            return heard ? .notSupported : .noAnswer
        }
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
    /// One car reads the same in every module: whenever the list changes, the codes of a module that did
    /// not state its DTC format are rendered like the other modules' (`ModuleFaultStyle`).
    @Published var vagModules: [VAGModuleResult] = [] {
        didSet { if let unified = ModuleFaultStyle.unified(vagModules) { vagModules = unified } }
    }
    @Published var vagScanning = false {
        // However a scan ends (finished, cancelled, failed), what it found is kept with the session.
        didSet { if oldValue, !vagScanning { recordModuleScan() } }
    }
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
    /// Read from the bundle when the first scan needs it, not when the session is created.
    /// Not private: a test hands in the catalogue it read from the source tree.
    lazy var vagCatalog = VAGCatalog.bundled()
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
    /// False only in tests: the vehicle is not entered in the garage and no session is stored, so a
    /// scripted car leaves nothing behind in the database of whoever runs the suite.
    var persists = true
    /// The vehicle this connection belongs to, recognised from what it reported.
    @Published var vehicle: VehicleRecord?

    private var adapter: Elm327Adapter? {
        // Backups taken, values read, refusals and approvals belong to one connection.
        didSet {
            guard adapter !== oldValue else { return }
            if let adapter { ops.attach(adapter) } else { ops.detach() }
        }
    }
    /// Backup mode, the named features and every write to a module (`CarOps`).
    private(set) lazy var ops: CarOps = {
        let ops = CarOps(log: log)
        ops.context = { [weak self] in
            guard let self else { return CarOps.Context() }
            return CarOps.Context(vin: self.vin, modelYear: self.vehicle?.modelYear ?? VehicleID.statedModelYear(self.vin),
                                  vehicleID: self.store.vehicleID, sessionID: self.store.sessionID,
                                  adapterName: self.identity["elm_version"], proMode: self.proMode,
                                  isVAG: self.vagApplicable && ScanFamily.of(vin: self.vin) == .vag,
                                  scan: self.vagScanning ? [] : self.vagModules, busyElsewhere: self.vagScanning || !self.clearingModules.isEmpty)
        }
        ops.setBusy = { [weak self] busy in self?.pollPaused = busy }
        ops.codingChanged = { [weak self] req, coding in
            guard let self, let i = self.vagModules.firstIndex(where: { $0.req.uppercased() == req }) else { return }
            self.vagModules[i].coding = .bytes(VAGTools.spaced(coding))
        }
        return ops
    }()
    private var loop: Task<Void, Never>?
    private var startedAt = Date()
    /// True from the tap on Connect until the contact was handed over for sharing (`finishSession`).
    private var contactOpen = false
    private var contactHost: String?
    /// Readings written to the store this session. What the review gate judges "it worked" by.
    private var samplesRead = 0
    private var values: [String: Reading] = [:]

    var isLive: Bool { phase == .live }

    /// The values the live cards show by default: everything read, less what belongs to another kind of
    /// engine than this car's (`LiveCards`). All of it stays under "all announced values" and is recorded.
    var cardReadings: [Reading] {
        let hidden = LiveCards.hidden(keys: readings.map(\.key), fuel: vehicleFacts.fuelType)
        return hidden.isEmpty ? readings : readings.filter { !hidden.contains($0.key) }
    }

    // MARK: - Connect

    func connect(ble device: BLEDevice) {
        start(stream: BLEStream(deviceID: device.id, label: device.name), what: device.name,
              again: { BLEStream(deviceID: device.id, label: device.name) })
    }

    func connect(host: String, port: UInt16) {
        start(stream: TCPStream(host: host, port: port), what: "\(host):\(port)", host: host,
              again: { TCPStream(host: host, port: port) })
    }

    /// A fresh link to the same adapter, for carrying a session on after the link dropped. Nil: a lost
    /// link ends the session (a test that does not script a second link).
    private var reopen: (() -> ByteStream)?
    private var minInterval = Elm327Adapter.defaultMinInterval
    /// How long and how often a lost link is tried again (`SessionResume`). A test shortens it.
    var resumePolicy = SessionResume.Policy()
    /// How many times this session went on after a lost link or a pause.
    @Published private(set) var resumes = 0
    /// The link is down and being tried again; the session is open.
    @Published private(set) var resuming = false
    /// When the lock screen paused the session (a link that does not work in the background).
    private var pausedAt: Date?
    /// A session is open: live, or between two links. While this holds the screen is kept on (if the
    /// person left that setting on).
    var isRecording: Bool { isLive || resuming }

    /// Starts a session on any byte stream. The two `connect` functions are the app's way in; a test
    /// hands over a scripted stream (and may shorten the pacing a scripted stream does not need).
    /// `again`: makes a new link to the same adapter (see `reopen`).
    func start(stream: ByteStream, what: String, minInterval: TimeInterval = Elm327Adapter.defaultMinInterval,
               host: String? = nil, again: (() -> ByteStream)? = nil) {
        guard phase == .idle || isFailed else { return }
        // A session paused by the lock screen and not continued ends here, before its log is cleared.
        finishSession(reason: "paused")
        contactHost = host
        pausedAt = nil
        resuming = false
        resumes = 0
        reopen = again
        self.minInterval = minInterval
        log.clear()
        log.startSpool()
        identity = [:]  // the last adapter's answers do not describe this one
        contactOpen = true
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
        readinessECU = nil
        readinessOthers = []
        readinessGroups = [:]
        readinessGroupNotes = [:]
        readingReadinessGroup = nil
        extendedData = [:]
        readingExtendedData = nil
        zev = false
        remembered = nil
        rememberedForOtherVehicle = false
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

        let a = Elm327Adapter(stream: stream, log: log, minInterval: minInterval)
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
        disconnect(reason: "background")
        phase = .failed(String(localized: "SUSPENDED_NOTE"))
    }

    /// The app left the screen (the phone locked, or another app came to the front).
    ///
    /// - A live session on a link that works in the background (Bluetooth LE): nothing is stopped. What
    ///   is buffered is written and the session gets a provisional end time, in case iOS ends the app.
    /// - A live session on a link iOS closes (Wi-Fi): the link is hung up properly, so the adapter is not
    ///   left with a half-open connection, and the session is kept open: `becameActive` carries it on.
    /// - Still connecting: as before, the attempt is given up (`suspend`).
    func enteredBackground() {
        guard isLive || isConnecting || resuming else { return }
        guard isLive, let a = adapter else {
            if resuming, reopen != nil {
                // Between two links already: keep the session, try again when the app is back.
                pause(note: String(localized: "PAUSED_NOTE"))
                return
            }
            suspend()
            return
        }
        switch SessionResume.onLock(linkRunsInBackground: a.linkRunsInBackground) {
        case .continues:
            log.record(.info, "the app left the screen: recording goes on over Bluetooth LE")
            checkpoint("ended in the background")
        case .pauses:
            guard reopen != nil else { suspend(); return }
            pause(note: String(localized: "PAUSED_NOTE"))
        }
    }

    private func pause(note: String) {
        log.record(.info, "the app left the screen: this link does not work in the background; the session is paused")
        checkpoint("paused")
        pausedAt = Date()
        resuming = false
        loop?.cancel()
        loop = nil
        let a = adapter
        adapter = nil
        phase = .failed(note)
        Task { await a?.disconnect() }
    }

    /// The app is on screen again: a session the lock screen paused goes on, if that was not long ago.
    func becameActive() {
        guard let at = pausedAt, isFailed else { return }
        pausedAt = nil
        guard resumePolicy.continues(pausedFor: Date().timeIntervalSince(at)), reopen != nil else {
            log.record(.info, "paused for longer than \(Int(resumePolicy.pauseWindow)) s: the session is ended")
            finishSession(reason: "paused")
            return
        }
        loop = Task { await self.pollAndResume(nil) }
    }

    var isConnecting: Bool {
        if case .connecting = phase { return true }
        return false
    }

    func disconnect(reason: String = "user") {
        finishSession(reason: reason)
        pausedAt = nil
        resuming = false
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
    /// finds nothing open and does nothing. A contact that never became a stored session (the adapter did not
    /// answer, no vehicle was found, the person gave up) is handed over too: those say what does not work.
    private func finishSession(failed: Bool = false, reason: String? = nil) {
        guard contactOpen else { return }
        contactOpen = false
        let stored = store.sessionID
        if stored != nil {
            store.end()
            ReviewPrompt.record(span: Date().timeIntervalSince(startedAt), samples: samplesRead, failed: failed)
        }
        DataSharing.shared.sessionEnded(shareCapture(id: stored ?? UUID().uuidString.lowercased(), reason: reason,
                                                     attempt: stored != nil ? nil : (isLive || samplesRead > 0 ? "not_stored" : "connect_failed")))
    }

    /// The session's in-memory part, as it stands now.
    private func shareCapture(id: String, reason: String?, attempt: String?) -> ShareCapture {
        log.spool?.sync()
        var capture = ShareCapture(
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
            moduleScanRan: vagScanRan,
            startedAt: startedAt,
            endReason: reason,
            host: contactHost,
            attempt: attempt,
            transport: contactHost == nil ? "ble" : "wifi")
        capture.trafficFile = log.spool?.name
        return capture
    }

    private var isTurkish: Bool { Locale.current.language.languageCode?.identifier == "tr" }

    private func recordModuleScan() {
        guard let id = store.sessionID, !vagModules.isEmpty else { return }
        SessionReadings.shared.add(ReadingBuilder.moduleScan(vagModules, at: Date(), tr: isTurkish), session: id)
    }

    /// The open stored session, if any: never shared from a checkpoint or from the database while it runs.
    var openSessionID: String? { store.sessionID }

    /// A provisional end and, with it, a copy of the in-memory part for sharing: if iOS ends the app before
    /// the session is finished (killed in the background after the link was lost or the phone locked),
    /// `finishSession` never runs, and the next launch shares the session from this copy (traffic and all).
    /// Seen on 2026-12-17: two Audi sessions ended this way and were never sent.
    private func checkpoint(_ reason: String) {
        store.checkpoint()
        guard let id = store.sessionID else { return }
        DataSharing.shared.checkpoint(shareCapture(id: id, reason: reason, attempt: nil))
    }

    // MARK: - Run

    private func run(_ a: Elm327Adapter) async {
        if Task.isCancelled { return }
        do {
            phase = .connecting(String(localized: "PHASE_WAKING"))
            try await a.openAdapter()
            // Given up meanwhile (the person disconnected, or the app left the screen): the phase is
            // theirs now, and this attempt must not write over it.
            if Task.isCancelled { return }
            identity = await a.currentIdentity()
            phase = .connecting(String(localized: "PHASE_LOOKING"))
            // The protocol this adapter's last vehicle used is tried first, unless the person chose one.
            let chosen = ProtocolDetect.chosen(UserDefaults.standard.string(forKey: ProtocolDetect.choiceKey))
            remembered = chosen == nil ? rememberedProtocol() : nil
            if let remembered { log.record(.info, "trying protocol \(remembered.protocolID) first: this adapter's last vehicle used it") }
            try await a.detectVehicle(chosen: chosen, remembered: remembered?.protocolID)
            if Task.isCancelled { return }
            identity = await a.currentIdentity()
            zev = await a.isZEV
            if zev { log.record(.info, "ZEVonUDS vehicle (SAE J1979-3): battery and drive values from the ZEV data identifiers") }

            phase = .connecting(String(localized: "PHASE_ASKING"))
            await discover(a)
            if Task.isCancelled { return }
            registerVehicle()
            loadBrandChoice()
            loadBrandIndex()
            phase = .live
            ops.surfaceInterruptedWrites()
        } catch {
            if Task.isCancelled { return }
            let message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            log.record(.error, message)
            finishSession(failed: true, reason: message)
            phase = .failed(message)
            await a.disconnect()
            adapter = nil
            return
        }
        await pollAndResume(a)
    }

    /// Polls; when the link is lost, tries to get it back and goes on in the same session; ends the
    /// session when that fails. `first` nil: begin with the reconnect (after a pause).
    private func pollAndResume(_ first: Elm327Adapter?) async {
        var current = first
        while !Task.isCancelled {
            if let a = current {
                await poll(a)
                if Task.isCancelled { return }
            }
            // The poll gives up when the link is gone (and has said why in `phase`).
            guard let next = await resume(lost: current) else {
                // It used to leave the session open, so a recording cut off this way had no end time; it
                // ends here like any other.
                if !Task.isCancelled { finishSession(reason: "link lost") }
                return
            }
            current = next
        }
    }

    /// A new link to the same adapter, and the same vehicle on it: the adapter to go on with, or nil when
    /// there is none within `resumePolicy.window` (the session is then ended by the caller).
    private func resume(lost old: Elm327Adapter?) async -> Elm327Adapter? {
        guard let reopen else { return nil }
        let message: String
        if case .failed(let m) = phase { message = m } else { message = String(localized: "LINK_LOST_NOTE") }
        await old?.disconnect()
        adapter = nil
        checkpoint("link lost")
        let lostAt = Date()
        resuming = true
        defer { resuming = false }
        log.record(.info, "the link is gone (\(message)); trying again for up to \(Int(resumePolicy.window)) s, the session stays open")
        var attempt = 0
        while let delay = resumePolicy.delay(attempt: attempt, elapsed: Date().timeIntervalSince(lostAt)) {
            phase = .connecting(String(localized: "PHASE_RESUMING"))
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            if Task.isCancelled { return nil }
            attempt += 1
            let a = Elm327Adapter(stream: reopen(), log: log, minInterval: minInterval)
            do {
                try await a.openAdapter()
                // The protocol the session runs on, and no other: no search.
                try await a.detectVehicle(chosen: ProtocolDetect.chosen(identity["protocol_id"]), remembered: nil)
                if Task.isCancelled { await a.disconnect(); return nil }
                let support = await Discovery.walk(service: 0x01) { try await a.exchange($0) }.support
                let vinNow = (try? await a.exchangeFirst([0x09, 0x02]))
                    .flatMap { try? OBD.vehicleInfoText($0.payload, infoType: 0x02) }
                    .flatMap { OBD.isPlausibleVin($0) ? $0 : nil }
                switch SessionResume.match(vinBefore: vin, vinNow: vinNow, supportBefore: pidSupport, supportNow: support) {
                case .same:
                    if Task.isCancelled { await a.disconnect(); return nil }
                    adapter = a
                    resumes += 1
                    log.record(.info, "the link is back after \(Int(Date().timeIntervalSince(lostAt).rounded())) s: the same session goes on")
                    phase = .live
                    ops.surfaceInterruptedWrites()
            ops.surfaceInterruptedWrites()
                    return a
                case .other:
                    log.record(.error, "another vehicle answers on this adapter: the session is ended")
                    await a.disconnect()
                    phase = .failed(message)
                    return nil
                case .unknown:
                    log.record(.info, "reconnect attempt \(attempt): the adapter answers, the vehicle does not yet")
                    await a.disconnect()
                }
            } catch {
                if Task.isCancelled { return nil }
                let m = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                log.record(.info, "reconnect attempt \(attempt): \(m)")
                await a.disconnect()
            }
        }
        if !Task.isCancelled { phase = .failed(message) }
        return nil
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
            let names = DataPackage.bundled.infoType(type)?.shownCounterNames ?? []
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
    /// The protocol to try first (`ProtocolMemory`): read from the sessions already recorded.
    private func rememberedProtocol() -> ProtocolMemory.Remembered? {
        guard persists, (try? Database.shared.open()) != nil else { return nil }
        return ProtocolMemory.pick(sessions: store.recentIdentities(), adapter: identity)
    }

    /// The protocol tried first was remembered for one vehicle and another one answered on it.
    @Published private(set) var rememberedForOtherVehicle = false
    private var remembered: ProtocolMemory.Remembered?

    private func registerVehicle() {
        guard persists else { return }
        do {
            try Database.shared.open()
            let (record, isNew) = try Garage.recognise(
                vin: vin, facts: vehicleFacts, ecus: Array(ecuNames.keys).sorted(), pids: fingerprintPids)
            vehicle = record
            if ProtocolMemory.otherVehicle(remembered, hit: identity["protocol_memory"] == "hit", vehicleID: record.id) {
                rememberedForOtherVehicle = true
                identity["protocol_memory_vehicle"] = "other"
                log.record(.info, "the vehicle connected is not the one the remembered protocol belongs to")
            }
            log.record(.info, isNew ? "new vehicle recorded: \(record.title)" : "known vehicle: \(record.title)")
            try store.begin(
                vehicleID: record.id, dataSource: "vehicle",
                transport: identity["transport"], proto: identity["protocol"], identity: identity)
            if let id = store.sessionID { log.spool?.rename(to: id) }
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
        // Classic OBD: tiers, the reading due longest first, and on CAN several PIDs per request.
        if !udsDialect {
            await pollClassic(a, order: order, groups: groups)
            return
        }
        // OBD on UDS: the hand-picked signals keep their cadence; the PIDs the data package adds share a
        // small budget per pass, and a PID that stays silent is asked less often (`PollScheduler`).
        let longTailKeys = Set(Signals.packOnly.map(\.key))
        var scheduler = PollScheduler(entries: order.map { request in
            let fields = groups[request] ?? []
            // On a ZEV the traction battery is the instrument: its PIDs are read about once a second
            // (`ZEVBattery`), not in the long tail where the package's other additions wait their turn.
            if zev, request[0] == 0x01, let pace = ZEVBattery.interval(pid: request[1]) {
                return PollScheduler.Entry(request: request, interval: pace, longTail: false)
            }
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
                            store.record(signal: item.key, value: item.value, ecu: ecu)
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
            // What counts against a PID here: the ECU said it does not have it (`DIDRead.refused`). Silence
            // (the ignition off) and a refusal about the moment make it asked less often, as on a classic
            // car, and never dropped; a busy ECU and a pass that was interrupted count as nothing at all.
            var refused = Set<[UInt8]>()
            var unanswered = Set<[UInt8]>()
            if udsDialect, !pollPaused {
                var byECU: [String: [UInt8]] = [:]
                for request in pass where request[0] == 0x01 {
                    guard let ecu = pidSupport.ecus(supporting: request[1]).first ?? udsResponders.first else { continue }
                    byECU[ecu, default: []].append(request[1])
                }
                for (ecu, pids) in byECU.sorted(by: { $0.key < $1.key }) {
                    let got = await a.readDIDsDetailed(pids.map { ObdOnUds.pidBase | UInt16($0) }, ecu: ecu)
                    if let lost = got.linkLost {
                        // As on a classic car: a link that is gone ends the session, it is not polled.
                        log.record(.error, lost)
                        phase = .failed(lost)
                        return
                    }
                    for pid in pids {
                        let did = ObdOnUds.pidBase | UInt16(pid)
                        if let data = got.data[did] {
                            prefetched[[0x01, pid]] = EcuResponse(source: ecu, payload: [0x41, pid] + data)
                        } else if got.busy {
                            continue
                        } else if got.refused.contains(did) {
                            refused.insert([0x01, pid])
                        } else {
                            unanswered.insert([0x01, pid])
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
                    if udsDialect, request[0] == 0x01 {
                        if refused.contains(request) {
                            // Three times "I do not have it" from the ECU: the car does not have it after all.
                            if scheduler.refused(request) {
                                log.record(.info, "\(Bytes.hex(ObdOnUds.request(request) ?? request)): refused \(scheduler.missLimit) times by an ECU that answers; not asked again on this connection")
                            }
                        } else if unanswered.contains(request) {
                            scheduler.missed(request)
                            if scheduler.misses(request) == scheduler.missLimit {
                                log.record(.info, "\(Bytes.hex(ObdOnUds.request(request) ?? request)): announced but not answered; asking less often")
                            }
                        }
                        continue
                    }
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
                        values[s.key] = Self.noted(Reading(
                            key: s.key, name: s.name, value: v, unit: s.unit, ecu: r.source, at: Date(),
                            label: Signals.label(s, v)), s, r.payload)
                        store.record(signal: s.key, value: v, ecu: r.source)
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

    /// A number that is the end of its PID's range gets a word beside it (`2 · fuel cut`,
    /// `Signals.rangeNote`). The stored sample is the number as read.
    nonisolated static func noted(_ reading: Reading, _ s: SignalDef, _ payload: [UInt8]) -> Reading {
        guard reading.label == nil, let pid = s.pid, let data = try? OBD.pidData(payload, pid: pid),
              let note = Signals.rangeNote(s, data: data) else { return reading }
        var out = reading
        out.label = "\(reading.display) · \(note)"
        return out
    }

    // MARK: - Classic live poll

    /// The live plan of a classic OBD car: each request with its interval and, for a Mode 01 PID, the
    /// ECU whose answer is shown (`SupportMap.choose`).
    nonisolated static func liveEntries(order: [[UInt8]], groups: [[UInt8]: [SignalDef]], support: SupportMap,
                            package: DataPackage = .bundled) -> [LiveScheduler.Entry] {
        order.map { request in
            if request[0] == 0x01 {
                let announced = support.ecus(supporting: request[1])
                let ecu = support.primary.flatMap { announced.contains($0) ? $0 : nil } ?? announced.first
                return LiveScheduler.Entry(request: request, interval: LiveTier.of(pid: request[1], package: package).interval, ecu: ecu)
            }
            // Mode 06 misfire counters: every few seconds, one monitor per request.
            return LiveScheduler.Entry(request: request, interval: (groups[request] ?? []).map(\.defaultInterval).min() ?? 5)
        }
    }

    /// Whether multi-PID requests were found to work on this connection (nil: not tried, or not CAN).
    @Published private(set) var multiPID: Bool?

    /// The poll of a classic OBD car (`LiveScheduler`): one request at a time, the reading that has been
    /// due longest first; on CAN up to six PIDs of one ECU in a request, after a probe with two has shown
    /// that the car and the adapter both handle it, and back to one PID per request when they do not.
    /// Every value is stored with the time its answer arrived.
    private func pollClassic(_ a: Elm327Adapter, order: [[UInt8]], groups: [[UInt8]: [SignalDef]]) async {
        let entries = Self.liveEntries(order: order, groups: groups, support: pidSupport)
        let ecuOf = Dictionary(entries.compactMap { e in e.ecu.map { (e.request, $0) } }, uniquingKeysWith: { first, _ in first })
        var scheduler = LiveScheduler(entries: entries, multiPID: await a.multiPIDPossible)
        // Data bytes of each PID as each ECU sends it, learnt from single answers: what a multi-PID answer
        // is walked with. The data package's length stands in for an ECU that was never heard alone.
        var lengths: [String: [UInt8: Int]] = [:]
        func length(_ ecu: String, _ pid: UInt8) -> Int? {
            lengths[ecu]?[pid] ?? DataPackage.bundled.pid(pid)?.bytes
        }
        multiPID = nil
        log.record(.info, "live plan: \(entries.count) requests; "
            + LiveTier.allCases.map { tier in "\(entries.filter { $0.request[0] == 0x01 && $0.interval == tier.interval }.count) PID(s) every \(tier.interval) s" }.joined(separator: ", "))

        enum Outcome { case answered, missed, linkLost }

        /// Decodes one request's answer into readings and samples stamped `at`. False when nothing decoded.
        func take(_ request: [UInt8], _ r: EcuResponse, at: Date) -> Bool {
            var decoded = false
            for s in groups[request] ?? [] {
                do {
                    var v = try Signals.decode(s, r.payload)
                    if let pid = s.pid, let o = scaling[r.source], let data = try? OBD.pidData(r.payload, pid: pid),
                       let scaled = o.value(pid: pid, key: s.key, data) {
                        v = scaled
                    }
                    values[s.key] = Self.noted(Reading(key: s.key, name: s.name, value: v, unit: s.unit, ecu: r.source, at: at,
                                                       label: Signals.label(s, v)), s, r.payload)
                    store.record(signal: s.key, value: v, ecu: r.source, at: at)
                    samplesRead += 1
                    decoded = true
                } catch {
                    // A field the ECU did not announce in its support byte is absent, not zero: nothing is
                    // recorded. One that was shown before now reads "–", never its last number and never 0.
                    if let old = values[s.key], old.ecu == r.source {
                        values[s.key] = Reading(key: s.key, name: s.name, value: .nan, unit: s.unit, ecu: r.source, at: at)
                    }
                }
            }
            return decoded
        }

        func noteMiss(_ request: [UInt8]) {
            scheduler.missed(request)
            if scheduler.misses(request) == scheduler.missLimit {
                log.record(.info, "\(Bytes.hex(request)): announced but not answered; asking less often until it answers again")
            }
        }

        /// One request alone.
        func single(_ request: [UInt8]) async -> Outcome {
            let answer: Elm327Adapter.LiveAnswer
            do {
                answer = try await a.readLive(request)
            } catch let e as ElmError {
                noteMiss(request)
                // An adapter error is about one request; a lost link arrives as TransportError below.
                if let m = e.adapterMessage { log.record(.error, "\(Bytes.hex(request)): \(m)") }
                return .missed
            } catch let e as TransportError {
                let m = e.errorDescription ?? "link failure"
                log.record(.error, m)
                phase = .failed(m)
                return .linkLost
            } catch {
                noteMiss(request)
                log.record(.error, "\(Bytes.hex(request)): \(error.localizedDescription)")
                return .missed
            }
            if request[0] == 0x01 {
                for r in answer.responses where r.payload.count > 2 && r.payload[0] == 0x41 && r.payload[1] == request[1] {
                    lengths[r.source, default: [:]][request[1]] = r.payload.count - 2
                }
            }
            // Several ECUs may answer one request. The value shown is from an ECU that announced this
            // identifier, not from whichever frame happened to arrive first.
            let support = request[0] == 0x06 ? midSupport : pidSupport
            guard let r = support.choose(answer.responses, for: request[1]), take(request, r, at: answer.at) else {
                // An answer nothing could be read from (a refusal, another PID) is a miss too.
                noteMiss(request)
                return .missed
            }
            // Only an answer from the ECU the entry belongs to teaches the length a group is walked with.
            let own = request[0] == 0x01 && r.source == ecuOf[request]
            scheduler.answered(request, length: own ? r.payload.count - 2 : nil)
            return .answered
        }

        /// Several Mode 01 PIDs of one ECU in one request.
        func group(_ batch: [[UInt8]]) async -> Outcome {
            let pids = batch.map { $0[1] }
            let probing = scheduler.capability == .unknown
            var responses: [EcuResponse] = []
            var at = Date()
            do {
                let answer = try await a.readLive(MultiPID.request(pids))
                responses = answer.responses
                at = answer.at
            } catch let e as TransportError {
                let m = e.errorDescription ?? "link failure"
                log.record(.error, m)
                phase = .failed(m)
                return .linkLost
            } catch {
                // Silence or an adapter error: nothing usable, judged below like an answer without PIDs.
                if let m = (error as? ElmError)?.adapterMessage { log.record(.error, "\(Bytes.hex(MultiPID.request(pids))): \(m)") }
            }
            let split = MultiPID.singles(responses, requested: pids, length: length)
            var missing: [[UInt8]] = []
            for request in batch {
                if let r = pidSupport.choose(split.byPID[request[1]] ?? [], for: request[1]), r.source == ecuOf[request],
                   take(request, r, at: at) {
                    scheduler.answeredInGroup(request)
                } else {
                    missing.append(request)
                }
            }
            readings = Signals.pollable.compactMap { values[$0.key] }
            if probing {
                let works = missing.isEmpty && split.complete
                scheduler.probed(works: works)
                multiPID = works
                identity["multi_pid"] = works ? "yes" : "no"
                log.record(.info, works
                    ? "several PIDs per request: the car and the adapter answer them (\(Bytes.hex(MultiPID.request(pids)))); up to \(MultiPID.maxPerRequest) per request from here on"
                    : "several PIDs per request: \(Bytes.hex(MultiPID.request(pids))) was not answered as asked; one PID per request on this connection")
            }
            if missing.isEmpty {
                scheduler.groupWorked()
                return .answered
            }
            if missing.count == batch.count {
                // Nothing from the ECU that was asked. One PID alone tells a silent car from a request the
                // car or the adapter cannot take.
                switch await single(batch[0]) {
                case .linkLost: return .linkLost
                case .missed:
                    for request in batch.dropFirst() { noteMiss(request) }
                    return .missed
                case .answered:
                    if scheduler.groupFailedButSingleAnswers() {
                        multiPID = false
                        identity["multi_pid"] = "no"
                        log.record(.info, "several PIDs per request stopped working while single PIDs answer; one PID per request from here on")
                    }
                    for request in batch.dropFirst() {
                        if await single(request) == .linkLost { return .linkLost }
                    }
                    return .answered
                }
            }
            // Some PIDs were left out of the answer: each is asked alone now, so no reading is lost, and
            // one that keeps being left out while it answers alone is asked alone from then on.
            scheduler.groupWorked()
            for request in missing {
                switch await single(request) {
                case .linkLost: return .linkLost
                case .answered:
                    if scheduler.leftOutButAnswersAlone(request) {
                        log.record(.info, "\(Bytes.hex(request)): left out of multi-PID answers; asked alone from here on")
                    }
                case .missed: break
                }
            }
            return .answered
        }

        while !Task.isCancelled {
            if pollPaused {
                try? await Task.sleep(nanoseconds: 100_000_000)
                continue
            }
            let batch = scheduler.next(at: Date())
            if batch.isEmpty {
                // Nothing is due: wait for the next reading, in short steps so a pause or a stop is seen.
                let wait = min(0.05, max(0.005, scheduler.nextDue()?.timeIntervalSinceNow ?? 0.05))
                try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
                continue
            }
            let outcome = batch.count == 1 ? await single(batch[0]) : await group(batch)
            if outcome == .linkLost || Task.isCancelled { return }
            readings = Signals.pollable.compactMap { values[$0.key] }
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
            let read = ReadinessRead(byECU: byECU)
            if let best = read.primaryECU {
                shown = best
                readiness = read.primary
                readinessECU = best
                readinessOthers = read.others
            }
        }
        if shown == nil, supportedPids.contains(0x01), let responses = try? await a.exchange([0x01, 0x01]) {
            let read = ReadinessRead(responses, pid: 0x01)
            shown = read.primaryECU
            readiness = read.primary?.adjusted(modelYear: modelYear)
            readinessECU = shown
            readinessOthers = read.others.map { .init(ecu: $0.ecu, status: $0.status.adjusted(modelYear: modelYear)) }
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


    // MARK: - ZEV battery

    /// The traction battery as the Live tab shows it on a ZEV (`ZEVBattery`): the vehicle's own readings in
    /// a fixed order, plus pack power worked out from voltage × current. Empty on any other vehicle.
    var battery: [Reading] {
        guard zev else { return [] }
        let byKey = Dictionary(readings.map { ($0.key, $0) }, uniquingKeysWith: { a, _ in a })
        let socKey = Signals.pollable.first { $0.pid == 0x5B }?.key ?? "hybrid_battery_life"
        let present = Set(byKey.filter { !$0.value.value.isNaN }.keys)
        let source = ZEVBattery.powerSource(present: present, socKey: socKey)
        return ZEVBattery.layout(present: present, socKey: socKey).compactMap { slot, key in
            if slot == .power {
                guard let source, let v = byKey[source.voltage], let i = byKey[source.current] else { return nil }
                return Reading(key: key, name: String(localized: "ZEV_PACK_POWER"),
                               value: ZEVBattery.powerKW(voltage: v.value, current: i.value), unit: "kW",
                               ecu: v.ecu, at: max(v.at, i.at))
            }
            guard let r = byKey[key] else { return nil }
            // PID 5B is named for hybrids; on an electric vehicle it is the state of charge.
            return slot == .stateOfCharge
                ? Reading(key: r.key, name: String(localized: "ZEV_STATE_OF_CHARGE"), value: r.value, unit: r.unit, ecu: r.ecu, at: r.at)
                : r
        }
    }

    // MARK: - OBD on UDS: readiness group detail and extended data (on demand)

    /// The fault codes behind a readiness group, by monitor key (`MON_CATALYST`), as last read.
    @Published private(set) var readinessGroups: [String: ObdOnUds.ReadinessGroup] = [:]
    /// Why a group has no detail (the ECU refused, or did not answer), by monitor key.
    @Published private(set) var readinessGroupNotes: [String: String] = [:]
    @Published private(set) var readingReadinessGroup: String?
    /// The extended data records of a fault code, by `extendedDataKey`, as last read. Empty = none held.
    @Published private(set) var extendedData: [String: [ObdOnUds.ExtendedRecord]] = [:]
    @Published private(set) var readingExtendedData: String?

    /// `19 56` and `19 06` exist on SAE J1979-2 vehicles only; a ZEV (J1979-3) has no readiness groups.
    var udsDetailAvailable: Bool { identity["obd_dialect"] == "obd_on_uds" && !zev }

    /// Whether the monitor's row can be opened: an OBD-on-UDS car, and a group the standard numbers.
    func readinessGroupAvailable(_ key: String) -> Bool {
        udsDetailAvailable && readinessECU != nil && ObdOnUds.readinessGroups[key] != nil
    }

    /// `19 56 33 <RGID>` to the ECU the readiness summary is from: which fault codes make up the group
    /// and which of them have not run yet. A read; asked only when the row is opened.
    func readReadinessGroup(_ key: String) {
        guard let a = adapter, isLive, readingReadinessGroup == nil, readinessGroupAvailable(key),
              let rgid = ObdOnUds.readinessGroups[key], let ecu = readinessECU else { return }
        readingReadinessGroup = key
        pollPaused = true
        Task {
            let request = ObdOnUds.readinessGroupRequest(rgid)
            do {
                let answers = try await a.readUDS(request, ecu: ecu)
                if let group = answers.lazy.compactMap({ ObdOnUds.readinessGroup($0.payload, key: key, rgid: rgid, ecu: ecu) }).first {
                    readinessGroups[key] = group
                    readinessGroupNotes[key] = nil
                    log.record(.info, "readiness group \(Bytes.hx(Int(rgid))) from \(ecu): \(group.codes.count) code(s), \(group.waiting.count) not run yet")
                } else if let refusal = answers.first(where: { $0.payload.count >= 3 && $0.payload[0] == 0x7F }) {
                    readinessGroupNotes[key] = OBD.nrcLabel(refusal.payload[2])
                } else {
                    readinessGroupNotes[key] = String(localized: "READINESS_GROUP_NO_ANSWER")
                }
            } catch {
                readinessGroupNotes[key] = (error as? LocalizedError)?.errorDescription ?? String(localized: "READINESS_GROUP_NO_ANSWER")
            }
            pollPaused = false
            readingReadinessGroup = nil
        }
    }

    static func extendedDataKey(_ fault: OBDFault) -> String { "\(fault.ecu) \(fault.raw ?? fault.code)" }

    /// Whether a fault's extended data can be asked for: an OBD-on-UDS car and a code read with its three bytes.
    func extendedDataAvailable(_ fault: OBDFault) -> Bool {
        udsDetailAvailable && fault.raw.flatMap(Bytes.fromHex)?.count == 3
    }

    /// `19 06 <DTC> <record>` for the regulated records 90–93 of one fault code, from the ECU that reported
    /// it. A record the ECU does not hold is refused (NRC 31) and simply left out.
    func readExtendedData(_ fault: OBDFault) {
        guard let a = adapter, isLive, readingExtendedData == nil, extendedDataAvailable(fault),
              let dtc = fault.raw.flatMap(Bytes.fromHex) else { return }
        let key = Self.extendedDataKey(fault)
        readingExtendedData = key
        pollPaused = true
        Task {
            var records: [ObdOnUds.ExtendedRecord] = []
            for number in ObdOnUds.extendedRecords {
                if Task.isCancelled || !isLive { break }
                guard let request = ObdOnUds.extendedDataRequest(dtc, record: number),
                      let answers = try? await a.readUDS(request, ecu: fault.ecu) else { continue }
                if let record = answers.lazy.compactMap({
                    ObdOnUds.extendedRecord($0.payload, record: number, format: fault.format ?? DataDecode.dtcFormatJ2012)
                }).first {
                    records.append(record)
                }
            }
            extendedData[key] = records
            log.record(.info, "extended data of \(fault.fullCode) from \(fault.ecu): \(records.count) record(s)")
            pollPaused = false
            readingExtendedData = nil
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
    /// `record`: whether the run goes into the session's readings as a `brand_read`. The clutch card records
    /// its own `clutch_health` reading from the same answers, so it passes false: one read, one reading.
    func readBrandRows(_ module: BrandModule, keys: [String], record: Bool = true) {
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
            // Only the rows this run asked: `result` also holds earlier runs' answers, and the rows skipped,
            // left for later or cancelled here would otherwise be recorded again under this run's time.
            let notAsked = Set(left)
            let ran = Set(plan.ecus.flatMap { $0.steps + $0.extendedSteps }.map(\.parameter)).subtracting(notAsked)
            if record, let id = store.sessionID, !ran.isEmpty {
                SessionReadings.shared.add(ReadingBuilder.brand(module, outcomes: result.outcomes,
                                                                keys: keys.filter(ran.contains),
                                                                at: Date(), tr: isTurkish), session: id)
            }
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
        // What earlier scans of this session read stays: this scan is merged into it, address by address.
        vagNote = nil
        pollPaused = true
        if ScanFamily.of(vin: vin) == .bmw, !is29Bit {
            runBMWScan(a)
            return
        }

        // Identity (F187/F189/F191/F190/F197) and 19 02 are ISO 14229 standard: any make can be read. A VW-group car
        // also gets its catalogue, the gateway list, coding and the fault environment.
        let vw = !vagOtherMake && !is29Bit
        // A Renault or Dacia: after the generic addresses, the package's id pairs that scan walks past.
        let renault = !vw && RenaultECUs.applies(vin: vin) ? RenaultECUs.extra(headerLen: is29Bit ? 8 : 3) : []
        let renaultPairs = Set(renault.map { "\($0.req)>\($0.resp)" })
        let catalogue = !vw ? VAGCatalog.generic(headerLen: is29Bit ? 8 : 3) + renault
                            : (sweep ? VAGCatalog.sweep() : vagCatalog.modules)
        if !renault.isEmpty { log.record(.info, "Renault / Dacia: \(renault.count) more request / reply pairs from the data package") }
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
            var present = 0
            var failures = 0
            var stopped = false
            var answered: [String] = []
            var silent: [String] = []

            /// Everything after the probe: the module's answers into a result, and the fault detail reads.
            @MainActor func record(_ module: VAGModule, systemName: VAGScan.DIDOutcome, answers: [[EcuResponse]]) async {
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
                vagModules.record(VAGModuleResult(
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
                answered.append(module.req)
            }

            /// A module that refuses identity reads altogether (`7F 22 11`) is still a module: on an Audi A3 8Y
            /// the engine answers that on the OBD port, and it is where a drivetrain warning is stored. So
            /// its fault memory is asked for (19 01, 19 02, read-only like the rest) and it is recorded only
            /// when it answers that, so an address that refuses everything stays out of the list.
            let faultsOnlyReads = [UDS.formatRequest, VAGScan.dtcRequest]

            /// What to ask an address that the identity probe says is not a module. Only an explicit refusal
            /// gets the fault-memory read: silence means nothing is there, and asking anyway would put two
            /// more requests on every empty address of the sweep.
            @Sendable func whenIdentityRefused(_ probe: [EcuResponse]) -> [[UInt8]] {
                VAGScan.identityRefused(probe) ? faultsOnlyReads : []
            }

            /// Records what `whenIdentityRefused` brought back, in the set-up the probe already paid for.
            @MainActor func recordFaultsOnly(_ module: VAGModule, got: [[EcuResponse]], sameSetup: Bool) async -> Bool {
                guard got.count == faultsOnlyReads.count, VAGScan.faultMemoryAnswered(got[1]) else { return false }
                log.record(.info, "\(module.req): identity refused (service not supported), fault memory read "
                                  + (sameSetup ? "in the same set-up" : "on its own"))
                await record(module, systemName: .silent,
                             answers: Array(repeating: [], count: bodyDIDs.count) + got)
                return true
            }

            /// The slow pass's own version: it probes in a call of its own, so a refusal found there costs a
            /// second set-up. It is reached only by an address that stayed silent under the quick wait and
            /// then refused under the long one, which is rare; the quick pass pays nothing for this.
            @MainActor func faultsOnly(_ module: VAGModule, probe: [EcuResponse]) async -> Bool {
                guard VAGScan.identityRefused(probe),
                      let got = try? await a.scanModule(request: module.req, reply: module.resp,
                                                        reads: faultsOnlyReads, timeout: 2.0)
                else { return false }
                return await recordFaultsOnly(module, got: got, sameSetup: false)
            }

            /// One address. `quick`: the probe and the reads in one set-up, under the adapter's default
            /// wait (`VAGScan.quickWait`). Otherwise a probe with `probeTimeout`, then the reads under the
            /// long wait, as before. False when the module did not answer; nil when the scan must stop.
            @MainActor func scan(_ module: VAGModule, quick: Bool, probeTimeout: TimeInterval) async -> Bool? {
                do {
                    if quick {
                        let got = try await a.scanModule(
                            request: module.req, reply: module.resp, probe: VAGScan.DID.systemName.request,
                            isPresent: { VAGScan.isPresent(VAGScan.classify($0, did: .systemName)) },
                            reads: reads, timeout: VAGScan.quickWait, restore: false,
                            whenAbsent: whenIdentityRefused)
                        // An answer that is not a module's (the engine's "service not supported" on the
                        // OBD port) is an answer: only silence is asked again under the long wait.
                        guard let answers = got.reads else {
                            failures = 0
                            if let extra = got.absent { _ = await recordFaultsOnly(module, got: extra, sameSetup: true) }
                            return !got.probe.isEmpty
                        }
                        await record(module, systemName: VAGScan.classify(got.probe, did: .systemName), answers: answers)
                    } else {
                        // A cheap one-request probe. A sweep across empty addresses gets a short timeout; the
                        // catalogue's known modules are given longer, because a present module may be slow.
                        let probe = try await a.scanModule(
                            request: module.req, reply: module.resp,
                            reads: [VAGScan.DID.systemName.request], timeout: probeTimeout)
                        let systemName = VAGScan.classify(probe[0], did: .systemName)
                        guard renaultPairs.contains("\(module.req)>\(module.resp)")
                                ? RenaultECUs.isPresent(probe[0]) : VAGScan.isPresent(systemName) else {
                            failures = 0
                            return await faultsOnly(module, probe: probe[0])
                        }
                        let answers = try await a.scanModule(
                            request: module.req, reply: module.resp, reads: reads, timeout: 2.0)
                        await record(module, systemName: systemName, answers: answers)
                    }
                    failures = 0
                    return true
                } catch is CancellationError {
                    return nil
                } catch {
                    // One late or garbled module is skipped (the adapter resynchronises itself); a run of
                    // failures means the link is gone, so stop rather than grind through the rest.
                    let m = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                    failures += 1
                    log.record(.error, "module \(module.req): \(m)")
                    if failures >= 5 {
                        log.record(.error, "module scan stopped: \(m)")
                        vagNote = m
                        return nil
                    }
                    return false
                }
            }

            var total = catalogue.count
            var done = 0
            /// Walks `list`; returns the addresses that stayed silent.
            @MainActor func walk(_ list: [VAGModule], quick: Bool, probeTimeout: TimeInterval) async -> [VAGModule] {
                var quiet: [VAGModule] = []
                for module in list {
                    if Task.isCancelled || stopped { break }
                    vagProgress = (done, total)
                    switch await scan(module, quick: quick, probeTimeout: probeTimeout) {
                    case .some(true): break
                    case .some(false): quiet.append(module)
                    case .none: stopped = true
                    }
                    done += 1
                }
                return quiet
            }

            if vw, !sweep {
                // The catalogue's addresses are always asked: the gateway's list is added to them, it never
                // takes their place (its reading is not verified, see `VAGGateway`). Order: every catalogue
                // address under the short wait; those that stayed silent once more under the long one; the
                // ids only the list names last, under the short wait.
                let raw = (try? await a.scanModule(request: VAGGateway.request, reply: VAGGateway.reply,
                                                   reads: VAGGateway.listDIDs.map(\.request),
                                                   timeout: VAGScan.quickWait)).flatMap(VAGGateway.rawList)
                let listed = raw.map(VAGGateway.decode)
                let plan = VAGGateway.scanPlan(listed: listed, catalog: known)
                total = plan.catalogue.count + plan.listedOnly.count
                if let raw, let listed {
                    log.record(.info, "gateway list (bit n read as request id 710 + n; supported by one car): \(Bytes.hex(raw)); as request ids: "
                        + listed.map { String(format: "%03X", $0) }.joined(separator: " ")
                        + "; \(plan.listedOnly.count) of them are not in the catalogue and are asked last")
                }
                let quiet = await walk(plan.catalogue, quick: true, probeTimeout: VAGScan.quickWait)
                total += quiet.count
                let stillQuiet = await walk(quiet, quick: false, probeTimeout: 1.5)
                let unlisted = await walk(plan.listedOnly, quick: true, probeTimeout: VAGScan.quickWait)
                silent = (stillQuiet + unlisted).map(\.req)
                await a.endModuleScan()
                if let listed {
                    let names = Set(listed.map { String(format: "%03X", $0) })
                    log.record(.info, "gateway list against the scan: \(answered.filter { names.contains($0) }.count) of the "
                        + "\(answered.count) modules that answered are listed; \(silent.filter { names.contains($0) }.count) listed ids are silent")
                }
            } else {
                silent = await walk(catalogue, quick: false, probeTimeout: wide ? 0.6 : 1.5).map(\.req)
            }
            if !Task.isCancelled {
                vagProgress = (total, total)
                if vagNote == nil {
                    vagNote = String(format: String(localized: "VAG_SCAN_SUMMARY"), total, present)
                }
            }
            log.record(.info, "VAG module scan: \(present) module(s) answered of \(done) addresses"
                + (answered.count <= 40 ? " (\(answered.joined(separator: " ")))" : ""))
            if vw, !silent.isEmpty { log.record(.info, "silent addresses: \(silent.joined(separator: " "))") }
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
            // This scan's own counts: `vagModules` may also hold an earlier scan's modules.
            var read = 0
            var faultCount = 0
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
                    vagModules.record(VAGModuleResult(
                        req: "6F1:\(hex)", resp: "6\(hex):F1", vagAddress: nil,
                        friendlyName: catalogName ?? BMWScan.typicalName(addr, turkish: false) ?? label,
                        friendlyNameTR: catalogName ?? BMWScan.typicalName(addr, turkish: true) ?? label,
                        systemName: nil, partNumber: nil, software: nil, hardware: nil,
                        vin: ident.first { $0.did == .vin }?.value,
                        coding: .unsupported, faults: dtc.faults, faultsRead: dtc.read, snapshots: snapshots, vw: false,
                        bmw: BMWModuleInfo(address: addr, ident: ident, faultRecords: dtc.records),
                        dtcMask: dtc.read ? dtcMask : nil, dtcRecords: dtc.read ? dtc.records : nil,
                        vinStored: vinStored))
                    read += 1
                    faultCount += dtc.faults.count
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
                    vagNote = String(format: String(localized: "BMW_SCAN_SUMMARY"), all.count, read, faultCount)
                }
            }
            log.record(.info, "BMW module scan: \(read) module(s) read")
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
            // K-line and J1850 answers carry no count byte (AUD-37).
            let can = await a.isCAN
            let uds = await a.dialect == .obdOnUds
            let responders = await a.udsResponders
            // ZEVonUDS has no permanent codes (no 19 55): not asked, not shown as "none".
            for kind in DTCKind.allCases where !(zev && kind == .permanent) {
                do {
                    // Each ECU answers for itself; every answer is kept under its ECU, and one that does
                    // not decode is reported rather than counted as "no codes" (see `OBDFaultRead`).
                    let read: OBDFaultRead
                    if uds, let wire = ObdOnUds.request([kind.mode]) {
                        // J1979-2 / -3: asked of each ECU on its own id and read as UDS, so the failure
                        // type, the status and the DTC format are kept (a J1939-format code is not J2012).
                        var raw: [EcuResponse] = []
                        for ecu in responders { raw += (try? await a.readUDS(wire, ecu: ecu)) ?? [] }
                        if raw.isEmpty { throw ElmError.noData("no answer to \(Bytes.hex(wire))") }
                        read = ObdOnUds.faultRead(raw, kind: kind)
                    } else {
                        read = OBD.faultRead(try await a.exchange([kind.mode]), kind: kind, can: can)
                    }
                    reads[kind.rawValue] = read
                    if read.undecodable {
                        results[kind.rawValue] = .failed(read.problemText)
                        problems.append("\(kind.title): \(read.problemText)")
                        log.record(.error, "\(kind.rawValue): no ECU's answer could be read (\(read.problemText))")
                    } else if read.answered.isEmpty {
                        let outcome = DTCOutcome.silence(kind: kind, earlier: results)
                        results[kind.rawValue] = outcome
                        log.record(.info, outcome == .notSupported ? "permanent: no ECU supports Mode 0A" : "\(kind.rawValue): no answer from the vehicle")
                    } else {
                        results[kind.rawValue] = .answered(read.codes)
                        if !read.problems.isEmpty { problems.append("\(kind.title): \(read.problemText)") }
                        log.record(.info, "\(kind.rawValue): \(read.answered.count) ECU(s) answered with \(read.codes.count) code(s)")
                    }
                } catch let e as ElmError {
                    if case .noData = e {
                        // The request went out and nothing came back. Not the same as a zero count.
                        let outcome = DTCOutcome.silence(kind: kind, earlier: results)
                        results[kind.rawValue] = outcome
                        log.record(.info, outcome == .notSupported ? "permanent: no ECU supports Mode 0A" : "\(kind.rawValue): no answer from the vehicle")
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
                    StoredDTC(code: $0.fullCode, raw: $0.raw ?? $0.code, kind: kind, ecu: $0.ecu, statusByte: $0.status,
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

    // Every write to a module — a value typed in under "Advanced", a named feature, a restore, an undo — is
    // prepared and run by `ops` (`CarOps`): one listed, single-use approval, the backup gate, the journal.
    // There is no other write path to a module's data in this app.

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
        let entries = zip(dids, answers).compactMap { did, replies in
            UDSIdent.data(replies, did: did).map { UDSIdent.entry(did, $0) }
        }
        // Kept with the module, so it is shared with the session and not only shown. Not when the connection
        // changed while the answers were coming in: the list then belongs to another car.
        if !entries.isEmpty, adapter === a, let i = vagModules.firstIndex(where: { $0.req == m.req && $0.resp == m.resp }) {
            vagModules[i].identification = entries
        }
        return entries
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
