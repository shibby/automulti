import SwiftUI

/// The manufacturer (VAG) module scan: a read-only pass over the control modules at their own CAN
/// addresses. Each module is shown by the name it declares for itself (DID F197, authoritative), its
/// part/software/hardware numbers, its coding — or "locked" where SFD guards it — and its own fault memory.
///
/// Nothing here writes to the vehicle: the scan sends only ISO 14229 read services (0x22, 0x19). The
/// friendly name is the catalogue's best-effort label and is set in the text face; everything the module
/// itself reported is set in mono, the house rule for "the car said this".
struct ModuleScanView: View {
    @EnvironmentObject var session: VehicleSession

    var body: some View {
        ScreenScroll {
            VStack(alignment: .leading, spacing: Theme.section) {
                controls

                if let note = session.vagNote {
                    Text(note)
                        .font(.text(.footnote))
                        .foregroundStyle(Theme.inkSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .inset()
                }

                if session.vagOtherMake {
                    Banner(message: String(format: String(localized: ScanFamily.of(vin: session.vin) == .bmw
                                                              ? "VAG_SCAN_BMW" : "VAG_SCAN_GENERIC"), session.vin ?? ""),
                           tone: Theme.inkSecondary,
                           icon: "info.circle.fill")
                        .inset()
                } else if session.vagModules.isEmpty && !session.vagScanning {
                    Banner(message: String(localized: "VAG_SCAN_NOTE"),
                           tone: Theme.inkSecondary,
                           icon: "info.circle.fill")
                        .inset()
                }

                ForEach(session.vagModules) { module in
                    VAGModuleCard(module: module, vin: scanVIN)
                }
            }
            .padding(.vertical, 24)
        }
        .background(Theme.base)
        .safeAreaInset(edge: .top, spacing: 0) {
            ScreenHeader(title: "MODULE_SCAN", detail: "UDS 22 / 19")
                .background(Theme.base)
        }
        .toolbar(.hidden, for: .navigationBar)
    }

    /// The VIN the modules reported (F190): it picks the platform for named coding bits.
    private var scanVIN: String? { session.vagModules.lazy.compactMap(\.vin).first }

    @ViewBuilder private var controls: some View {
        VStack(spacing: 10) {
            if session.vagScanning {
                if let p = session.vagProgress {
                    ProgressView(value: Double(p.done), total: Double(max(p.total, 1))) {
                        Text(String(format: String(localized: "VAG_SCAN_PROGRESS"), p.done, p.total))
                            .font(.text(.footnote))
                            .foregroundStyle(Theme.inkSecondary)
                    }
                    .tint(Theme.signal)
                }
                Button("Cancel") { session.cancelVAGScan() }
                    .buttonStyle(SecondaryButton())
            } else {
                // One scan asks every address on every make (the VW-group plan includes what the separate full
                // sweep used to try), so there is no second, slower button.
                Button("VAG_SCAN_ALL") { session.runVAGScan() }
                    .buttonStyle(PrimaryButton())
                    .disabled(!session.isLive)
            }
        }
        .inset()
    }
}

/// One module, everything it reported. The friendly label and address sit above a band of what the module
/// declared about itself, then its fault memory.
struct VAGModuleCard: View {
    let module: VAGModuleResult
    var vin: String? = nil

    /// The catalogue carries both languages; show the one the app is running in.
    private var friendly: String {
        (Bundle.main.preferredLocalizations.first == "tr") ? module.friendlyNameTR : module.friendlyName
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.row) {
            // The friendly name is ours (text face); the address is the car's (mono chip).
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(friendly)
                    .font(.text(.subheadline, .semibold))
                    .foregroundStyle(Theme.ink)
                Spacer(minLength: 8)
                Chip(text: "\(module.req)→\(module.resp)")
            }
            .inset()

            Panel(inset: false) {
                VStack(spacing: 0) {
                    if let name = module.systemName {
                        DataRow(label: "VAG_SYSTEM_NAME", value: name,
                                tone: Theme.verified, source: "22 F197")
                    } else {
                        DataRow(label: "VAG_SYSTEM_NAME", value: "—", tone: Theme.inkTertiary,
                                source: "22 F197", note: String(localized: "VAG_SYSTEM_UNREADABLE"))
                    }
                    field("VAG_PART_NUMBER", module.partNumber, "22 F187")
                    field("VAG_SOFTWARE", module.software, "22 F189")
                    field("VAG_HARDWARE", module.hardware, "22 F191")
                    if let vin = module.vin {
                        Hairline()
                        DataRow(label: "vin", value: vin, tone: Theme.verified, source: "22 F190",
                                note: (try? VINDecoder.bundled?.decode(vin))?.title)
                    }
                    if module.vw {
                        Hairline()
                        coding
                    }
                    if let addr = module.vagAddress {
                        Hairline()
                        DataRow(label: "VAG_ADDRESS", value: addr, ours: true)
                    }
                    if let error = module.readError {
                        Hairline()
                        DataRow(label: "VAG_READ_INCOMPLETE", value: error, tone: Theme.inkSecondary,
                                note: String(localized: "VAG_READ_INCOMPLETE_NOTE"), ours: true)
                    }
                }
            }

