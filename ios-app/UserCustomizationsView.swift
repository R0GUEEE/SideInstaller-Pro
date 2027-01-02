import SwiftUI

/// SideStore-style User Customizations: appearance/theme manager, anisette
/// identity controls and the per-check IPA verification switches. Everything
/// here takes effect without rebuilding or reinstalling the app.
struct UserCustomizationsView: View {
    @EnvironmentObject private var engine: Engine
    @ObservedObject private var themes = ThemeManager.shared
    @ObservedObject private var verification = AppVerificationSettings.shared
    @ObservedObject private var appSettings = AppSettings.shared

    /// Confirmation for discarding the stored anisette identity.
    @State private var confirmResetIdentity = false
    /// Short note shown after an action.
    @State private var note: String?

    var body: some View {
        Form {
            appearanceSection
            anisetteSection
            verificationSection
            backupSection
            resetSection
        }
        .navigationTitle(L("User Customizations"))
        .navigationBarTitleDisplayMode(.inline)
        .alert(L("Reset anisette identity?"), isPresented: $confirmResetIdentity) {
            Button(L("Reset"), role: .destructive) {
                engine.resetAnisetteIdentity()
                note = L("Anisette identity cleared. The next sign-in provisions a fresh one and Apple will ask for your verification code again.")
            }
            Button(L("Cancel"), role: .cancel) {}
        } message: {
            Text(L("This deletes the saved anisette identities and cached sign-in on this iPhone, keeping your signing certificate and pairing file. Signing in again makes a new identity, so Apple asks for two-factor verification once more."))
        }
        .overlay(alignment: .bottom) {
            if let note {
                Text(note)
                    .font(.caption)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 9)
                    .background(Capsule().fill(.ultraThinMaterial))
                    .padding(.bottom, 12)
                    .transition(.opacity)
                    .task(id: note) {
                        try? await Task.sleep(nanoseconds: 4_000_000_000)
                        withAnimation { self.note = nil }
                    }
            }
        }
    }

    // MARK: Appearance & themes

    private var appearanceSection: some View {
        Section {
            ForEach(ThemeChoice.allCases) { choice in
                Button {
                    themes.choice = choice
                } label: {
                    HStack(spacing: 12) {
                        Circle()
                            .fill(LinearGradient(colors: [choice.accent, choice.accent2],
                                                 startPoint: .topLeading, endPoint: .bottomTrailing))
                            .frame(width: 22, height: 22)
                        Text(choice.title)
                            .foregroundStyle(.primary)
                        Spacer()
                        if themes.choice == choice {
                            Image(systemName: "checkmark")
                                .foregroundStyle(Theme.accent)
                                .fontWeight(.semibold)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        } header: {
            Text(L("Appearance & Themes"))
        } footer: {
            Text(L("Accent colour for buttons, cards, badges and the backdrop. Takes effect immediately."))
        }
    }

    // MARK: Anisette

    private var anisetteSection: some View {
        Section {
            Button {
                engine.loadAnisetteServers()
                note = L("Refreshing the anisette server list…")
            } label: {
                Label(L("Refresh Anisette Servers"), systemImage: "arrow.clockwise")
            }
            Button(role: .destructive) {
                confirmResetIdentity = true
            } label: {
                Label(L("Reset Anisette Identity"), systemImage: "key.fill")
            }
            .disabled(engine.isRunning)
        } header: {
            Text(L("Anisette"))
        } footer: {
            Text(L("Resetting the identity makes a fresh Mac identity on the next sign-in. Apple asks for two-factor verification again, and the saved developer session is discarded."))
        }
    }

    // MARK: App verification

    private var verificationSection: some View {
        Section {
            Toggle(L("Disable All Verifications"), isOn: $verification.disableAll)
            if !verification.disableAll {
                ForEach(AppVerificationCheck.allCases, id: \.self) { check in
                    Toggle(isOn: Binding(
                        get: { verification.checks[check] ?? true },
                        set: { verification.set(check, enabled: $0) }
                    )) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(check.title)
                            Text(check.detail)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
        } header: {
            Text(L("App Verification"))
        } footer: {
            Text(L("Checks run before an .ipa is signed or installed. Turning one off lets SideInstaller try a build that would otherwise be stopped or flagged here.%@", verification.disableAll ? " " + L("All verifications are currently off.") : ""))
        }
    }

    // MARK: Backups

    private var backupSection: some View {
        Section {
            Toggle(L("Skip uncopyable backup files"), isOn: $appSettings.skipUncopyableBackupFiles)
        } header: {
            Text(L("Backups"))
        } footer: {
            Text(L("When an app container has a file SideInstaller can't read, leave it out of the ZIP instead of failing the whole export."))
        }
    }

    // MARK: Reset

    private var resetSection: some View {
        Section {
            Button(role: .destructive) {
                themes.choice = .noctis
                verification.reset()
                note = L("Appearance and verification checks restored to their defaults.")
            } label: {
                Label(L("Restore Default Customizations"), systemImage: "arrow.counterclockwise")
            }
        }
    }
}
