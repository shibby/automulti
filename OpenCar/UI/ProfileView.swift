import SwiftUI

/// The person's own corner of the app: what it has collected about them, how to take it with them, how to
/// get rid of it, and a plain statement of what the app can and cannot do.
///
/// There is no account to sign in to, and that is the point rather than an omission. Nothing leaves the
/// phone unless the person turns on sharing here, so there is nothing to log in to — which is worth saying
/// on the screen instead of leaving the person to wonder where their data went. The sharing switch lives
/// on this screen, next to that statement, with what it sends written out beside it.
struct ProfileView: View {
    @State private var stats: StorageStats?
    @State private var confirmingDelete = false
    @State private var exportURL: URL?
    @State private var failure: String?
    @ObservedObject private var sharing = DataSharing.shared
    @State private var confirmingShareDelete = false
    @State private var shareNotice: String?
    @AppStorage(VehicleSession.proModeKey) private var proMode = false
    @AppStorage(SessionResume.keepAwakeKey) private var keepAwake = true
    @State private var versionTaps = 0
    @State private var ownerKey = ShareSettings.ownerKey ?? ""

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                ScreenHeader(title: "Profile", detail: versionLine)
                    .onTapGesture { versionTaps += 1 }
                ScreenScroll {
                    VStack(alignment: .leading, spacing: Theme.section) {
                        identity
                        if let failure { Banner(message: failure).inset() }
                        dataSection
                        sharingSection
                        recordingSection
                        proSection
                        toolsSection
                        canDo
                        cannotDo
                        privacy
                    }
                    .padding(.bottom, 28)
                }
            }
            .background(Theme.base)
            .toolbar(.hidden, for: .navigationBar)
            .task { reload() }
        }
        .alert("DELETE_TITLE", isPresented: $confirmingDelete) {
            Button("Cancel", role: .cancel) {}
            Button("DELETE_CONFIRM", role: .destructive) { deleteAll() }
        } message: {
            Text("DELETE_BODY")
        }
        .alert("SHARE_DELETE_TITLE", isPresented: $confirmingShareDelete) {
            Button("Cancel", role: .cancel) {}
            Button("DELETE_CONFIRM", role: .destructive) { deleteShared() }
        } message: {
            Text("SHARE_DELETE_BODY")
        }
    }

    // MARK: - Sections

    /// The product's own name is a name, not a measurement, so it is set in the text face. The mark
    /// beside it is the OBD-II connector: what the app reads through, and nothing else.
    private var identity: some View {
        HStack(spacing: 13) {
            ConnectorMark()
            VStack(alignment: .leading, spacing: 1) {
                Text("AUTOMULTI")
                    .font(.text(.title3, .bold))
                    .tracking(1.5)
                    .foregroundStyle(Theme.ink)
                Text("vehicle readings, not diagnoses")
                    .font(.text(.footnote))
                    .foregroundStyle(Theme.inkSecondary)
            }
            Spacer(minLength: 0)
        }
        .inset()
        .padding(.top, 18)
    }

    private var dataSection: some View {
        VStack(alignment: .leading, spacing: 0) {
            SectionHeader(title: "your data")
            if let s = stats {
                Panel {
                    VStack(spacing: 0) {
                        DataRow(label: "vehicles", value: "\(s.vehicles)", ours: true)
                        Rule()
                        DataRow(label: "REPORT_SESSIONS", value: "\(s.sessions)", ours: true)
                        Rule()
                        DataRow(label: "READING_COUNT", value: "\(s.samples)", ours: true)
                        Rule()
                        DataRow(label: "fault codes", value: "\(s.faults)", ours: true)
                        if let o = s.oldest {
                            Rule()
                            DataRow(label: "since", value: stamp(o), tone: Theme.inkSecondary,
                                    ours: true)
                        }
                        Rule()
                        DataRow(label: "on this phone", value: size(s.bytes), tone: Theme.inkSecondary,
                                note: String(localized: "STORED_LOCALLY"), ours: true)
                    }
                }
            }

            VStack(spacing: 9) {
                if let url = exportURL {
                    ShareLink(item: url) {
                        Label("Export everything", systemImage: "square.and.arrow.up")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(SecondaryButton())
                }
                Button("DELETE_ALL") { confirmingDelete = true }
                    .buttonStyle(DestructiveButton())
                    .disabled((stats?.vehicles ?? 0) == 0)
            }
            .inset()
            .padding(.top, 16)
        }
    }

    /// Offline calculators for coding work: they read what the person pastes, never the vehicle.
    private var toolsSection: some View {
        VStack(alignment: .leading, spacing: 0) {
            SectionHeader(title: "CODING_TOOLS")
            NavigationLink { CodingToolsView() } label: {
                Label("CODING_TOOLS_OPEN", systemImage: "wrench.and.screwdriver")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(SecondaryButton())
            .inset()
        }
    }

    /// The switch, what it sends and what it does not, and the way to take back what was sent. The
    /// explanation is on the screen rather than behind a link because it is the whole of the decision.
    private var sharingSection: some View {
        VStack(alignment: .leading, spacing: 0) {
            SectionHeader(title: "SHARE_SECTION")
            Panel {
                Toggle(isOn: Binding(get: { sharing.enabled }, set: { sharing.setEnabled($0) })) {
                    Text("SHARE_TOGGLE")
                        .font(.text(.subheadline, .semibold))
                        .foregroundStyle(Theme.ink)
                }
                .tint(Theme.signal)
                .frame(minHeight: Theme.tapTarget)
            }
            Text("SHARE_EXPLAIN")
                .font(.text(.footnote))
                .foregroundStyle(Theme.inkSecondary)
                .fixedSize(horizontal: false, vertical: true)
                .inset()
                .padding(.top, 10)
            if let shareNotice {
                Banner(message: shareNotice, tone: Theme.inkSecondary, icon: "info.circle")
                    .inset()
                    .padding(.top, 10)
            }
            if versionTaps >= 7 || !ownerKey.isEmpty {
                // Developer only: the product owner's key, so their own test uploads are kept unmasked.
                Panel {
                    SecureField(text: $ownerKey) { Text(verbatim: "Owner key") }
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .onSubmit { ShareSettings.ownerKey = ownerKey }
                        .onChange(of: ownerKey) { _, v in ShareSettings.ownerKey = v }
                        .frame(minHeight: Theme.tapTarget)
                }
                .padding(.top, 10)
            }
            Button("SHARE_DELETE") { confirmingShareDelete = true }
                .buttonStyle(DestructiveButton())
                .disabled(sharing.deleting)
                .inset()
                .padding(.top, 14)
        }
    }

    /// Keep the screen on while recording, and what locking the phone does to each kind of adapter.
    private var recordingSection: some View {
        VStack(alignment: .leading, spacing: 0) {
            SectionHeader(title: "RECORDING_SECTION")
            Panel {
                Toggle(isOn: $keepAwake) {
                    Text("KEEP_AWAKE_TOGGLE")
                        .font(.text(.subheadline, .semibold))
                        .foregroundStyle(Theme.ink)
                }
                .tint(Theme.signal)
                .frame(minHeight: Theme.tapTarget)
            }
            Text("KEEP_AWAKE_EXPLAIN")
                .font(.text(.footnote))
                .foregroundStyle(Theme.inkSecondary)
                .fixedSize(horizontal: false, vertical: true)
                .inset()
                .padding(.top, 10)
        }
    }

    private var proSection: some View {
        VStack(alignment: .leading, spacing: 0) {
            SectionHeader(title: "PRO_SECTION")
            Panel {
                Toggle(isOn: $proMode) {
                    Text("PRO_TOGGLE")
                        .font(.text(.subheadline, .semibold))
                        .foregroundStyle(Theme.ink)
                }
                .tint(Theme.signal)
                .frame(minHeight: Theme.tapTarget)
            }
            Text("PRO_EXPLAIN")
                .font(.text(.footnote))
                .foregroundStyle(Theme.inkSecondary)
                .fixedSize(horizontal: false, vertical: true)
                .inset()
                .padding(.top, 10)
        }
    }

    private var canDo: some View {
        VStack(alignment: .leading, spacing: 0) {
            SectionHeader(title: "what this app does")
            VStack(alignment: .leading, spacing: 11) {
                ForEach(Features.faultCodes ? ["CAP_1", "CAP_2", "CAP_3"] : ["CAP_1", "CAP_2"],
                        id: \.self) {
                    bullet($0, "checkmark", Theme.verified)
                }
            }
            .inset()
        }
    }

    private var cannotDo: some View {
        VStack(alignment: .leading, spacing: 0) {
            SectionHeader(title: "what it cannot do")
            VStack(alignment: .leading, spacing: 11) {
                ForEach(["CANT_1", "CANT_3"], id: \.self) {
                    bullet($0, "xmark", Theme.inkTertiary)
                }
            }
            .inset()
        }
    }

    private var privacy: some View {
        VStack(alignment: .leading, spacing: 0) {
            SectionHeader(title: "privacy")
            Text("PRIVACY_BODY")
                .font(.text(.subheadline))
                .foregroundStyle(Theme.inkSecondary)
                .fixedSize(horizontal: false, vertical: true)
                .inset()
        }
    }

    /// A tick or a cross, not two shades of the same dot: what the app can and cannot do should be
    /// readable without relying on colour.
    private func bullet(_ key: String, _ icon: String, _ tone: Color) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: icon)
                .font(.text(.caption, .bold))
                .foregroundStyle(tone)
                .frame(width: 16, height: 20)
            Text(LocalizedStringKey(key))
                .font(.text(.subheadline))
                .foregroundStyle(Theme.ink)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    // MARK: - Helpers

    private var versionLine: String {
        let info = Bundle.main.infoDictionary
        let v = info?["CFBundleShortVersionString"] as? String ?? "?"
        let b = info?["CFBundleVersion"] as? String ?? "?"
        return "v\(v) (\(b))"
    }

    private func size(_ bytes: Int64) -> String {
        let f = ByteCountFormatter()
        f.allowedUnits = [.useKB, .useMB]
        f.countStyle = .file
        return f.string(fromByteCount: bytes)
    }

    private func stamp(_ t: Double) -> String {
        let f = DateFormatter()
        f.dateFormat = "d MMM yyyy"
        return f.string(from: Date(timeIntervalSince1970: t))
    }

    private func reload() {
        do {
            try Database.shared.open()
            stats = try ReportBuilder.stats()
            prepareExport()
        } catch {
            failure = error.localizedDescription
        }
    }

    /// Written ahead of time so the share sheet opens on the first tap rather than after a pause.
    private func prepareExport() {
        guard (stats?.vehicles ?? 0) > 0 else { exportURL = nil; return }
        let f = DateFormatter()
        f.dateFormat = "yyyyMMdd-HHmm"
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("automulti-\(f.string(from: Date())).json")
        exportURL = (try? ReportBuilder.exportEverything().write(to: url, atomically: true, encoding: .utf8))
            .map { url }
    }

    private func deleteShared() {
        shareNotice = nil
        Task {
            do {
                try await sharing.deleteSharedData()
                shareNotice = String(localized: "SHARE_DELETE_DONE")
            } catch {
                shareNotice = error.localizedDescription
            }
        }
    }

    private func deleteAll() {
        do {
            try ReportBuilder.deleteEverything()
            reload()
        } catch {
            failure = error.localizedDescription
        }
    }
}


/// The app's mark, drawn rather than shipped as an image so it scales with the type around it: the
/// OBD-II connector, which is the only thing this app ever looks through.
struct ConnectorMark: View {
    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width
            let h = geo.size.height
            Path { p in
                p.move(to: CGPoint(x: w * 0.04, y: h * 0.12))
                p.addLine(to: CGPoint(x: w * 0.96, y: h * 0.12))
                p.addLine(to: CGPoint(x: w * 0.84, y: h * 0.88))
                p.addLine(to: CGPoint(x: w * 0.16, y: h * 0.88))
                p.closeSubpath()
            }
            .stroke(Theme.signal, lineWidth: max(1.5, w * 0.075))
            ForEach(0..<2, id: \.self) { row in
                ForEach(0..<4, id: \.self) { col in
                    Rectangle()
                        .fill(Theme.signal)
                        .frame(width: w * 0.08, height: h * 0.1)
                        .position(x: w * (0.265 + Double(col) * 0.157),
                                  y: h * (0.37 + Double(row) * 0.26))
                }
            }
        }
        .frame(width: 30, height: 30)
        .accessibilityHidden(true)
    }
}
