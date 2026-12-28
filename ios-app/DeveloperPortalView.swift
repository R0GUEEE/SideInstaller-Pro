import SwiftUI

/// X.509 details, fingerprints and live OCSP revocation status for one
/// development certificate. Presented as a sheet from Certificates.
struct CertInspectorView: View {
    @EnvironmentObject private var loc: Localizer
    @ObservedObject var manager: CertManager
    let cert: DevCert

    @State private var details: [String: Any]?
    @State private var ocsp: [String: Any]?
    @State private var busy = false
    @State private var error: String?

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    BrandHeader(icon: "doc.text.magnifyingglass", title: L("Certificate details")) {
                        if cert.isSigning {
                            StatusPill(text: L("Signing"), systemImage: "checkmark.seal.fill", color: .green)
                        }
                    }
                    if let error {
                        Text(error)
                            .font(.caption)
                            .foregroundStyle(.orange)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    if let details {
                        VStack(alignment: .leading, spacing: 8) {
                            Text(L("X.509")).font(.caption2.weight(.bold)).foregroundStyle(.tertiary)
                            row(L("Name"), details["name"] as? String ?? cert.displayName)
                            row(L("Subject"), details["subject"] as? String)
                            row(L("Issuer"), details["issuer"] as? String)
                            if let bits = details["public_key_bits"] as? Int {
                                row(L("Public key"), L("%@, %d bits",
                                                      details["public_key_algorithm"] as? String ?? "", bits))
                            }
                            row(L("Signature"), details["signature_algorithm"] as? String)
                            if let notBefore = details["not_before"] as? UInt64 {
                                row(L("Valid from"), Self.date(notBefore))
                            }
                            if let notAfter = details["not_after"] as? UInt64 {
                                row(L("Valid until"), Self.date(notAfter))
                            }
                            row(L("SHA-1"), details["sha1_fingerprint"] as? String)
                            row(L("SHA-256"), details["sha256_fingerprint"] as? String)
                            row(L("OCSP responder"), details["ocsp_url"] as? String)
                        }
                        .fieldBackground()
                    }
                    if let ocsp {
                        VStack(alignment: .leading, spacing: 8) {
                            Text(L("Revocation")).font(.caption2.weight(.bold)).foregroundStyle(.tertiary)
                            let status = ocsp["cert_status"] as? String
                            row(L("OCSP status"), status.map {
                                $0 == "good" ? L("Good — not revoked")
                                    : ($0 == "revoked" ? L("Revoked") : L("Unknown"))
                            } ?? L("Responder error %@", "\(ocsp["response_status"] ?? "?")"))
                            row(L("Checked"), Self.date(ocsp["checked_at"] as? UInt64 ?? 0))
                        }
                        .fieldBackground()
                    }
                    Button {
                        Task { await checkOCSP() }
                    } label: {
                        Label(L("Check revocation status (OCSP)"), systemImage: "checkmark.shield")
                    }
                    .buttonStyle(SecondaryButtonStyle())
                    .disabled(busy)
                    if busy {
                        ProgressView(L("Working…")).font(.caption)
                    }
                }
                .padding(20)
                .pageColumn()
            }
            .background(AppBackground())
            .navigationTitle(L("Certificate details"))
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button(L("Done")) { dismiss() }
                }
            }
            .task { await load() }
        }
    }

    private func row(_ title: String, _ value: String?) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.caption2).foregroundStyle(.secondary)
            Text(value ?? "—")
                .font(.caption2.monospaced())
                .foregroundStyle(.primary)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private static func date(_ unix: UInt64) -> String {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        return formatter.string(from: Date(timeIntervalSince1970: TimeInterval(unix)))
    }

    @MainActor
    private func load() async {
        busy = true
        error = nil
        do {
            details = try await manager.inspectCertificate(serial: cert.serialNumber)
        } catch {
            self.error = (error as? LocalizedError)?.errorDescription ?? String(describing: error)
        }
        busy = false
    }

    @MainActor
    private func checkOCSP() async {
        busy = true
        error = nil
        do {
            ocsp = try await manager.ocspCheck(serial: cert.serialNumber)
        } catch {
            self.error = (error as? LocalizedError)?.errorDescription ?? String(describing: error)
        }
        busy = false
    }

    @Environment(\.dismiss) private var dismiss
}

