import SwiftUI
import UniformTypeIdentifiers

/// Signals found with the desktop app's Signal finder: import the file, then watch them live (reads only).
struct LearnedSignalsPanel: View {
    @EnvironmentObject var session: VehicleSession
    @State private var signals = SignalLibrary.load()
    @State private var importing = false
    @State private var problem: String?

    /// Signals of another BMW series are kept, but not asked on this car.
    private var usable: [LearnedSignal] {
        let series = BMWCatalog.currentSeries
        return signals.filter { $0.series == nil || series == nil || $0.series == series }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.row) {
            SectionHeader(title: "LEARNED_SIGNALS", count: usable.count)
            if usable.isEmpty {
                Text("LEARNED_SIGNALS_HINT")
                    .font(.text(.footnote))
                    .foregroundStyle(Theme.inkSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .inset()
            } else {
                Panel {
                    ForEach(usable) { s in
                        HStack {
                            Text(s.name).font(.text(.subheadline)).foregroundStyle(Theme.ink)
                            Spacer(minLength: 8)
                            Text(session.signalValues[s.id] ?? "—")
                                .font(.data(.subheadline, .medium))
                                .foregroundStyle(Theme.ink)
                        }
                        .padding(.vertical, 8)
                    }
                }
                Text("LEARNED_SIGNALS_UNVERIFIED").provenance().fixedSize(horizontal: false, vertical: true).inset()
            }
            if let note = problem ?? session.signalNote { Banner(message: note).inset() }
            VStack(spacing: 10) {
                if !usable.isEmpty {
                    Button(session.watchingSignals ? "LEARNED_SIGNALS_STOP" : "LEARNED_SIGNALS_WATCH") {
                        if session.watchingSignals { session.stopWatchingSignals() } else { session.watchSignals(usable) }
                    }
                    .buttonStyle(SecondaryButton())
                    .disabled(!session.isLive || session.vagScanning)
                }
                Button("LEARNED_SIGNALS_IMPORT") { importing = true }
                    .buttonStyle(SecondaryButton())
                    .disabled(session.watchingSignals)
            }
            .inset()
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.json]) { result in
            problem = nil
            do {
                let url = try result.get()
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                let merged = SignalLibrary.merge(signals, try SignalLibrary.decode(Data(contentsOf: url)))
                try SignalLibrary.save(merged)
                signals = merged
            } catch SignalLibrary.Problem.notALibrary {
                problem = String(localized: "LEARNED_SIGNALS_BAD_FILE")
            } catch {
                problem = error.localizedDescription
            }
        }
        .onDisappear { session.stopWatchingSignals() }
    }
}
