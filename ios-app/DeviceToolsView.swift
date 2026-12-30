import SwiftUI
import UniformTypeIdentifiers

/// Device toolkit: installed apps with their real provisioning profiles, plus
/// on-device diagnostics and sysdiagnose capture. Every device call goes
/// through `Engine`'s serial device queue so it can't collide with an install.
struct DeviceToolsView: View {
    @EnvironmentObject private var loc: Localizer
    @EnvironmentObject private var engine: Engine
    @ObservedObject private var jit = JITSession.shared

    private enum AppFilter: String, CaseIterable {
        case all, expiring, signed
    }
    @State private var filter: AppFilter = .all

    @State private var tab = 0
    @State private var apps: [ToolkitApp] = []
    @State private var search = ""
    @State private var busy = false
    @State private var error: String?
    @State private var selected: ToolkitApp?

    @State private var diagnostics: [String: Any] = [:]
    @State private var diagnosticsLoaded = false
    @State private var dryRun = true
    @State private var diagBusy = false
    @State private var diagBytes: Int64 = 0
    @State private var diagNote: String?
    @State private var capturedFile: URL?
    @State private var exporting = false

    @State private var processes: [DeviceConnection.SysmonProcess] = []
    @State private var sample: DeviceConnection.SysmonSample?
    @State private var processNote: String?

    private var filtered: [ToolkitApp] {
        let term = search.trimmingCharacters(in: .whitespaces).lowercased()
        let byFilter: [ToolkitApp]
        switch filter {
        case .all:      byFilter = apps
        case .expiring: byFilter = apps.filter { $0.isExpiringSoon || $0.isExpired }
        case .signed:   byFilter = apps.filter { $0.profile != nil }
        }
        guard !term.isEmpty else { return byFilter }
        return byFilter.filter { $0.name.localizedCaseInsensitiveContains(term)
            || $0.bundleID.localizedCaseInsensitiveContains(term) }
    }

