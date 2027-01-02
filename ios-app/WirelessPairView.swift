import Foundation
import SideInstallerFFI
import SwiftUI

private let wirelessPairServiceTypes = [
    "_remotepairing-manual-pairing._tcp.",
    "_remotepairing._tcp.",
    "_remotepairing-pairable-host._tcp.",
]

/// Thread-safe bridge for the C PIN callback invoked by the Rust core.
private enum WirelessPairPINBridge {
    static let lock = NSLock()
    static var handler: ((String?) -> Void)?

    static let callback: @convention(c) (UnsafeMutablePointer<CChar>?, Int, UnsafeMutableRawPointer?) -> Int32 = { buf, length, _ in
        guard let buf, length > 1 else { return 0 }
        let sem = DispatchSemaphore(value: 0)
        var reply: String?
        lock.lock()
        handler = { code in
            reply = code
            sem.signal()
        }
        lock.unlock()
        Task { @MainActor in
            WirelessPairModel.shared.askPIN()
        }
        if sem.wait(timeout: .now() + 120) == .timedOut {
            lock.lock()
            self.handler = nil
            lock.unlock()
            return 0
        }
        lock.lock()
        handler = nil
        lock.unlock()
        guard let code = reply?.trimmingCharacters(in: .whitespacesAndNewlines), !code.isEmpty else { return 0 }
        let bytes = Array(code.utf8.prefix(length - 1))
        for (i, byte) in bytes.enumerated() { buf[i] = CChar(bitPattern: byte) }
        buf[bytes.count] = 0
        return 1
    }

    static func answer(_ code: String?) {
        lock.lock()
        let handler = self.handler
        self.handler = nil
        lock.unlock()
        handler?(code)
    }
}

/// SideStore-style Wireless Pairing: discover RPPairing hosts on the local
/// network (Apple TV, Vision Pro, another iPhone) over Bonjour and run the
/// client handshake to obtain a pairing file, or advertise this iPhone so
/// another device can pair with it.
struct WirelessPairView: View {
    @StateObject private var model = WirelessPairModel.shared
    @EnvironmentObject private var engine: Engine

