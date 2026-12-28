import SwiftUI
import UniformTypeIdentifiers

/// One installed app's signing profile, container usage and data-transfer
/// actions. Export and import are ZIP files so they can be shared from Files.
struct DeviceToolkitDetailView: View {
    @EnvironmentObject private var loc: Localizer
    @EnvironmentObject private var engine: Engine
    @ObservedObject private var jit = JITSession.shared

    let app: ToolkitApp

    @State private var usage: ContainerUsage?
    @State private var busy = false
    @State private var note: String?
    @State private var transfer: ContainerTransferProgress?
    @State private var cancelTransfer = false
    @State private var exportURL: URL?
    @State private var showExport = false
    @State private var showImport = false
    @State private var confirmUninstall = false
    @State private var encryptedExport = false
    @State private var passphrase = ""
    @State private var importingURL: URL?
    @State private var importPassphrase = ""
    @State private var showImportPassphrase = false

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 16) {
                    BrandHeader(icon: "app.badge.checkmark", title: app.name,
                                subtitle: app.bundleID, compact: true) { EmptyView() }
                        .cascadeItem(0)

                    PanelCard {
                        VStack(alignment: .leading, spacing: 8) {
                            Label(L("Installed app"), systemImage: "info.circle")
                                .font(.subheadline.weight(.semibold))
                            kv(L("Version"), "\(app.version) (\(app.build))")
                            kv(L("Minimum iOS"), app.minimumOSVersion)
                            if let profile = app.profile {
                                kv(L("Profile"), profile.name)
                                kv(L("Type"), profile.profileDescription)
                                if let exp = profile.expiration {
                                    kv(L("Expires"), exp.formatted(date: .abbreviated, time: .shortened))
                                }
                                if !profile.teamId.isEmpty { kv(L("Team"), profile.teamId) }
                                if !profile.certificates.isEmpty {
                                    DisclosureGroup(L("Certificates (%d)", profile.certificates.count)) {
                                        ForEach(profile.certificates, id: \.sha256) { cert in
                                            VStack(alignment: .leading, spacing: 2) {
                                                Text(cert.subject).font(.caption2).textSelection(.enabled)
                                                Text(L("Valid until %@", cert.notAfter))
                                                    .font(.caption2).foregroundStyle(.secondary)
                                            }
                                            .padding(.vertical, 3)
                                        }
                                    }
                                    .font(.caption)
                                }
                                if !profile.entitlements.isEmpty {
                                    DisclosureGroup(L("Entitlements (%d)", profile.entitlements.count)) {
                                        ForEach(profile.entitlements.keys.sorted(), id: \.self) { key in
                                            HStack(alignment: .firstTextBaseline, spacing: 8) {
                                                Text(key).font(.caption2.monospaced())
                                                Spacer()
                                                Text(String(describing: profile.entitlements[key] ?? ""))
                                                    .font(.caption2.monospaced())
                                                    .foregroundStyle(.secondary)
                                                    .lineLimit(2)
                                            }
                                            .padding(.vertical, 2)
                                        }
                                    }
                                    .font(.caption)
                                }
                            } else {
                                Text(L("No provisioning profile on the device matches this app's App ID."))
                                    .font(.footnote).foregroundStyle(.secondary)
                            }
                        }
                    }
                    .cascadeItem(1)

                    PanelCard {
                        VStack(alignment: .leading, spacing: 10) {
                            Label(L("Container data"), systemImage: "folder.badge.person.crop")
                                .font(.subheadline.weight(.semibold))
                            if let usage {
                                kv(L("Total"), ByteCountFormatter.string(fromByteCount: usage.totalBytes, countStyle: .file))
                                kv(L("Items"), L("%d file(s) · %d folder(s)", usage.fileCount, usage.folderCount))
                                ForEach(usage.folders) { folder in
                                    kv(folder.name, L("%@ · %d file(s)",
                                        ByteCountFormatter.string(fromByteCount: folder.bytes, countStyle: .file),
                                        folder.files))
                                }
                            } else {
                                Text(L("Measure to see how much data this app stores."))
                                    .font(.footnote).foregroundStyle(.secondary)
                            }
                            Button(L("Measure container")) { Task { await measure() } }
                                .buttonStyle(.bordered).controlSize(.small)
                                .disabled(busy || engine.isRunning)
                        }
                    }
                    .cascadeItem(2)

                    PanelCard {
                        VStack(alignment: .leading, spacing: 10) {
                            Label(L("Backup & restore"), systemImage: "archivebox")
                                .font(.subheadline.weight(.semibold))
                            Text(L("Export writes a ZIP of the app's Documents, Library and temporary files. Restoring overwrites files with the same path; close the app first."))
                                .font(.footnote).foregroundStyle(.secondary)
                            Toggle(L("Encrypt backup (AES-256-GCM)"), isOn: $encryptedExport)
                            if encryptedExport {
                                SecureField(L("Backup passphrase"), text: $passphrase)
                                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                                    .textFieldStyle(.roundedBorder)
                                Text(L("Keep this passphrase safe — it cannot be recovered."))
                                    .font(.caption2).foregroundStyle(.secondary)
                            }
                            HStack(spacing: 10) {
                                Button { Task { await exportData() } } label: {
                                    Label(L("Export"), systemImage: "square.and.arrow.down")
                                        .frame(maxWidth: .infinity)
                                }
                                .buttonStyle(.bordered)
                                .disabled(busy || engine.isRunning)
                                Button { showImport = true } label: {
                                    Label(L("Import ZIP"), systemImage: "square.and.arrow.up")
                                        .frame(maxWidth: .infinity)
                                }
                                .buttonStyle(.bordered)
                                .disabled(busy || engine.isRunning)
                            }
                            if let transfer {
                                VStack(alignment: .leading, spacing: 6) {
                                    ProgressView(value: Double(transfer.filesDone),
                                                 total: Double(max(1, transfer.filesDone + 1)))
                                    Text(L("%d file(s) · %@", transfer.filesDone,
                                           ByteCountFormatter.string(fromByteCount: transfer.bytesDone, countStyle: .file)))
                                        .font(.caption).foregroundStyle(.secondary)
                                    Text(transfer.currentPath).font(.caption2.monospaced())
                                        .lineLimit(1).foregroundStyle(.tertiary)
                                    Button(L("Cancel"), role: .cancel) { cancelTransfer = true }
                                        .font(.caption)
                                }
                            }
                            if let note {
                                Text(note).font(.footnote).foregroundStyle(.secondary)
                                    .textSelection(.enabled)
                            }
                        }
                    }
                    .cascadeItem(3)

                    PanelCard {
                        VStack(spacing: 10) {
                            Button { Task { try? await engine.launchApp(bundleID: app.bundleID, name: app.name) } } label: {
                                Label(L("Launch app"), systemImage: "play.fill").frame(maxWidth: .infinity)
                            }
                            .buttonStyle(.bordered)
                            .disabled(engine.isRunning)
                            if jit.isActive && jit.bundleID == app.bundleID {
                                Button { Task { await jit.stop() } } label: {
                                    Label(L("Stop JIT session"), systemImage: "bolt.slash").frame(maxWidth: .infinity)
                                }
                                .buttonStyle(.bordered)
                            } else {
                                Button { Task { await jit.enable(bundleID: app.bundleID, name: app.name) } } label: {
                                    Label(L("Launch with JIT"), systemImage: "bolt.fill").frame(maxWidth: .infinity)
                                }
                                .buttonStyle(.bordered)
                                .disabled(jit.isActive || engine.isRunning)
                            }
                            Button(L("Uninstall app"), role: .destructive) { confirmUninstall = true }
                                .frame(maxWidth: .infinity)
                                .disabled(engine.isRunning)
                        }
                    }
                    .cascadeItem(4)
                }
                .padding(20)
                .pageColumn()
            }
            .navigationTitle(app.name)
            .navigationBarTitleDisplayMode(.inline)
            .background(AppBackground())
            .fileExporter(isPresented: $showExport, document: exportURL.map { FileURLDocument(url: $0) },
                          contentType: encryptedExport ? .data : .zip,
                          defaultFilename: exportURL?.lastPathComponent ?? "backup.zip") { _ in }
            .fileImporter(isPresented: $showImport, allowedContentTypes: [.zip, .data]) { result in
                if case .success(let url) = result {
                    if BackupEncryption.isEncrypted(url) {
                        importingURL = url
                        showImportPassphrase = true
                    } else {
                        Task { await importData(from: url, passphrase: nil) }
                    }
                } else if case .failure(let e) = result {
                    note = e.localizedDescription
                }
            }
            .alert(L("Uninstall %@?", app.name), isPresented: $confirmUninstall) {
                Button(L("Cancel"), role: .cancel) {}
                Button(L("Uninstall"), role: .destructive) {
                    Task { await uninstall() }
                }
            } message: {
                Text(L("Removes the app and all of its data from the device. This cannot be undone."))
            }
            .alert(L("Encrypted backup"), isPresented: $showImportPassphrase) {
                SecureField(L("Passphrase"), text: $importPassphrase)
                Button(L("Cancel"), role: .cancel) { importingURL = nil; importPassphrase = "" }
                Button(L("Restore")) {
                    if let url = importingURL { Task { await importData(from: url, passphrase: importPassphrase) } }
                    importingURL = nil
                    importPassphrase = ""
                }
            } message: {
                Text(L("This backup is encrypted. Enter its passphrase to decrypt and restore it."))
            }
        }
    }

    private func kv(_ key: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(key).font(.caption).foregroundStyle(.secondary).frame(width: 96, alignment: .leading)
            Text(value).font(.caption.monospaced()).textSelection(.enabled)
            Spacer(minLength: 0)
        }
    }

    @MainActor
    private func measure() async {
        guard !busy else { return }
        busy = true
        note = nil
        defer { busy = false }
        do {
            usage = try await engine.containerUsage(bundleID: app.bundleID)
        } catch {
            note = (error as? LocalizedError)?.errorDescription ?? String(describing: error)
        }
    }

    @MainActor
    private func exportData() async {
        guard !busy else { return }
        busy = true
        cancelTransfer = false
        note = nil
        transfer = nil
        defer { busy = false; transfer = nil }
        let rawURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(app.bundleID)-data-\(UUID().uuidString).zip")
        do {
            let manifest = ContainerArchive.manifestJSON(
                appID: app.bundleID, name: app.name, version: app.version,
                profileUUID: app.profile?.uuid, profileExpiration: app.expiration)
            let summary = try await engine.exportAppContainer(
                bundleID: app.bundleID, full: true, to: rawURL, manifest: manifest,
                progress: { transfer = $0 }, cancel: { cancelTransfer })
            let finalURL: URL
            if encryptedExport {
                finalURL = rawURL.deletingLastPathComponent()
                    .appendingPathComponent("\(app.bundleID)-data-\(UUID().uuidString).sibk")
                try BackupEncryption.encrypt(rawURL, to: finalURL, passphrase: passphrase)
                try? FileManager.default.removeItem(at: rawURL)
            } else {
                finalURL = rawURL
            }
            exportURL = finalURL
            note = L("Exported %d file(s) (%@), skipped %d link(s).%@",
                     summary.files,
                     ByteCountFormatter.string(fromByteCount: summary.bytes, countStyle: .file),
                     summary.skipped,
                     encryptedExport ? " " + L("Encrypted.") : "")
            showExport = true
        } catch {
            try? FileManager.default.removeItem(at: rawURL)
            note = (error as? LocalizedError)?.errorDescription ?? String(describing: error)
        }
    }

    @MainActor
    private func importData(from url: URL, passphrase: String?) async {
        guard !busy else { return }
        guard url.startAccessingSecurityScopedResource() else {
            note = L("Couldn't access the selected file.")
            return
        }
        defer { url.stopAccessingSecurityScopedResource() }
        busy = true
        cancelTransfer = false
        note = nil
        transfer = nil
        defer { busy = false; transfer = nil }
        var tempZip: URL?
        do {
            let zipURL: URL
            if let passphrase {
                let decrypted = FileManager.default.temporaryDirectory
                    .appendingPathComponent("sideinstaller-decrypt-\(UUID().uuidString).zip")
                try BackupEncryption.decrypt(url, to: decrypted, passphrase: passphrase)
                tempZip = decrypted
                zipURL = decrypted
            } else {
                zipURL = url
            }
            if let manifest = ContainerArchive.readManifest(zipURL),
               let target = manifest["bundle_id"] as? String, !target.isEmpty, target != app.bundleID {
                throw ProfileInspector.InspectionError(
                    message: L("This backup belongs to %@, not %@.", target, app.bundleID))
            }
            let summary = try await engine.importAppContainer(
                bundleID: app.bundleID, from: zipURL,
                progress: { transfer = $0 }, cancel: { cancelTransfer })
            note = L("Restored %d file(s) (%@).", summary.files,
                     ByteCountFormatter.string(fromByteCount: summary.bytes, countStyle: .file))
            usage = try await engine.containerUsage(bundleID: app.bundleID)
        } catch {
            note = (error as? LocalizedError)?.errorDescription ?? String(describing: error)
        }
        if let tempZip { try? FileManager.default.removeItem(at: tempZip) }
    }

    @MainActor
    private func uninstall() async {
        do {
            try await engine.uninstallApp(bundleID: app.bundleID, name: app.name)
        } catch {
            note = (error as? LocalizedError)?.errorDescription ?? String(describing: error)
        }
    }
}