            namedBits

            faults
        }
    }

    /// The coding's comfort bits by name, when exactly one community label pack fits this module (address,
    /// coding length and the VIN's chassis code). Read-only here; the pack is unverified, and says so.
    @ViewBuilder private var namedBits: some View {
        if module.vw, case .bytes(let hex) = module.coding, let bytes = VAGTools.hexBytes(hex),
           let named = LabelPacks.named(LabelPacks.bundled, vagAddress: module.vagAddress, coding: bytes, vin: vin),
           !named.bits.isEmpty {
            VStack(alignment: .leading, spacing: 0) {
                SectionHeader(title: "VAG_NAMED_BITS", count: named.bits.count, note: "community")
                Panel(inset: false) {
                    VStack(spacing: 0) {
                        ForEach(Array(named.bits.enumerated()), id: \.element.id) { n, b in
                            DataRow(label: b.label.name,
                                    value: String(localized: b.on ? "VAG_BIT_ON" : "VAG_BIT_OFF"),
                                    tone: b.on ? Theme.verified : Theme.inkSecondary,
                                    source: "byte \(b.label.byte) · bit \(b.label.bit)",
                                    note: b.label.detail)
                            if n != named.bits.count - 1 { Hairline() }
                        }
                    }
                }
                Text(String(format: String(localized: "VAG_PACK_SOURCE"), named.pack.title))
                    .provenance()
                    .fixedSize(horizontal: false, vertical: true)
                    .inset()
                    .padding(.top, 6)
            }
        }
    }

    /// A readable identifier field: the value in mono when the module gave one, or a quiet dash when it did
    /// not — unsupported or locked, never invented.
    @ViewBuilder private func field(_ label: String, _ value: String?, _ source: String) -> some View {
        Hairline()
        if let value {
            DataRow(label: label, value: value, source: source)
        } else {
            DataRow(label: label, value: "—", tone: Theme.inkTertiary, source: source)
        }
    }

    @ViewBuilder private var coding: some View {
        switch module.coding {
        case .bytes(let hex):
            DataRow(label: "VAG_CODING", value: hex, source: "22 0600")
        case .locked:
            DataRow(label: "VAG_CODING", value: String(localized: "VAG_CODING_LOCKED"),
                    tone: Theme.inkSecondary, source: "22 0600", ours: true)
        case .unsupported:
            DataRow(label: "VAG_CODING", value: String(localized: "VAG_CODING_UNSUPPORTED"),
                    tone: Theme.inkTertiary, source: "22 0600", ours: true)
        }
    }

    @ViewBuilder private var faults: some View {
        VStack(alignment: .leading, spacing: Theme.row) {
            SectionHeader(title: "VAG_MODULE_FAULTS", count: module.faults.count)
            if !module.faultsRead {
                Text("VAG_FAULTS_NOT_OFFERED")
                    .font(.text(.footnote))
                    .foregroundStyle(Theme.inkTertiary)
                    .fixedSize(horizontal: false, vertical: true)
                    .inset()
            } else if module.faults.isEmpty {
                HStack(spacing: 9) {
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(Theme.verified)
                    Text("VAG_NO_FAULTS")
                        .foregroundStyle(Theme.ink)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .font(.text(.subheadline))
                .inset()
            } else {
                Panel(inset: false) {
                    VStack(spacing: 0) {
                        ForEach(Array(module.faults.enumerated()), id: \.element.id) { n, f in
                            UDSFaultRow(fault: f, environment: module.environments[f.raw])
                            if n != module.faults.count - 1 { Hairline() }
                        }
                    }
                }
            }
            // Records with no fault bit set: tests the module has not run yet. Counted, never listed as faults.
            if module.faultsRead && module.notTested > 0 {
                Text(String(format: String(localized: "VAG_FAULTS_NOT_TESTED"), module.notTested))
                    .font(.text(.footnote))
                    .foregroundStyle(Theme.inkTertiary)
                    .fixedSize(horizontal: false, vertical: true)
                    .inset()
            }
        }
    }
}
