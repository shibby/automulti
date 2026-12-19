import SwiftUI

/// The DQ200 clutch card: one button reads the gearbox's clutch values (`ClutchHealth`), the reading is
/// kept for this car, and each value is shown with how it moved since the reading before.
struct ClutchHealthView: View {
    @EnvironmentObject var session: VehicleSession
    @State private var readings: [ClutchHealth.Reading] = []
    @State private var waiting = false
    @State private var nothing = false
    private let store = ClutchHealthStore()

    private var module: BrandModule? {
        session.brandOpen?.id == ClutchHealth.moduleID ? session.brandOpen : nil
    }

    var body: some View {
        ScreenScroll {
            VStack(alignment: .leading, spacing: Theme.section) {
                Banner(message: String(localized: "CLUTCH_INTRO"), tone: Theme.inkSecondary, icon: "info.circle.fill")
                    .inset()

                VStack(alignment: .leading, spacing: 8) {
                    Button {
                        guard let module else { return }
                        nothing = false
                        waiting = true
                        session.readBrandRows(module, keys: ClutchHealth.keys, record: false)
                    } label: {
                        if waiting, let p = session.brandProgress {
                            Text(String(format: String(localized: "CLUTCH_READING"), p.asked, p.total))
                        } else {
                            Text("CLUTCH_READ")
                        }
                    }
                    .buttonStyle(PrimaryButton())
                    .disabled(module == nil || !session.isLive || session.readingBrand != nil || session.vagScanning)
                    if !session.isLive {
                        Text("CLUTCH_CONNECT_FIRST").font(.text(.footnote)).foregroundStyle(Theme.inkSecondary)
                    }
                    if nothing {
                        Banner(message: String(localized: "CLUTCH_NOTHING"))
                    }
                }
                .inset()

                if let last = readings.last {
                    let previous = readings.count > 1 ? readings[readings.count - 2] : nil
                    notes(last, previous: previous)
                    ForEach(ClutchHealth.groups, id: \.titleKey) { group in
                        groupView(group, last, previous: previous)
                    }
                    Text(String(format: String(localized: "CLUTCH_FOOTER"), readings.count))
                        .font(.text(.footnote))
                        .foregroundStyle(Theme.inkTertiary)
                        .fixedSize(horizontal: false, vertical: true)
                        .inset()
                }
            }
            .padding(.vertical, 24)
        }
        .background(Theme.base)
        .navigationTitle(String(localized: "CLUTCH_TITLE"))
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            session.openBrandModule(ClutchHealth.moduleID)
            readings = store.readings(vin: session.vin)
        }
        .onDisappear { session.closeBrandModule(ClutchHealth.moduleID) }
        .onChange(of: session.readingBrand) {
            guard waiting, session.readingBrand == nil else { return }
            waiting = false
            let outcomes = session.brandResults[ClutchHealth.moduleID]?.outcomes ?? [:]
            if let r = ClutchHealth.reading(from: outcomes, at: Date()) {
                let previous = store.readings(vin: session.vin).last
                store.add(r, vin: session.vin)
                // With the session too: its report and its share carry the reading and its notes.
                if let id = session.openSessionID {
                    SessionReadings.shared.add(ReadingBuilder.clutch(r, previous: previous), session: id)
                }
                readings = store.readings(vin: session.vin)
                session.log.record(.info, "Clutch health: \(r.values.count) of \(ClutchHealth.rows.count) value(s) read")
            } else {
                nothing = true
            }
        }
    }

    private func notes(_ r: ClutchHealth.Reading, previous: ClutchHealth.Reading?) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(Array(ClutchHealth.notes(r, previous: previous).enumerated()), id: \.offset) { _, note in
                let text = String(format: String(localized: String.LocalizationValue(note.key)),
                                  arguments: note.args.map { $0 as CVarArg })
                switch note.tone {
                case .attention: Banner(message: text)
                case .good: Banner(message: text, tone: Theme.verified, icon: "checkmark.circle.fill")
                case .info: Banner(message: text, tone: Theme.inkSecondary, icon: "info.circle.fill")
                }
            }
        }
        .inset()
    }

    private func groupView(_ group: ClutchHealth.Group, _ r: ClutchHealth.Reading,
                           previous: ClutchHealth.Reading?) -> some View {
        let shown = group.rows.filter { r.values[$0.did] != nil }
        return Group {
            if !shown.isEmpty {
                VStack(alignment: .leading, spacing: 0) {
                    SectionHeader(title: String(localized: String.LocalizationValue(group.titleKey)))
                    Panel {
                        VStack(spacing: 0) {
                            ForEach(Array(shown.enumerated()), id: \.element.did) { n, row in
                                rowView(row, r, previous: previous)
                                if n != shown.count - 1 { Hairline() }
                            }
                        }
                    }
                }
            }
        }
    }

    private func rowView(_ row: ClutchHealth.Row, _ r: ClutchHealth.Reading,
                         previous: ClutchHealth.Reading?) -> some View {
        let unit = r.units[row.did].map { " \($0)" } ?? ""
        let value = r.values[row.did].map { ClutchHealth.format($0) + unit } ?? "—"
        let change = ClutchHealth.change(row, r, previous: previous)
        let rose = row.kind == .counter && (change ?? 0) > 0
        return HStack(alignment: .firstTextBaseline, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(String(localized: String.LocalizationValue(row.titleKey)))
                    .font(.text(.subheadline))
                    .foregroundStyle(Theme.ink)
                    .fixedSize(horizontal: false, vertical: true)
                Text("\(row.did.prefix(2)) \(row.did.dropFirst(2))")
                    .font(.data(.caption2))
                    .foregroundStyle(Theme.inkTertiary)
            }
            Spacer(minLength: 8)
            VStack(alignment: .trailing, spacing: 2) {
                Text(value)
                    .font(.data(.subheadline, .medium))
                    .foregroundStyle(Theme.ink)
                if let change {
                    Text(change == 0 ? String(localized: "CLUTCH_SAME")
                                     : (change > 0 ? "+" : "") + ClutchHealth.format(change) + unit)
                        .font(.data(.caption))
                        .foregroundStyle(rose ? Theme.alert : Theme.inkSecondary)
                }
            }
        }
        .padding(.vertical, Theme.row)
    }
}