/// Apple Developer Portal management for the active team: devices, App IDs,
/// App Groups, manual provisioning profiles and a read-only health check.
/// Pushed from Tools (relies on its `NavigationStack`).
struct DeveloperPortalView: View {
    @EnvironmentObject private var loc: Localizer
    @ObservedObject var manager: CertManager

    @State private var tab = 0
    @State private var devices: [[String: Any]] = []
    @State private var appIDs: [[String: Any]] = []
    @State private var groups: [[String: Any]] = []
    @State private var profiles: [[String: Any]] = []
    @State private var health: [String: Any]?
    @State private var busy = false
    @State private var error: String?
    @State private var status: String?

    @State private var deviceName = ""
    @State private var deviceUDID = ""
    @State private var appIDName = ""
    @State private var appIDIdentifier = ""
    @State private var groupName = ""
    @State private var groupIdentifier = ""
    @State private var profileName = ""
    @State private var profileAppID = ""

    private let tabs = [L("Devices"), L("App IDs"), L("Groups"), L("Profiles"), L("Health")]

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                BrandHeader(icon: "server.rack", title: L("Developer Portal")) {
                    if let team = manager.teamSummary {
                        StatusPill(text: team, systemImage: "person.2.fill", color: .green)
                    }
                }
                Picker(L("Section"), selection: $tab) {
                    ForEach(Array(tabs.enumerated()), id: \.offset) { index, title in
                        Text(title).tag(index)
                    }
                }
                .pickerStyle(.segmented)
                if let error {
                    Text(error).font(.caption).foregroundStyle(.orange)
                }
                if let status {
                    Text(status).font(.caption).foregroundStyle(.green)
                }
                switch tab {
                case 0: devicesSection
                case 1: appIDsSection
                case 2: groupsSection
                case 3: profilesSection
                default: healthSection
                }
                if busy { ProgressView(L("Working…")).font(.caption) }
            }
            .padding(20)
            .pageColumn()
        }
        .background(AppBackground())
        .navigationTitle(L("Developer Portal"))
        .task { await loadCurrent() }
        .onChange(of: tab) { _, _ in Task { await loadCurrent() } }
    }

    // MARK: Sections

    private var devicesSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            PanelCard {
                VStack(alignment: .leading, spacing: 8) {
                    Text(L("Register a device")).font(.subheadline.weight(.semibold))
                    TextField(L("Device name"), text: $deviceName)
                        .fieldBackground()
                    TextField(L("UDID"), text: $deviceUDID)
                        .font(.caption.monospaced())
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .fieldBackground()
                    Button(L("Register")) {
                        Task { await registerDevice() }
                    }
                    .buttonStyle(SecondaryButtonStyle())
                    .disabled(busy || deviceUDID.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
            listCard(title: L("Registered devices"), empty: L("No devices registered."),
                     count: devices.count) {
                ForEach(Array(devices.enumerated()), id: \.offset) { _, item in
                    row(title: item["name"] as? String ?? L("Unnamed device"),
                        detail: item["deviceNumber"] as? String ?? "",
                        id: item["deviceId"] as? String) { id in
                        Task { await delete(action: "remove_device", key: "deviceId", id: id) }
                    }
                }
            }
        }
    }

    private var appIDsSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            PanelCard {
                VStack(alignment: .leading, spacing: 8) {
                    Text(L("Register an App ID")).font(.subheadline.weight(.semibold))
                    TextField(L("Name"), text: $appIDName).fieldBackground()
                    TextField(L("Identifier (TEAM.bundle.id)"), text: $appIDIdentifier)
                        .font(.caption.monospaced())
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .fieldBackground()
                    Button(L("Register")) { Task { await addAppID() } }
                        .buttonStyle(SecondaryButtonStyle())
                        .disabled(busy || appIDIdentifier.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
            listCard(title: L("App IDs"), empty: L("No App IDs."), count: appIDs.count) {
                ForEach(Array(appIDs.enumerated()), id: \.offset) { _, item in
                    row(title: item["identifier"] as? String ?? "",
                        detail: item["name"] as? String ?? "",
                        id: item["appIdId"] as? String) { id in
                        Task { await delete(action: "delete_app_id", key: "appIdId", id: id) }
                    }
                }
            }
        }
    }

    private var groupsSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            PanelCard {
                VStack(alignment: .leading, spacing: 8) {
                    Text(L("Register an App Group")).font(.subheadline.weight(.semibold))
                    TextField(L("Name"), text: $groupName).fieldBackground()
                    TextField(L("Identifier (group.*)"), text: $groupIdentifier)
                        .font(.caption.monospaced())
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .fieldBackground()
                    Button(L("Register")) { Task { await addGroup() } }
                        .buttonStyle(SecondaryButtonStyle())
                        .disabled(busy || groupIdentifier.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
            listCard(title: L("App Groups"), empty: L("No App Groups."), count: groups.count) {
                ForEach(Array(groups.enumerated()), id: \.offset) { _, item in
                    row(title: item["identifier"] as? String ?? "",
                        detail: item["name"] as? String ?? "",
                        id: item["applicationGroup"] as? String) { id in
                        Task { await delete(action: "delete_app_group", key: "applicationGroup", id: id) }
                    }
                }
            }
        }
    }

    private var profilesSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            PanelCard {
                VStack(alignment: .leading, spacing: 8) {
                    Text(L("Create a manual provisioning profile")).font(.subheadline.weight(.semibold))
                    TextField(L("Profile name"), text: $profileName).fieldBackground()
                    TextField(L("App ID (TEAM.bundle.id)"), text: $profileAppID)
                        .font(.caption.monospaced())
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .fieldBackground()
                    Button(L("Create")) { Task { await createProfile() } }
                        .buttonStyle(SecondaryButtonStyle())
                        .disabled(busy || profileAppID.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
            listCard(title: L("Provisioning profiles"), empty: L("No profiles returned."),
                     count: profiles.count) {
                ForEach(Array(profiles.enumerated()), id: \.offset) { _, item in
                    row(title: item["name"] as? String ?? "",
                        detail: item["appIdId"] as? String ?? "",
                        id: item["provisioningProfileId"] as? String) { id in
                        Task { await delete(action: "delete_profile", key: "provisioningProfileId", id: id) }
                    }
                }
            }
        }
    }

    private var healthSection: some View {
        PanelCard {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text(L("Account health")).font(.subheadline.weight(.semibold))
                    Spacer()
                    Button(L("Check")) { Task { await healthCheck() } }
                        .buttonStyle(SecondaryButtonStyle())
                        .disabled(busy)
                }
                if let health {
                    if let problems = health["problems"] as? [String], !problems.isEmpty {
                        ForEach(problems, id: \.self) { problem in
                            Label(problem, systemImage: "exclamationmark.triangle.fill")
                                .font(.caption)
                                .foregroundStyle(.orange)
                        }
                    } else {
                        Label(L("No problems found."), systemImage: "checkmark.seal.fill")
                            .font(.caption)
                            .foregroundStyle(.green)
                    }
                    ForEach(["certificates", "devices", "app_ids", "app_groups", "profiles"], id: \.self) { key in
                        if let value = health[key] {
                            row(key.replacingOccurrences(of: "_", with: " ").capitalized,
                                Self.compact(value))
                        }
                    }
                } else {
                    Text(L("Run a check to inspect certificates, devices, App IDs, App Groups and profiles."))
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                }
            }
        }
    }

    private func listCard<Content: View>(title: String, empty: String, count: Int,
                                         @ViewBuilder content: () -> Content) -> some View {
        PanelCard {
            VStack(alignment: .leading, spacing: 8) {
                Text(title).font(.caption2.weight(.bold)).foregroundStyle(.tertiary)
                if count == 0 {
                    Text(empty).font(.caption).foregroundStyle(.tertiary)
                } else {
                    content()
                }
            }
        }
    }

    private func row(title: String, detail: String, id: String?,
                     onDelete: @escaping (String) -> Void) -> some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 1) {
                Text(title).font(.caption.weight(.medium)).lineLimit(1)
                if !detail.isEmpty {
                    Text(detail).font(.caption2.monospaced()).foregroundStyle(.tertiary).lineLimit(1)
                }
            }
            Spacer(minLength: 4)
            if let id, !id.isEmpty {
                Button(role: .destructive) { onDelete(id) } label: {
                    Image(systemName: "trash").font(.caption)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.vertical, 3)
    }

    private func row(_ title: String, _ value: String) -> some View {
        HStack(alignment: .top) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            Spacer(minLength: 8)
            Text(value).font(.caption2.monospaced()).foregroundStyle(.primary)
                .textSelection(.enabled)
        }
    }

    private static func compact(_ value: Any) -> String {
        (value as? [String: Any])?.map { "\($0.key): \($0.value)" }.sorted().joined(separator: " · ")
            ?? "\(value)"
    }

    // MARK: Actions

    @MainActor
    private func loadCurrent() async {
        do {
            switch tab {
            case 0:
                devices = Self.array(try await manager.portalAction(["action": "list_devices"])["devices"])
            case 1:
                let reply = try await manager.portalAction(["action": "list_app_ids"])
                appIDs = Self.array(reply["appIds"] ?? reply["app_ids"])
            case 2:
                groups = Self.array(try await manager.portalAction(["action": "list_app_groups"])["applicationGroupList"])
            case 3:
                let reply = try await manager.portalAction(["action": "list_profiles"])
                profiles = Self.array(
                    reply["provisioningProfileList"]
                        ?? reply["profiles"]
                        ?? reply["provisioningProfiles"]
                )
            default:
                await healthCheck()
                return
            }
            error = nil
        } catch {
            self.error = (error as? LocalizedError)?.errorDescription ?? String(describing: error)
        }
    }

    private static func array(_ value: Any?) -> [[String: Any]] {
        (value as? [[String: Any]]) ?? []
    }

    private func run(_ payload: [String: Any], success: String? = nil,
                     completion: (([String: Any]) -> Void)? = nil) async {
        busy = true
        error = nil
        status = nil
        do {
            let reply = try await manager.portalAction(payload)
            completion?(reply)
            if let success { status = success }
        } catch {
            self.error = (error as? LocalizedError)?.errorDescription ?? String(describing: error)
        }
        busy = false
    }

    private func registerDevice() async {
        await run(["action": "register_device",
                   "name": deviceName.trimmingCharacters(in: .whitespaces),
                   "udid": deviceUDID.trimmingCharacters(in: .whitespaces)],
                  success: L("Device registered.")) { _ in
            deviceName = ""; deviceUDID = ""
        }
        await loadCurrent()
    }

    private func addAppID() async {
        await run(["action": "add_app_id",
                   "name": appIDName.trimmingCharacters(in: .whitespaces),
                   "identifier": appIDIdentifier.trimmingCharacters(in: .whitespaces)],
                  success: L("App ID registered.")) { _ in
            appIDName = ""; appIDIdentifier = ""
        }
        await loadCurrent()
    }

    private func addGroup() async {
        await run(["action": "add_app_group",
                   "name": groupName.trimmingCharacters(in: .whitespaces),
                   "identifier": groupIdentifier.trimmingCharacters(in: .whitespaces)],
                  success: L("App Group registered.")) { _ in
            groupName = ""; groupIdentifier = ""
        }
        await loadCurrent()
    }

    private func createProfile() async {
        let appID = profileAppID.trimmingCharacters(in: .whitespaces)
        let name = profileName.trimmingCharacters(in: .whitespaces)
        if appIDs.isEmpty {
            await loadAppIDs()
        }
        guard let matched = appIDs.first(where: { ($0["identifier"] as? String) == appID }),
              let appIdId = matched["appIdId"] as? String, !appIdId.isEmpty else {
            error = L("Register that App ID first, then create a profile for it.")
            return
        }
        await run(["action": "create_profile",
                   "provisioningProfileName": name.isEmpty ? L("SideInstaller") : name,
                   "appIdId": appIdId,
                   "distributionType": "limited"],
                  success: L("Profile created.")) { _ in
            profileName = ""; profileAppID = ""
        }
        await loadCurrent()
    }

    @MainActor
    private func loadAppIDs() async {
        do {
            let reply = try await manager.portalAction(["action": "list_app_ids"])
            appIDs = Self.array(reply["appIds"] ?? reply["app_ids"])
        } catch {
            self.error = (error as? LocalizedError)?.errorDescription ?? String(describing: error)
        }
    }

    private func delete(action: String, key: String, id: String) async {
        await run([ "action": action, key: id ], success: L("Removed."))
        await loadCurrent()
    }

    private func healthCheck() async {
        await run(["action": "health_check"]) { health = $0 }
    }
}
