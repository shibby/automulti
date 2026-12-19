import SwiftUI

/// Loads the garage once and keeps it current. Shared by the home screen and the reports tab so the two
/// never disagree about what is stored.
@MainActor
final class GarageList: ObservableObject {
    @Published var vehicles: [VehicleRecord] = []
    @Published var summaries: [String: VehicleSummary] = [:]

    func reload() {
        try? Database.shared.open()
        vehicles = (try? Garage.all()) ?? []
        summaries = (try? ReportBuilder.summaries()) ?? [:]
    }
}

/// The vehicles this phone has met, on the home screen. Nobody added them: each one is here because a car
/// answered, so the list is a record of what was actually connected to. It is informational — reports are
/// a tab of their own.
struct VehicleListSection: View {
    @ObservedObject var garage: GarageList

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.row) {
            if !garage.vehicles.isEmpty {
                SectionHeader(title: "vehicles", count: garage.vehicles.count)
                Panel(inset: false) {
                    VStack(spacing: 0) {
                        ForEach(garage.vehicles) { v in
                            NavigationLink { VehicleDetailView(vehicle: v) } label: {
                                VehicleRow(vehicle: v,
                                           subtitle: Subtitles.lastConnected(v),
                                           showsChevron: true)
                            }
                            .buttonStyle(.plain)
                            if v.id != garage.vehicles.last?.id { Hairline() }
                        }
                    }
                }
            }
        }
    }
}

struct VehicleRow: View {
    let vehicle: VehicleRecord
    /// Said by the list, not by the row: on the home screen this is when it was last connected, in reports
    /// it is what has been stored. A bare date would mean neither.
    let subtitle: String
    var showsChevron = false

    var body: some View {
        HStack(spacing: 12) {
            StatusLED(color: vehicle.vin != nil ? Theme.verified : Theme.inkTertiary,
                      lit: vehicle.vin != nil)
            VStack(alignment: .leading, spacing: 3) {
                // A vehicle's name is a name, not a measurement, even when we derived it from the VIN.
                Text(vehicle.title)
                    .font(.text(.subheadline, .semibold))
                    .foregroundStyle(Theme.ink)
                    .lineLimit(1)
                Text(subtitle)
                    .font(.text(.footnote))
                    .foregroundStyle(Theme.inkTertiary)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            if showsChevron {
                Image(systemName: "chevron.right")
                    .font(.text(.footnote, .semibold))
                    .foregroundStyle(Theme.inkTertiary)
            }
        }
        .padding(.horizontal, Theme.page)
        .padding(.vertical, 11)
        .frame(minHeight: Theme.tapTarget)
        .contentShape(Rectangle())
    }
}

// MARK: - Reports tab

/// Reports are of visits, not of cars. Plug in on Thursday and again on Sunday and that is two reports,
/// each a record of what was read while connected — which is what gets handed to someone who asks what you
/// measured. The whole history of a car is a different document, and it lives on that car's own screen.
struct ReportsTab: View {
    @State private var items: [ReportListItem] = []

