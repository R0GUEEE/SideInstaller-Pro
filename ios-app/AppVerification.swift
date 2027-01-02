import Foundation

/// Which of IPAInspector's pre-install checks are active. Mirrors SideStore's
/// User Customizations › App Verification switches: a check that is turned off
/// stops being reported as a blocker or warning, so an app that trips it can
/// still be installed. Everything is on by default.
enum AppVerificationCheck: String, CaseIterable {
    case bundleID
    case platform
    case architecture
    case encryption
    case minimumOS
    case deviceFamily
    case extensionProfiles
    case extensionCount
    case unpackSize

    var title: String {
        switch self {
        case .bundleID:          return L("Bundle Identifier Check")
        case .platform:          return L("Platform Check")
        case .architecture:      return L("Architecture Check")
        case .encryption:        return L("Encryption Check")
        case .minimumOS:         return L("iOS Version Check")
        case .deviceFamily:      return L("Device Family Check")
        case .extensionProfiles: return L("Extension Profile Check")
        case .extensionCount:    return L("Extension Count Check")
        case .unpackSize:        return L("Unpacked Size Check")
        }
    }

    var detail: String {
        switch self {
        case .bundleID:          return L("Require CFBundleIdentifier in Info.plist.")
        case .platform:          return L("Require an iPhoneOS build.")
        case .architecture:      return L("Require an arm64 slice.")
        case .encryption:        return L("Refuse App Store FairPlay-encrypted executables.")
        case .minimumOS:         return L("Refuse builds whose minimum iOS is newer than this iPhone.")
        case .deviceFamily:      return L("Warn when the app does not list iPhone.")
        case .extensionProfiles: return L("Warn when an app extension has no profile of its own.")
        case .extensionCount:    return L("Warn when an app has many extensions (each costs an App ID).")
        case .unpackSize:        return L("Warn when the unpacked app is much larger than the archive.")
        }
    }
}

final class AppVerificationSettings: ObservableObject {
    static let shared = AppVerificationSettings()

    private static let prefix = "appVerification."

    /// Master switch, as in SideStore's "Disable All Verifications".
    @Published var disableAll: Bool { didSet { save(disableAll, "disableAll") } }
    @Published var checks: [AppVerificationCheck: Bool] {
        didSet {
            for (check, enabled) in checks {
                UserDefaults.standard.set(enabled, forKey: Self.prefix + check.rawValue)
            }
        }
    }

    private init() {
        let defaults = UserDefaults.standard
        func bool(_ key: String) -> Bool {
            defaults.object(forKey: Self.prefix + key) == nil ? true : defaults.bool(forKey: Self.prefix + key)
        }
        disableAll = bool("disableAll")
        var loaded: [AppVerificationCheck: Bool] = [:]
        for check in AppVerificationCheck.allCases { loaded[check] = bool(check.rawValue) }
        checks = loaded
    }

    func allows(_ check: AppVerificationCheck) -> Bool {
        disableAll ? false : (checks[check] ?? true)
    }

    func set(_ check: AppVerificationCheck, enabled: Bool) {
        checks[check] = enabled
    }

    func reset() {
        let defaults = UserDefaults.standard
        for key in defaults.dictionaryRepresentation().keys where key.hasPrefix(Self.prefix) {
            defaults.removeObject(forKey: key)
        }
        disableAll = false
        var restored: [AppVerificationCheck: Bool] = [:]
        for check in AppVerificationCheck.allCases { restored[check] = true }
        checks = restored
    }

    private func save(_ value: Bool, _ key: String) {
        UserDefaults.standard.set(value, forKey: Self.prefix + key)
    }

    var summary: String {
        if disableAll { return L("All off") }
        let on = checks.values.filter { $0 }.count
        return on == AppVerificationCheck.allCases.count
            ? L("All on")
            : L("%d of %d on", on, AppVerificationCheck.allCases.count)
    }
}
