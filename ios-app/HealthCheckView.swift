import SwiftUI

/// SideStore-style Health Check: one screen that verifies the pieces an install
/// or renewal needs — account, anisette, pairing file, tunnel, auto-renewal and
/// free storage — and says what to do when one is missing.
struct HealthCheckView: View {
    @EnvironmentObject private var engine: Engine
    @EnvironmentObject private var accounts: AccountStore

    enum Status {
        case ok, warn, fail

        var title: String {
            switch self {
            case .ok:   return L("OK")
            case .warn: return L("Needs attention")
            case .fail: return L("Missing")
            }
        }

        var color: Color {
            switch self {
            case .ok:   return .green
            case .warn: return .orange
            case .fail: return .red
            }
        }

        var symbol: String {
            switch self {
            case .ok:   return "checkmark.circle.fill"
            case .warn: return "exclamationmark.triangle.fill"
            case .fail: return "xmark.circle.fill"
            }
        }
    }

    struct Item: Identifiable {
        let title: String
        let detail: String
        let status: Status
        var id: String { title }
    }

    @State private var items: [Item] = []
    @State private var checkedAt: Date?

    var body: some View {
        List {
            Section {
                Button {
                    run()
                } label: {
                    Label(L("Run Health Check"), systemImage: "heart.text.square")
                }
                if let checkedAt {
                    Text(L("Last checked %@", checkedAt.formatted(date: .abbreviated, time: .shortened)))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            if !items.isEmpty {
                let failures = items.filter { $0.status == .fail }.count
                let warnings = items.filter { $0.status == .warn }.count
                Section {
                    Text(failures == 0 && warnings == 0
                         ? L("Everything needed for installing and renewing apps is ready.")
                         : L("%d missing, %d needing attention.", failures, warnings))
                        .font(.subheadline)
                }
                Section {
                    ForEach(items) { item in
                        HStack(alignment: .top, spacing: 10) {
                            Image(systemName: item.status.symbol)
                                .foregroundStyle(item.status.color)
                                .font(.title3)
                            VStack(alignment: .leading, spacing: 3) {
                                Text(item.title)
                                    .font(.subheadline.weight(.medium))
                                Text(item.detail)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer(minLength: 0)
                        }
                        .padding(.vertical, 2)
                    }
                }
            }
        }
        .navigationTitle(L("Health Check"))
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { if items.isEmpty { run() } }
    }

    private func run() {
        var out: [Item] = []

        // Apple ID and cached developer session.
        if accounts.isEmpty || accounts.activeAppleID.isEmpty {
            out.append(Item(title: L("Apple ID"),
                            detail: L("Add an Apple ID in Settings › Account to sign in and sign apps."),
                            status: .fail))
        } else {
            out.append(Item(title: L("Apple ID"),
                            detail: L("Using %@", LogRedactor.maskAppleID(accounts.activeAppleID)),
                            status: .ok))
        }
        out.append(Item(title: L("Developer session"),
                        detail: engine.signInStatus.hasPrefix("signed in")
                            ? L("Signed in for this session: %@", engine.signInStatus)
                            : L("Not signed in yet; the next install or renewal will sign in."),
                        status: engine.signInStatus.hasPrefix("signed in") ? .ok : .warn))

        // Anisette server health.
        let heldBack = AnisetteServer.RecentFailures.addresses().count
        out.append(Item(title: L("Anisette servers"),
                        detail: heldBack == 0
                            ? L("%d servers available, none held back.", engine.anisetteServers.count)
                            : L("%d servers available; %d held back after recent failures.", engine.anisetteServers.count, heldBack),
                        status: heldBack == 0 ? .ok : .warn))

        // Pairing file and loopback tunnel.
        let hasPairing = FileManager.default.fileExists(atPath: PrivateStore.pairingFile.path)
        out.append(Item(title: L("Pairing file"),
                        detail: hasPairing
                            ? L("Stored on this iPhone.")
                            : L("None yet; an install will pair this iPhone or import one."),
                        status: hasPairing ? .ok : .warn))
        out.append(Item(title: L("LocalDevVPN"),
                        detail: engine.localDevVPNInstalled
                            ? (engine.vpnConnected
                               ? L("Installed and connected.")
                               : L("Installed, not connected right now."))
                            : L("Not installed; LocalDevVPN is needed for the device link."),
                        status: !engine.localDevVPNInstalled ? .fail
                            : (engine.vpnConnected ? .ok : .warn)))

        // Auto-renewal and free storage.
        out.append(Item(title: L("Automatic renewal"),
                        detail: AppSettings.shared.autoResignEnabled
                            ? L("On; renews within %ld hours of expiry.", AppSettings.shared.autoResignHoursBefore)
                            : L("Off; apps must be re-signed manually before their profile expires."),
                        status: AppSettings.shared.autoResignEnabled ? .ok : .warn))
        let free = (try? FileManager.default.attributesOfFileSystem(forPath: "/")[.systemFreeSize] as? NSNumber)?.intValue ?? 0
        out.append(Item(title: L("Storage"),
                        detail: free > 0
                            ? L("About %@ free on this iPhone.", ByteCountFormatter.string(fromByteCount: Int64(free), countStyle: .file))
                            : L("Free space unknown."),
                        status: free > 0 && free < 1_000_000_000 ? .warn : .ok))

        items = out
        checkedAt = Date()
    }
}