    var body: some View {
        // No NavigationStack of its own: MainTabs supplies it, the way it does for the garage.
        //
        // Known artifact on this tab, and not ours: a second tab bar is drawn faintly a couple of
        // hundred points up the screen. Replacing this whole screen with `Color(Theme.base)` and a
        // `Text("PROBE")` reproduces it unchanged, so nothing below is the cause — and nothing below
        // fixed it either (List or ScrollView, header as an inset or as a stacked sibling, content
        // padded out to fill the viewport). It is a TabView bug on this runtime. Left alone on
        // purpose: work around it only once it is seen on a real phone.
        VStack(spacing: 0) {
            ScreenHeader(title: "Reports",
                         detail: items.isEmpty ? nil : "\(items.count)")
            if items.isEmpty {
                VStack(spacing: 14) {
                    Image(systemName: "doc.plaintext")
                        .font(.text(.largeTitle))
                        .foregroundStyle(Theme.inkTertiary)
                    Text("REPORTS_EMPTY")
                        .font(.text(.subheadline))
                        .foregroundStyle(Theme.inkSecondary)
                        .multilineTextAlignment(.center)
                }
                .padding(.horizontal, 44)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScreenScroll {
                    Panel(inset: false) {
                        VStack(spacing: 0) {
                            ForEach(items) { item in
                                NavigationLink {
                                    // The bar says which car, the heading inside says when: printing
                                    // the date in both put the same line on screen twice.
                                    ReportView(source: .session(item.id),
                                               title: item.vehicleTitle)
                                } label: {
                                    SessionReportRow(item: item)
                                }
                                .buttonStyle(.plain)
                                if item.id != items.last?.id { Rule() }
                            }
                        }
                    }
                    .padding(.vertical, 16)
                }
            }
        }
        .background(Theme.base)
        .task { reload() }
        .toolbar(.hidden, for: .navigationBar)
    }

    private func reload() {
        try? Database.shared.open()
        items = (try? ReportBuilder.reportList()) ?? []
    }

    private func stamp(_ t: Double) -> String {
        let f = DateFormatter()
        f.dateFormat = "d MMM yyyy HH:mm"
        return f.string(from: Date(timeIntervalSince1970: t))
    }
}

/// The date leads, because in a list of reports the one thing that tells them apart is when each was taken.
/// The car is the second line: you usually know which car, you are looking for which visit.
struct SessionReportRow: View {
    let item: ReportListItem

    var body: some View {
        HStack(spacing: 12) {
            StatusLED(color: item.faults > 0 ? Theme.alert : Theme.verified, lit: true)
            VStack(alignment: .leading, spacing: 4) {
                Text(when)
                    .font(.data(.callout, .medium))
                    .foregroundStyle(Theme.ink)
                Text(summary)
                    .font(.text(.footnote))
                    .foregroundStyle(Theme.inkTertiary)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
        }
        .padding(.horizontal, Theme.page)
        .padding(.vertical, 12)
        .frame(minHeight: Theme.tapTarget)
        .contentShape(Rectangle())
    }

    private var when: String {
        let f = DateFormatter()
        f.dateFormat = "d MMM yyyy HH:mm"
        return f.string(from: Date(timeIntervalSince1970: item.startedAt))
    }

    private var summary: String {
        var parts = [item.vehicleTitle]
        if let span = item.span {
            let s = Int(span.rounded())
            parts.append(s < 60 ? "\(s) s" : "\(s / 60) min")
        }
        parts.append(String(format: String(localized: "N_SIGNALS"), item.signals))
        if item.faults > 0 {
            parts.append(String(format: String(localized: "N_FAULTS"), item.faults))
        }
        return parts.joined(separator: " · ")
    }
}

/// The report, drawn rather than printed.
///
/// It used to be the markdown text shown as-is, which was honest but cramped: a table of eighteen signals
/// wraps badly at phone width and the reader loses the row. The document is still generated — it is what
/// gets shared, as text or as JSON — but on screen the same data is laid out in the instrument's own
/// language, where a reading is a row and a range is read at a glance.
struct ReportView: View {
    enum Source {
        case session(String)
        case vehicle(VehicleRecord)
    }

    let source: Source
    let title: String
    @State private var input: ReportInput?
    @ObservedObject private var sharing = DataSharing.shared
    /// What happened to this session's share (`ShareJournal`); read when the report opens and after a send.
    @State private var shareState: ShareJournal.Entry?
    @State private var failure: String?
    /// One session's report: the same vehicle's other sessions, to compare this one with.
    @State private var others: [ReportListItem] = []
    /// What was read and decoded from the car in this session: clutch health, brand-module reads, module scan.
    @State private var carReads: [SharePayload.Reading] = []

    init(source: Source, title: String) {
        self.source = source
        self.title = title
    }

