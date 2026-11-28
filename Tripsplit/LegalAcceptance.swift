import SwiftUI

/// Tracks which version of the Terms of Use and Privacy Policy each account has been
/// shown on this device, so a changed document is announced once instead of silently.
/// The record is device-local: a new device shows the notice once for an existing account.
enum LegalAcceptance {
    /// The newer of the two document versions (ISO dates, so string order is date order).
    nonisolated static var currentVersion: String {
        max(LegalDocument.termsOfUse.version, LegalDocument.privacyPolicy.version)
    }

    private nonisolated static let signUpKey = "tripsplit.legal.signUp"

    private nonisolated static func key(_ userID: UUID) -> String {
        "tripsplit.legal.acknowledged.\(userID.uuidString.lowercased())"
    }

    /// Creating an account accepts the current terms (the sign-up card says so). The
    /// account's UUID may not exist yet while email confirmation is pending, so the
    /// agreement is remembered by email and adopted on first sign-in.
    nonisolated static func recordSignUp(email: String, defaults: UserDefaults = .standard) {
        defaults.set("\(currentVersion)|\(BackendSecurity.normalizedEmail(email))", forKey: signUpKey)
    }

    nonisolated static func needsNotice(userID: UUID, email: String?, defaults: UserDefaults = .standard) -> Bool {
        if defaults.string(forKey: key(userID)) == currentVersion { return false }
        if let email, defaults.string(forKey: signUpKey) == "\(currentVersion)|\(BackendSecurity.normalizedEmail(email))" {
            defaults.removeObject(forKey: signUpKey)
            acknowledge(userID: userID, defaults: defaults)
            return false
        }
        return true
    }

    nonisolated static func acknowledge(userID: UUID, defaults: UserDefaults = .standard) {
        defaults.set(currentVersion, forKey: key(userID))
    }
}

/// A non-blocking notice above the app's content. It is a banner rather than a sheet so
/// it can't collide with the onboarding, invitation and profile sheets the root presents.
struct LegalUpdateBanner: View {
    var onAcknowledge: (() -> Void)? = nil
    @Environment(AuthStore.self) private var auth
    @Environment(TripStore.self) private var store
    @State private var acknowledgedVersion: String?
    @State private var shownDocument: ShownDocument?

    private enum ShownDocument: String, Identifiable {
        case terms, privacy
        var id: String { rawValue }
    }

    private var isVisible: Bool {
        // Demo mode drives App Store screenshots and UI tests; it has no real account.
        guard !AppStoreDemoData.isEnabled, acknowledgedVersion != LegalAcceptance.currentVersion else { return false }
        return LegalAcceptance.needsNotice(userID: store.currentUser.id, email: auth.email)
    }

    var body: some View {
        if isVisible {
            VStack(alignment: .leading, spacing: 6) {
                Text("Our Terms of Use and Privacy Policy have been updated. Continuing to use TripSplit means you accept them.")
                HStack(spacing: 16) {
                    Button("Terms of Use") { shownDocument = .terms }
                    Button("Privacy Policy") { shownDocument = .privacy }
                    Spacer()
                    Button("OK") {
                        LegalAcceptance.acknowledge(userID: store.currentUser.id)
                        acknowledgedVersion = LegalAcceptance.currentVersion
                        onAcknowledge?()
                    }
                    .fontWeight(.semibold)
                }
                .frame(minHeight: 44)
            }
            .font(.app(.footnote))
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(12)
            .background(Theme.surface, in: .rect(cornerRadius: 12))
            .accessibilityIdentifier("legal-update-notice")
            .sheet(item: $shownDocument) { document in
                LegalDocumentSheet(document: document == .terms ? .termsOfUse : .privacyPolicy)
            }
        }
    }
}