    var body: some View {
        Form {
            Section {
                Text(model.status)
                    .font(.subheadline)
                if let error = model.errorMessage {
                    Text(error)
                        .font(.caption)
                        .foregroundStyle(.red)
                }
                if let paired = model.pairedDevice {
                    Label(L("Paired with %@. The pairing file is saved on this iPhone.", paired),
                          systemImage: "checkmark.seal.fill")
                        .font(.caption)
                        .foregroundStyle(.green)
                }
            } header: {
                Text(L("Wireless Pairing"))
            } footer: {
                Text(L("Both devices must be on the same Wi-Fi network, with Local Network permission enabled."))
            }

            Section {
                Button {
                    model.startDiscovery()
                } label: {
                    Label(L("Scan for devices"), systemImage: "antenna.radiowaves.left.and.right")
                }
                .disabled(model.isWorking)
                if model.scanning {
                    ProgressView(L("Searching…"))
                }
                if model.targets.isEmpty && !model.scanning {
                    Text(L("No devices found yet. Turn on Remote Pairing on the other device, then scan again."))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                ForEach(model.targets) { target in
                    HStack(spacing: 10) {
                        Image(systemName: target.symbol)
                            .foregroundStyle(Theme.accent)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(target.name)
                                .font(.subheadline.weight(.medium))
                            Text("\(target.typeBadge) · \(target.host):\(target.port)")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                        Spacer(minLength: 0)
                        Button(L("Pair")) {
                            Task { await model.pair(to: target) }
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .disabled(model.isWorking || target.host.isEmpty || target.port == 0)
                    }
                    .padding(.vertical, 2)
                }
            } header: {
                Text(L("Devices on this network"))
            }

            Section {
                HStack {
                    TextField(L("Host or IP"), text: $model.manualHost)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                    TextField(L("Port"), text: $model.manualPort)
                        .keyboardType(.numberPad)
                        .frame(width: 80)
                        .multilineTextAlignment(.trailing)
                }
                Button {
                    Task { await model.pairManual() }
                } label: {
                    Label(L("Connect to host"), systemImage: "link")
                }
                .disabled(model.isWorking || model.manualHost.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            } header: {
                Text(L("Manual connection"))
            } footer: {
                Text(L("Use the address and port shown by Remote Pairing on the other device if Bonjour doesn't list it."))
            }

            Section {
                Button {
                    if model.hostAdvertising {
                        PairingController.shared.softCancel()
                        model.hostAdvertising = false
                        model.status = L("Pairing server stopped.")
                    } else {
                        PairingController.shared.start()
                        model.hostAdvertising = true
                        model.status = L("Advertising this iPhone. Approve the pairing code in Settings on the other device.")
                    }
                } label: {
                    Label(model.hostAdvertising ? L("Stop Pairing Server") : L("Start Pairing Server"),
                          systemImage: model.hostAdvertising ? "stop.circle" : "antenna.radiowaves.left.and.right")
                }
                .disabled(engine.isRunning)
            } header: {
                Text(L("Pair with this iPhone"))
            } footer: {
                Text(L("Advertises this iPhone as a pairable host, like Settings › Developer Mode › Enable Remote Pairing. The other device prompts for a code."))
            }
        }
        .navigationTitle(L("Wireless Pairing"))
        .navigationBarTitleDisplayMode(.inline)
        .alert(L("Enter pairing code"), isPresented: $model.showPINPrompt) {
            TextField(L("6-digit code"), text: $model.pinEntry)
                .keyboardType(.numberPad)
            Button(L("Pair")) { model.submitPIN() }
            Button(L("Cancel"), role: .cancel) { model.cancelPIN() }
        } message: {
            Text(L("Type the 6-digit code shown on the other device's screen."))
        }
        .onAppear { model.refresh() }
        .onDisappear { model.stopDiscovery() }
    }
}

/// One Bonjour-discovered RPPairing host.
struct WirelessPairTarget: Identifiable, Hashable {
    let id: String
    let name: String
    let typeBadge: String
    let host: String
    let port: UInt16
    let model: String?

    var symbol: String {
        if typeBadge.contains("Manual") { return "tv.fill" }
        if typeBadge.contains("Host") { return "macbook.and.iphone" }
        return "antenna.radiowaves.left.and.right"
    }
}

@MainActor
final class WirelessPairModel: ObservableObject {
    nonisolated static let shared = WirelessPairModel()

    @Published private(set) var targets: [WirelessPairTarget] = []
    @Published private(set) var scanning = false
    @Published private(set) var isWorking = false
    @Published var status = L("Ready to pair wirelessly.")
    @Published var errorMessage: String?
    @Published var pairedDevice: String?
    @Published var hostAdvertising = false
    @Published var manualHost = ""
    @Published var manualPort = "65527"
    @Published var showPINPrompt = false
    @Published var pinEntry = ""

    private lazy var browser = BonjourBrowser()
    private var discoveryTask: Task<Void, Never>?

    func refresh() {
        status = L("On the other device, open Settings › Developer Mode › Enable Remote Pairing, then scan.")
        startDiscovery()
    }

    // MARK: Discovery

    func startDiscovery() {
        scanning = true
        errorMessage = nil
        targets = []
        browser.start(on: self)
        discoveryTask?.cancel()
        discoveryTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            guard !Task.isCancelled else { return }
            scanning = false
        }
    }

    func stopDiscovery() {
        scanning = false
        discoveryTask?.cancel()
        discoveryTask = nil
        browser.stop()
    }

    fileprivate func add(_ target: WirelessPairTarget) {
        guard !targets.contains(where: { $0.id == target.id }) else { return }
        targets.append(target)
        targets.sort { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    // MARK: Handshake

    func pairManual() {
        let host = manualHost.trimmingCharacters(in: .whitespacesAndNewlines)
        let port = UInt16(manualPort.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
        guard !host.isEmpty, port > 0 else {
            errorMessage = L("Enter the other device's address and port.")
            return
        }
        Task { await pair(host: host, port: port, name: host) }
    }

    func pair(to target: WirelessPairTarget) async {
        await pair(host: target.host, port: target.port, name: target.name)
    }

    private func pair(host: String, port: UInt16, name: String) async {
        guard !isWorking else { return }
        isWorking = true
        errorMessage = nil
        pairedDevice = nil
        status = L("Connecting to %@…", name)
        let outPath = PrivateStore.pairingFile.path
        let cb = WirelessPairPINBridge.callback

        let outcome = await Task.detached(priority: .userInitiated) {
            var device: UnsafeMutablePointer<CChar>?
            var error: UnsafeMutablePointer<CChar>?
            let rc: Int32 = host.withCString { h in
                outPath.withCString { out in
                    si_pairing_connect_client(h, port, out, cb, nil, &device, &error)
                }
            }
            let deviceName = device.map { String(cString: $0) }
            let errorText = error.map { String(cString: $0) }
            device.map { si_string_free($0) }
            error.map { si_string_free($0) }
            return (rc, deviceName, errorText)
        }.value

        isWorking = false
        showPINPrompt = false
        if outcome.0 == 0 {
            let peer = outcome.1 ?? name
            pairedDevice = peer
            status = L("Paired with %@.", peer)
            Engine.shared.log("Wireless pairing succeeded with \(peer)")
        } else {
            let text = outcome.2 ?? "rc=\(outcome.0)"
            errorMessage = text
            status = L("Wireless pairing failed.")
            Engine.shared.log("Wireless pairing failed: \(text)")
        }
    }

    // MARK: PIN prompt

    fileprivate func askPIN() {
        pinEntry = ""
        showPINPrompt = true
    }

    func submitPIN() {
        let code = pinEntry.trimmingCharacters(in: .whitespacesAndNewlines)
        showPINPrompt = false
        pinEntry = ""
        WirelessPairPINBridge.answer(code)
    }

    func cancelPIN() {
        showPINPrompt = false
        pinEntry = ""
        WirelessPairPINBridge.answer(nil)
    }
}

/// Browses the three RPPairing Bonjour service types and resolves each
/// instance to its host, port and TXT metadata.
private final class BonjourBrowser: NSObject, NetServiceBrowserDelegate, NetServiceDelegate {
    private var browsers: [NetServiceBrowser] = []
    private var resolving: Set<NetService> = []
    weak var model: WirelessPairModel?

    func start(on model: WirelessPairModel) {
        stop()
        self.model = model
        for type in wirelessPairServiceTypes {
            let browser = NetServiceBrowser()
            browser.delegate = self
            browser.searchForServices(ofType: type, inDomain: "local.")
            browsers.append(browser)
        }
    }

    func stop() {
        for browser in browsers {
            browser.delegate = nil
            browser.stop()
        }
        browsers = []
        for service in resolving { service.delegate = nil; service.stop() }
        resolving = []
        model = nil
    }

    func netServiceBrowser(_ browser: NetServiceBrowser,
                           didFind service: NetService,
                           moreComing: Bool) {
        guard !resolving.contains(service) else { return }
        resolving.insert(service)
        service.delegate = self
        service.resolve(withTimeout: 3)
    }

    func netServiceDidResolveAddress(_ sender: NetService) {
        defer {
            sender.delegate = nil
            sender.stop()
            resolving.remove(sender)
        }
        let txt = sender.txtRecordData().map { NetService.dictionary(fromTXTRecord: $0) } ?? [:]
        let name = txt["name"].flatMap { String(data: $0, encoding: .utf8) }
            .flatMap { $0.isEmpty ? nil : $0 } ?? sender.name
        let deviceModel = txt["model"].flatMap { String(data: $0, encoding: .utf8) }
        let host = sender.hostName ?? ""
        let port = UInt16(max(0, sender.port))
        let badge = badge(for: sender.type)
        let target = WirelessPairTarget(id: "\(sender.type)|\(sender.name)|\(sender.domain)",
                                        name: name, typeBadge: badge,
                                        host: host, port: port, model: deviceModel)
        Task { @MainActor in
            self.model?.add(target)
        }
    }

    func netService(_ sender: NetService, didNotResolve errorDict: [String: NSNumber]) {
        resolving.remove(sender)
    }

    private func badge(for type: String) -> String {
        if type.contains("manual-pairing") { return L("Apple TV / Manual") }
        if type.contains("pairable-host") { return L("Pairable Host") }
        return L("Remote Device")
    }
}