    init(vehicle: VehicleRecord) {
        self.source = .vehicle(vehicle)
        self.title = vehicle.title
    }

    var body: some View {
        ScreenScroll {
            if let failure {
                Banner(message: failure).padding(20).inset()
            } else if let i = input {
                VStack(alignment: .leading, spacing: Theme.section) {
                    heading(i)
                    summary(i)
                    preamble
                    vehicleSection(i)
                    if !i.sessions.isEmpty { sessionsSection(i) }
                    readingsSection(i)
                    if !carReads.isEmpty { carReadsSection }
                    faultsSection(i)
                    if case .session(let id) = source, !others.isEmpty { compareSection(id) }
                    limitsSection
                }
                .padding(.vertical, 24)
            }
        }
        .background(Theme.base)
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                if let i = input { shareMenu(i) }
            }
        }
        .task {
            load()
            if case .session(let id) = source {
                shareState = sharing.journal.latest(id)
                carReads = SessionReadings.shared.readings(id)
            }
        }
    }

    // MARK: - Values read from the car

    private var carReadsSection: some View {
        VStack(alignment: .leading, spacing: Theme.row) {
            SectionHeader(title: "REPORT_CAR_READS", count: carReads.count)
            ForEach(Array(carReads.enumerated()), id: \.offset) { _, r in
                Panel(inset: false) {
                    VStack(alignment: .leading, spacing: 0) {
                        VStack(alignment: .leading, spacing: 3) {
                            // Built as a String first: an interpolated LocalizedStringKey looks up "REPORT_READ_%@".
                            let titleKey = "REPORT_READ_" + r.kind.uppercased()
                            Text(LocalizedStringKey(titleKey))
                                .font(.text(.subheadline, .semibold))
                                .foregroundStyle(Theme.ink)
                            Text([r.module, r.ecu, Self.readTime(r.at)].compactMap { $0 }.joined(separator: " · "))
                                .provenance()
                        }
                        .padding(12)
                        ForEach(Array((r.notes ?? []).enumerated()), id: \.offset) { _, n in
                            Text(n.text)
                                .font(.text(.footnote))
                                .foregroundStyle(n.tone == "attention" ? Theme.signal : Theme.inkSecondary)
                                .padding(.horizontal, 12)
                                .padding(.bottom, 6)
                        }
                        ForEach(Array(r.values.enumerated()), id: \.offset) { _, v in
                            Hairline()
                            HStack(alignment: .firstTextBaseline, spacing: 10) {
                                Text(v.name ?? v.key)
                                    .font(.text(.footnote))
                                    .foregroundStyle(Theme.ink)
                                    .lineLimit(2)
                                Spacer(minLength: 8)
                                Text(Self.readValue(v))
                                    .font(.data(.footnote, .medium))
                                    .monospacedDigit()
                                    .foregroundStyle(v.error == nil ? Theme.signal : Theme.inkSecondary)
                                    .multilineTextAlignment(.trailing)
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)
                        }
                    }
                }
            }
        }
    }

    private static func readTime(_ iso: String) -> String? {
        guard let d = SharePayload.date(iso) else { return nil }
        return d.formatted(date: .omitted, time: .shortened)
    }

    private static func readValue(_ v: SharePayload.Reading.Value) -> String {
        if let error = v.error { return error }
        var parts: [String] = []
        if let n = v.value {
            let t = n == n.rounded() && abs(n) < 1e9 ? String(Int(n)) : String(format: "%.2f", n)
            parts.append([t, v.unit].compactMap { $0 }.joined(separator: " "))
        }
        if let t = v.text, !t.isEmpty { parts.append(t) }
        return parts.isEmpty ? "—" : parts.joined(separator: " · ")
    }

    // MARK: - Sharing