    private var expiringCount: Int { apps.filter { $0.isExpiringSoon || $0.isExpired }.count }
    private var signedCount: Int { apps.filter { $0.profile != nil }.count }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 18) {
                    BrandHeader(icon: "iphone.gen3.radar.wave", title: L("Device toolkit"),
                                subtitle: L("Profiles, container backup and diagnostics"), compact: true) {
                        EmptyView()
                    }
                    .cascadeItem(0)

                    Picker("", selection: $tab) {
                        Text(L("Apps")).tag(0)
                        Text(L("Diagnostics")).tag(1)
                    }
                    .pickerStyle(.segmented)
                    .cascadeItem(1)

                    if tab == 0 { appsTab.cascadeItem(2) } else { diagnosticsTab.cascadeItem(2) }
                }
                .padding(20)
                .pageColumn()
            }
            .refreshable { await load() }
            .background(AppBackground())
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button { Task { await load() } } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .disabled(busy || engine.isRunning)
                }
            }
            .sheet(item: $selected) { app in
                DeviceToolkitDetailView(app: app)
            }
            .fileExporter(isPresented: $exporting, document: capturedFile.map { FileURLDocument(url: $0) },
                          contentType: .zip, defaultFilename: capturedFile?.lastPathComponent ?? "sysdiagnose.tar.gz") { result in
                if case .failure(let e) = result { error = e.localizedDescription }
            }
            .task { await load() }
        }
    }

    // MARK: Apps

    private var appsTab: some View {
        VStack(spacing: 14) {
            if !apps.isEmpty {
                HStack(spacing: 10) {
                    StatTile(icon: "app.badge", value: "\(apps.count)", label: L("Apps"))
                    StatTile(icon: "signature", value: "\(signedCount)", label: L("Signed"), tint: .green)
                    StatTile(icon: "clock.badge.exclamationmark", value: "\(expiringCount)",
                             label: L("Expiring"), tint: expiringCount > 0 ? .orange : .secondary)
                }
            }
            if let error {
                PanelCard {
                    Text(error).font(.footnote).foregroundStyle(.red).textSelection(.enabled)
                }
            }
            TextField(L("Search installed apps"), text: $search)
                .textInputAutocapitalization(.never).autocorrectionDisabled()
                .padding(12)
                .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 12))
            Picker(L("Filter"), selection: $filter) {
                Text(L("All")).tag(AppFilter.all)
                Text(L("Expiring")).tag(AppFilter.expiring)
                Text(L("Signed")).tag(AppFilter.signed)
            }
            .pickerStyle(.segmented)

            if busy {
                ProgressView(L("Reading the device…"))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 20)
            } else if filtered.isEmpty {
                PanelCard {
                    EmptyStateCard(
                        icon: "magnifyingglass",
                        title: apps.isEmpty ? L("No installed apps found") : L("No apps match this filter"),
                        message: apps.isEmpty ? L("Connect and pair the device, then pull to refresh.")
                                              : L("Try a different search or filter."),
                        actionTitle: apps.isEmpty ? L("Read again") : nil,
                        action: apps.isEmpty ? { Task { await load() } } : nil)
                }
            } else {
                PanelCard {
                    VStack(spacing: 0) {
                        ForEach(Array(filtered.enumerated()), id: \.element.id) { index, app in
                            if index > 0 { Divider().opacity(0.12).padding(.leading, 12) }
                            Button { selected = app } label: {
                                HStack(spacing: 12) {
                                    Image(systemName: "app.badge")
                                        .foregroundStyle(app.isExpired ? .red : app.isExpiringSoon ? .orange : .accentColor)
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(app.name).font(.subheadline.weight(.medium))
                                        Text(app.bundleID).font(.caption2.monospaced()).foregroundStyle(.secondary)
                                        if let expiration = app.expiration {
                                            Text(expiration < Date()
                                                 ? L("Profile expired %@", expiration.formatted(date: .abbreviated, time: .omitted))
                                                 : L("Profile expires %@", expiration.formatted(date: .abbreviated, time: .omitted)))
                                                .font(.caption2)
                                                .foregroundStyle(app.isExpired ? .red : app.isExpiringSoon ? .orange : .secondary)
                                        }
                                    }
                                    Spacer()
                                    Image(systemName: "chevron.right").font(.caption).foregroundStyle(.tertiary)
                                }
                                .padding(.vertical, 10)
                                .padding(.horizontal, 4)
                            }
                            .buttonStyle(.plain)
                            .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                                Button {
                                    Task { try? await engine.launchApp(bundleID: app.bundleID, name: app.name) }
                                } label: {
                                    Label(L("Launch"), systemImage: "play.fill")
                                }
                                .tint(Theme.accent)
                                if !jit.isActive {
                                    Button {
                                        Task { await jit.enable(bundleID: app.bundleID, name: app.name) }
                                    } label: {
                                        Label(L("JIT"), systemImage: "bolt.fill")
                                    }
                                    .tint(.orange)
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    // MARK: Diagnostics

    private var diagnosticsTab: some View {
        VStack(spacing: 14) {
            if let error {
                PanelCard {
                    Text(error).font(.footnote).foregroundStyle(.red).textSelection(.enabled)
                }
            }
            PanelCard {
                VStack(alignment: .leading, spacing: 10) {
                    Label(L("Device diagnostics"), systemImage: "stethoscope")
                        .font(.subheadline.weight(.semibold))
                    Text(L("Reads battery, NAND and IORegistry data over DiagnosticsRelay without changing anything on the device."))
                        .font(.footnote).foregroundStyle(.secondary)
                    if diagnosticsLoaded {
                        ForEach(diagnosticRows, id: \.0) { key, value in
                            KeyValueRow(label: key, value: value, copyable: true)
                        }
                        if diagnosticRows.isEmpty {
                            Text(L("The device returned no diagnostics fields."))
                                .font(.footnote).foregroundStyle(.secondary)
                        }
                    }
                    Button {
                        Task { await readDiagnostics() }
                    } label: {
                        Label(diagnosticsLoaded ? L("Read again") : L("Read diagnostics"),
                              systemImage: "arrow.clockwise")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    .disabled(diagBusy || engine.isRunning)
                }
            }

            PanelCard {
                VStack(alignment: .leading, spacing: 10) {
                    Label(L("Sysdiagnose"), systemImage: "doc.zipper")
                        .font(.subheadline.weight(.semibold))
                    Text(L("A full sysdiagnose can be 1–2 GB and takes minutes. Start with a dry run to verify the link."))
                        .font(.footnote).foregroundStyle(.secondary)
                    Toggle(L("Dry run (small test file)"), isOn: $dryRun)
                    if diagBusy {
                        ProgressView(value: diagBytes > 0 ? 1 : 0)
                        HStack {
                            Text(L("Received %@", ByteCountFormatter.string(fromByteCount: diagBytes, countStyle: .file)))
                                .font(.caption).foregroundStyle(.secondary)
                            Spacer()
                            Button(L("Cancel"), role: .cancel) { captureCancelled = true }
                        }
                    }
                    Button {
                        Task { await capture() }
                    } label: {
                        Label(L("Capture sysdiagnose"), systemImage: "square.and.arrow.down")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(diagBusy || engine.isRunning)
                    if let diagNote {
                        Text(diagNote).font(.footnote).foregroundStyle(.secondary)
                    }
                    if capturedFile != nil {
                        Button(L("Share captured file")) { exporting = true }
                            .buttonStyle(.bordered)
                    }
                }
            }

            PanelCard {
                VStack(alignment: .leading, spacing: 10) {
                    Label(L("Processes & CPU"), systemImage: "cpu")
                        .font(.subheadline.weight(.semibold))
                    Text(L("Reads a live sysmontap sample from DVT. Sampling stops immediately after the first snapshot."))
                        .font(.footnote).foregroundStyle(.secondary)
                    HStack(spacing: 10) {
                        Button {
                            Task { await loadProcesses() }
                        } label: {
                            Label(L("Running apps"), systemImage: "list.bullet")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)
                        .disabled(diagBusy || engine.isRunning)
                        Button {
                            Task { await sampleCPU() }
                        } label: {
                            Label(L("Sample CPU"), systemImage: "gauge.medium")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)
                        .disabled(diagBusy || engine.isRunning)
                    }
                    if let sample {
                        ForEach(sample.cpuUsage.keys.sorted().prefix(6), id: \.self) { key in
                            KeyValueRow(label: key, value: String(describing: sample.cpuUsage[key] ?? ""))
                        }
                        ForEach(sample.processes.prefix(20)) { proc in
                            HStack(spacing: 8) {
                                Text(proc.name).font(.caption).lineLimit(1)
                                Spacer()
                                if let cpu = proc.cpu {
                                    Text(String(format: "%.1f%%", cpu))
                                        .font(.caption.monospaced()).foregroundStyle(.secondary)
                                }
                            }
                        }
                    } else if !processes.isEmpty {
                        ForEach(processes.prefix(20)) { proc in
                            HStack(spacing: 8) {
                                Text(proc.name).font(.caption).lineLimit(1)
                                if proc.isApplication {
                                    Image(systemName: "app.badge").font(.caption2).foregroundStyle(Color.accentColor)
                                }
                                Spacer()
                                Text("\(proc.pid)").font(.caption2.monospaced()).foregroundStyle(.secondary)
                            }
                        }
                    }
                    if let processNote {
                        Text(processNote).font(.footnote).foregroundStyle(.secondary)
                    }
                }
            }

            PanelCard {
                VStack(alignment: .leading, spacing: 10) {
                    Label(L("Crash reports"), systemImage: "exclamationmark.triangle")
                        .font(.subheadline.weight(.semibold))
                    Text(L("Bundle the device's crash reports into one ZIP for troubleshooting."))
                        .font(.footnote).foregroundStyle(.secondary)
                    Button {
                        Task { await exportCrashes() }
                    } label: {
                        Label(L("Export crash reports"), systemImage: "square.and.arrow.up")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    .disabled(diagBusy || engine.isRunning)
                }
            }
        }
    }

    private var diagnosticRows: [(String, String)] {
        diagnostics.keys.sorted().prefix(40).compactMap { key in
            guard !(diagnostics[key] is [Any]) else { return nil }
            let value = diagnostics[key]
            if let dict = value as? [String: Any] {
                return (key, "\(dict.count) field(s)")
            }
            return (key, value.map { String(describing: $0) } ?? "—")
        }
    }

    // MARK: Work

    @State private var captureCancelled = false

    @MainActor
    private func loadProcesses() async {
        guard !diagBusy else { return }
        diagBusy = true
        processNote = nil
        defer { diagBusy = false }
        do {
            processes = try await engine.processSnapshot()
            sample = nil
            processNote = L("%d process(es) running.", processes.count)
        } catch {
            processNote = (error as? LocalizedError)?.errorDescription ?? String(describing: error)
        }
    }

    @MainActor
    private func sampleCPU() async {
        guard !diagBusy else { return }
        diagBusy = true
        processNote = nil
        defer { diagBusy = false }
        do {
            sample = try await engine.sysmonSample()
            processNote = L("%d process(es) sampled.", sample?.processes.count ?? 0)
        } catch {
            processNote = (error as? LocalizedError)?.errorDescription ?? String(describing: error)
        }
    }

    @MainActor
    private func load() async {
        guard !busy else { return }
        busy = true
        error = nil
        defer { busy = false }
        do {
            let (apps, profiles) = try await engine.sideloadedAppInventory()
            let index = ProfileInspector.index(profiles)
            self.apps = apps.compactMap { ToolkitApp(dict: $0, profiles: index) }
                .sorted { ($0.name).localizedStandardCompare($1.name) == .orderedAscending }
        } catch {
            self.error = (error as? LocalizedError)?.errorDescription ?? String(describing: error)
        }
    }

    @MainActor
    private func readDiagnostics() async {
        guard !diagBusy else { return }
        diagBusy = true
        defer { diagBusy = false }
        do {
            diagnostics = try await engine.diagnosticsSnapshot()
            diagnosticsLoaded = true
            error = nil
        } catch {
            self.error = (error as? LocalizedError)?.errorDescription ?? String(describing: error)
        }
    }

    @MainActor
    private func capture() async {
        guard !diagBusy else { return }
        diagBusy = true
        captureCancelled = false
        diagBytes = 0
        diagNote = nil
        capturedFile = nil
        defer { diagBusy = false }
        let name = dryRun ? "sysdiagnose-dryrun.txt" : "sysdiagnose.tar.gz"
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("sideinstaller-\(UUID().uuidString)-\(name)")
        do {
            _ = try await engine.captureSysdiagnose(to: url, dryRun: dryRun,
                                                    progress: { diagBytes = $0 },
                                                    cancel: { captureCancelled })
            capturedFile = url
            diagNote = L("Saved %@", ByteCountFormatter.string(fromByteCount: diagBytes, countStyle: .file))
            exporting = true
        } catch {
            try? FileManager.default.removeItem(at: url)
            diagNote = (error as? LocalizedError)?.errorDescription ?? String(describing: error)
        }
    }

    @MainActor
    private func exportCrashes() async {
        guard !diagBusy else { return }
        diagBusy = true
        defer { diagBusy = false }
        do {
            try await engine.ensurePairingConnection()
            let reports = try await engine.onDeviceQueue { try engine.connection.crashReports { $0 } }
            guard !reports.isEmpty else {
                diagNote = L("No crash reports on the device.")
                return
            }
            let writer = try ContainerArchive.Writer(url: crashArchiveURL)
            for report in reports {
                guard let safe = ContainerArchive.safeRelativePath(
                    report.path.replacingOccurrences(of: ":", with: "_")) else { continue }
                try writer.addFile(safe, data: report.data)
            }
            try writer.finish()
            capturedFile = crashArchiveURL
            diagNote = L("Bundled %d report(s).", reports.count)
            exporting = true
        } catch {
            diagNote = (error as? LocalizedError)?.errorDescription ?? String(describing: error)
        }
    }

    private var crashArchiveURL: URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("sideinstaller-crash-reports-\(UUID().uuidString).zip")
    }
}

struct FileURLDocument: FileDocument {
    static var readableContentTypes: [UTType] = [.zip, .plainText, .data]
    let url: URL
    init(url: URL) { self.url = url }
    init(configuration: ReadConfiguration) throws {
        guard let data = configuration.file.regularFileContents else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("sideinstaller-import-\(UUID().uuidString)")
        try data.write(to: tmp)
        self.url = tmp
    }
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        try FileWrapper(url: url, options: .immediate)
    }
}