    /// One line on what became of this session's anonymous share.
    private var shareStateText: String {
        guard let e = shareState else { return String(localized: "SHARE_STATE_NONE") }
        let when = Date(timeIntervalSince1970: e.at).formatted(date: .abbreviated, time: .shortened)
        switch e.outcome {
        case .sent: return String(format: String(localized: "SHARE_STATE_SENT"), when)
        case .queued: return String(format: String(localized: "SHARE_STATE_QUEUED"), when)
        case .skipped: return String(localized: "SHARE_STATE_SKIPPED")
        case .failed: return String(format: String(localized: "SHARE_STATE_FAILED"), e.detail ?? "—")
        }
    }

    private func shareMenu(_ i: ReportInput) -> some View {
        Menu {
            ShareLink(item: Report.markdown(i)) {
                Label("Share as text", systemImage: "doc.plaintext")
            }
            if let url = jsonFile(i) {
                ShareLink(item: url) { Label("Share as JSON", systemImage: "curlybraces") }
            }
            if case .session(let id) = source, sharing.enabled, let s = i.sessions.first {
                Section(shareStateText) {
                    Button {
                        sharing.shareAgain(sessionID: id, startedAt: Date(timeIntervalSince1970: s.startedAt))
                        Task {
                            try? await Task.sleep(for: .seconds(3))
                            shareState = sharing.journal.latest(id)
                        }
                    } label: {
                        Label("SHARE_SEND_AGAIN", systemImage: "icloud.and.arrow.up")
                    }
                }
            }
        } label: {
            Image(systemName: "square.and.arrow.up")
        }
    }

    /// Written to a file rather than shared as a string, so it arrives named and typed as JSON instead of
    /// as a wall of text in a message.
    private func jsonFile(_ i: ReportInput) -> URL? {
        let f = DateFormatter()
        f.dateFormat = "yyyyMMdd-HHmm"
        let when: Double
        if case .session(let started) = i.scope { when = started } else { when = i.generatedAt }
        let safe = i.vehicle.title.replacingOccurrences(of: "[^A-Za-z0-9]+", with: "-",
                                                        options: .regularExpression)
        let name = "automulti-\(safe)-\(f.string(from: Date(timeIntervalSince1970: when))).json"
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(name)
        do {
            try Report.json(i).write(to: url, atomically: true, encoding: .utf8)
            return url
        } catch {
            return nil
        }
    }

    // MARK: - Sections

    private func heading(_ i: ReportInput) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            switch i.scope {
            case .session(let started):
                Text(stamp(started))
                    .font(.text(.title, .bold))
                    .foregroundStyle(Theme.ink)
                Text("\(i.vehicle.title) · \(String(localized: "REPORT_ONE_SESSION"))")
                    .font(.text(.subheadline))
                    .foregroundStyle(Theme.inkSecondary)
            case .allSessions:
                Text(i.vehicle.title)
                    .font(.text(.title, .bold))
                    .foregroundStyle(Theme.ink)
                Text("REPORT_ALL_SESSIONS")
                    .font(.text(.subheadline))
                    .foregroundStyle(Theme.inkSecondary)
            }
            Text("\(String(localized: "REPORT_GENERATED")) \(stamp(i.generatedAt))")
                .font(.text(.footnote))
                .foregroundStyle(Theme.inkTertiary)
        }
        .inset()
    }

    private var preamble: some View {
        Banner(message: String(localized: "REPORT_PREAMBLE"),
               tone: Theme.inkSecondary,
               icon: "info.circle.fill")
            .inset()
    }

    /// The report opens with the figures a person checks first: how long the car was listened to, how
    /// much came back, and whether anything is stored. They are counts of our own records, so they are
    /// set in the text face — the mono face in this app means the vehicle said it.
    private func summary(_ i: ReportInput) -> some View {
        let samples = i.sessions.reduce(0) { $0 + $1.sampleCount }
        let listened = i.sessions.reduce(0.0) { $0 + ($1.span ?? 0) }
        return FigureStrip {
            Figure(value: listened > 0 ? duration(listened) : "—",
                   label: "REPORT_FIG_LISTENED")
            CellRule()
            Figure(value: "\(samples)", label: "REPORT_FIG_SAMPLES")
            CellRule()
            Figure(value: "\(i.signals.count)", label: "REPORT_FIG_SIGNALS")
            CellRule()
            Figure(value: "\(i.faults.count)",
                   label: "REPORT_FIG_FAULTS",
                   tone: i.faults.isEmpty ? Theme.ink : Theme.alert)
        }
    }

    /// A signal gets a number and a picture of where that number sat.
    ///
    /// The range the readings covered is drawn inside the signal's own declared range, so a coolant
    /// temperature that moved between 87 and 99 reads as a short bar well up a long scale rather than
    /// as a bar that fills the width — which is what plotting a span against its own extremes would do.
    private func signalRow(_ s: ReportInput.SignalSummary) -> some View {
        let def = Signals.byKey[s.key]
        return VStack(alignment: .leading, spacing: 9) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(LocalizedStringKey(s.name))
                        .font(.text(.subheadline))
                        .foregroundStyle(Theme.ink)
                        .lineLimit(2)
                    Text("\(s.identifier ?? "—") · \(String(format: String(localized: "N_SAMPLES"), s.count))")
                        .provenance()
                }
                Spacer(minLength: 8)
                VStack(alignment: .trailing, spacing: 3) {
                    Text(s.min == s.max
                         ? "\(number(s.min)) \(s.unit)"
                         : "\(number(s.min))–\(number(s.max)) \(s.unit)")
                        .font(.data(.subheadline, .medium))
                        .monospacedDigit()
                        .foregroundStyle(Theme.signal)
                    Text(String(format: String(localized: "MEAN_IS"), "\(number(s.mean)) \(s.unit)"))
                        .font(.data(.caption))
                        .foregroundStyle(Theme.inkSecondary)
                }
            }
            if let lo = def?.lo, let hi = def?.hi, hi > lo {
                VStack(spacing: 3) {
                    RangeBar(lo: lo, hi: hi, low: s.min, high: s.max, mean: s.mean)
                    HStack {
                        Text(number(lo)).font(.data(.caption2)).foregroundStyle(Theme.inkTertiary)
                        Spacer(minLength: 8)
                        Text(number(hi)).font(.data(.caption2)).foregroundStyle(Theme.inkTertiary)
                    }
                }
            }
        }
        .padding(.horizontal, Theme.page)
        .padding(.vertical, 13)
        .accessibilityElement(children: .combine)
    }

    private func vehicleSection(_ i: ReportInput) -> some View {
        VStack(alignment: .leading, spacing: Theme.row) {
            SectionHeader(title: "REPORT_VEHICLE")
            Panel {
                VStack(spacing: 0) {
                    if let vin = i.vehicle.vin {
                        DataRow(label: "vin", value: vin, tone: Theme.verified,
                                note: String(localized: "read from the vehicle"))
                    }
                    if !i.vehicle.manufacturer.isEmpty {
                        Hairline()
                        DataRow(label: "built by", value: i.vehicle.manufacturer, source: "WMI")
                    }
                    if let f = i.vehicle.fuelType {
                        Hairline()
                        DataRow(label: "fuel type",
                                value: String(localized: String.LocalizationValue(f)), source: "01 51")
                    }
                    if let std = i.vehicle.obdStandard {
                        Hairline()
                        DataRow(label: "obd standard", value: VehicleID.obdStandardName(std), source: "01 1C")
                    }
                    ForEach(i.ecus, id: \.address) { e in
                        Hairline()
                        DataRow(label: "ECU \(e.address)", value: e.name ?? "—")
                    }
                }
            }
        }
    }

    private func sessionsSection(_ i: ReportInput) -> some View {
        VStack(alignment: .leading, spacing: Theme.row) {
            SectionHeader(title: "REPORT_SESSIONS", count: i.sessions.count)
            Panel(inset: false) {
                VStack(spacing: 0) {
                    ForEach(Array(i.sessions.enumerated()), id: \.offset) { n, s in
                        HStack(alignment: .firstTextBaseline) {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(stamp(s.startedAt))
                                    .font(.data(.subheadline))
                                    .foregroundStyle(Theme.ink)
                                Text(s.transport ?? "—").provenance().lineLimit(1)
                            }
                            Spacer(minLength: 8)
                            VStack(alignment: .trailing, spacing: 3) {
                                Text(s.span.map(duration) ?? String(localized: "REPORT_UNFINISHED"))
                                    .font(.data(.subheadline, .medium))
                                    // Dimmed when the length was read off the samples rather than from
                                    // a session the app closed itself: the number is real, its end is
                                    // the last answer rather than a goodbye.
                                    .foregroundStyle(s.endedCleanly ? Theme.ink : Theme.inkSecondary)
                                Text(String(format: String(localized: "N_SAMPLES"), s.sampleCount))
                                    .font(.text(.footnote))
                                    .foregroundStyle(Theme.inkTertiary)
                            }
                        }
                        .padding(.horizontal, Theme.page)
                        .padding(.vertical, 12)
                        .accessibilityElement(children: .combine)
                        if n != i.sessions.count - 1 { Hairline() }
                    }
                }
            }
        }
    }

    private func readingsSection(_ i: ReportInput) -> some View {
        VStack(alignment: .leading, spacing: Theme.row) {
            SectionHeader(
                title: i.scope == .allSessions ? "REPORT_READINGS" : "REPORT_READINGS_SESSION",
                count: i.signals.count)
            if i.signals.isEmpty {
                Text("REPORT_NO_READINGS")
                    .font(.text(.subheadline))
                    .foregroundStyle(Theme.inkSecondary)
                    .inset()
            } else {
                Panel(inset: false) {
                    VStack(spacing: 0) {
                        ForEach(i.signals, id: \.key) { s in
                            signalRow(s)
                            if s.key != i.signals.last?.key { Hairline() }
                        }
                    }
                }
            }
        }
    }

    /// Another session of the same vehicle, side by side with this one (`SessionCompareView`).
    private func compareSection(_ id: String) -> some View {
        VStack(alignment: .leading, spacing: Theme.row) {
            SectionHeader(title: "COMPARE_WITH", count: others.count)
            Panel(inset: false) {
                VStack(spacing: 0) {
                    ForEach(others) { item in
                        NavigationLink {
                            SessionCompareView(firstID: id, secondID: item.id)
                        } label: {
                            SessionReportRow(item: item)
                        }
                        .buttonStyle(.plain)
                        if item.id != others.last?.id { Rule() }
                    }
                }
            }
        }
    }

    private func faultsSection(_ i: ReportInput) -> some View {
        VStack(alignment: .leading, spacing: Theme.row) {
            SectionHeader(title: "REPORT_FAULTS", count: i.faults.count)
            if i.faults.isEmpty {
                Text("REPORT_NO_FAULTS")
                    .font(.text(.subheadline))
                    .foregroundStyle(Theme.inkSecondary)
                    .inset()
            } else {
                Panel(inset: false) {
                    VStack(spacing: 0) {
                        ForEach(Array(i.faults.enumerated()), id: \.offset) { n, f in
                            let active = f.statusByte.map { DTCStatus(raw: $0).isActive } ?? false
                            HStack(spacing: 12) {
                                StatusLED(color: active ? Theme.alert : Theme.inkTertiary, lit: active)
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(f.code)
                                        .font(.data(.title3, .medium))
                                        .foregroundStyle(Theme.ink)
                                    DTCMeaning(code: f.code)
                                    Text(f.ecu.isEmpty ? f.proto : "ECU \(f.ecu) · \(f.proto)")
                                        .provenance()
                                }
                                Spacer(minLength: 8)
                                VStack(alignment: .trailing, spacing: 3) {
                                    Text(state(f))
                                        .font(.text(.subheadline, .medium))
                                        .foregroundStyle(active ? Theme.alert : Theme.inkSecondary)
                                    Text(stamp(f.readAt))
                                        .font(.text(.footnote))
                                        .foregroundStyle(Theme.inkTertiary)
                                }
                            }
                            .padding(.horizontal, Theme.page)
                            .padding(.vertical, 12)
                            .accessibilityElement(children: .combine)
                            if n != i.faults.count - 1 { Hairline() }
                        }
                    }
                }
            }
        }
    }

    private var limitsSection: some View {
        VStack(alignment: .leading, spacing: Theme.row) {
            SectionHeader(title: "REPORT_LIMITS")
            VStack(alignment: .leading, spacing: 10) {
                ForEach(["REPORT_LIMIT_1", "REPORT_LIMIT_2", "REPORT_LIMIT_3", "REPORT_LIMIT_4"],
                        id: \.self) { k in
                    HStack(alignment: .top, spacing: 9) {
                        Circle()
                            .fill(Theme.inkTertiary)
                            .frame(width: 4, height: 4)
                            .padding(.top, 7)
                        Text(LocalizedStringKey(k))
                            .font(.text(.footnote))
                            .foregroundStyle(Theme.inkSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            .inset()
        }
    }

    // MARK: - Helpers

    private func state(_ f: ReportInput.Fault) -> String {
        if let b = f.statusByte {
            return String(localized: String.LocalizationValue(DTCStatus(raw: b).summaryKey))
        }
        return String(localized: String.LocalizationValue(f.kind))
    }

    /// Two decimals at most, and none that are only zeros.
    ///
    /// The old rule padded every fractional value to exactly two places, so a scale that ends at 63.5
    /// printed as "63.50" and a fuel rate of 1.5 g/s as "1.50" — precision neither the vehicle nor the
    /// arithmetic ever claimed.
    private func number(_ v: Double) -> String {
        if abs(v) >= 100 || abs(v - v.rounded()) < 0.005 { return String(format: "%.0f", v) }
        var s = String(format: "%.2f", v)
        while s.hasSuffix("0") { s.removeLast() }
        if s.hasSuffix(".") { s.removeLast() }
        return s
    }

    private func duration(_ seconds: Double) -> String {
        let s = Int(seconds.rounded())
        return s < 60 ? "\(s) s" : "\(s / 60) min \(s % 60) s"
    }

    private func stamp(_ t: Double) -> String {
        let f = DateFormatter()
        f.dateFormat = "d MMM yyyy HH:mm"
        return f.string(from: Date(timeIntervalSince1970: t))
    }

    private func load() {
        do {
            try Database.shared.open()
            switch source {
            case .session(let id):
                input = try ReportBuilder.build(sessionID: id)
                // The ten most recent other recordings of this vehicle that hold samples.
                if let vehicle = input?.vehicle.id {
                    others = Array(try ReportBuilder.reportList()
                        .filter { $0.vehicleID == vehicle && $0.id != id && $0.samples > 0 }.prefix(10))
                }
            case .vehicle(let v): input = try ReportBuilder.build(vehicleID: v.id)
            }
            if input == nil { failure = String(localized: "REPORT_MISSING") }
        } catch {
            failure = error.localizedDescription
        }
    }
}

/// The one sentence under a vehicle's name on the home screen. A bare timestamp under a car could be the
/// last connection, the last reading or when a report was written, so the list says which.
enum Subtitles {
    static func lastConnected(_ v: VehicleRecord) -> String {
        guard let at = v.lastConnectedAt else { return String(localized: "never connected") }
        let f = DateFormatter()
        f.dateFormat = "d MMM HH:mm"
        return String(format: String(localized: "LAST_CONNECTED"),
                      f.string(from: Date(timeIntervalSince1970: at)))
    }
}
