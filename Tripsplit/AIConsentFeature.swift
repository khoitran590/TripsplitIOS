import CoreLocation
import SwiftUI

enum AIConsentPurpose: String, CaseIterable, Identifiable {
    case receiptProcessing = "receipt_processing"
    case itineraryGeneration = "itinerary_generation"

    nonisolated var id: String { rawValue }

    /// Provider changes require fresh consent only for the affected purpose. Keeping these
    /// versions separate prevents a receipt-provider update from disrupting itinerary AI.
    nonisolated var consentVersion: String {
        switch self {
        case .receiptProcessing: "2026-08-05"
        case .itineraryGeneration: "2026-08-06"
        }
    }

    var title: String {
        switch self {
        case .receiptProcessing: "Cloud-assisted receipt scanning"
        case .itineraryGeneration: "AI itinerary planning"
        }
    }

    var disclosure: String {
        switch self {
        case .receiptProcessing:
            "TripSplit will send the receipt photo to Anthropic Claude to identify line items, tax, tip, and totals. If Claude cannot complete the scan, TripSplit will send the photo to Google Gemini as a backup. If you decline, Apple Vision will scan entirely on this device and you can enter anything manually."
        case .itineraryGeneration:
            "TripSplit will send the trip destination, dates, budget, and existing itinerary text to Anthropic Claude, which may search the web to suggest current places and activities or clarify ambiguous place names for Map pins. If Claude cannot draft a plan, TripSplit may send planning details to Google Gemini as a backup, which may use Google Search grounding. Pin coordinates always come from Apple MapKit. If you decline, you can continue building the itinerary manually."
        }
    }

    var providerSummary: String {
        switch self {
        case .receiptProcessing: "Anthropic Claude (primary) and Google Gemini (backup)"
        case .itineraryGeneration: "Anthropic Claude with web search (primary) and Google Gemini with Google Search grounding (backup)"
        }
    }
}

enum AIConsentPreferences {
    nonisolated static func hasDecision(_ purpose: AIConsentPurpose, userID: UUID) -> Bool {
        let value = UserDefaults.standard.string(forKey: key(purpose, userID: userID))
        return value == purpose.consentVersion || value == "declined:\(purpose.consentVersion)"
    }

    nonisolated static func isGranted(_ purpose: AIConsentPurpose, userID: UUID) -> Bool {
        UserDefaults.standard.string(forKey: key(purpose, userID: userID)) == purpose.consentVersion
    }

    nonisolated static func setGranted(_ granted: Bool, purpose: AIConsentPurpose, userID: UUID) {
        let storageKey = key(purpose, userID: userID)
        if granted {
            UserDefaults.standard.set(purpose.consentVersion, forKey: storageKey)
        } else {
            UserDefaults.standard.set("declined:\(purpose.consentVersion)", forKey: storageKey)
        }
    }

    nonisolated private static func key(_ purpose: AIConsentPurpose, userID: UUID) -> String {
        "tripsplit.aiConsent.\(userID.uuidString.lowercased()).\(purpose.rawValue)"
    }
}

actor AIConsentService {
    static let shared = AIConsentService()

    nonisolated static func userFacingErrorMessage(
        data: Data,
        statusCode: Int,
        purpose: AIConsentPurpose
    ) -> String {
        let rawResponse = String(data: data, encoding: .utf8) ?? ""
        let normalized = rawResponse.lowercased()

        if statusCode == 404
            || normalized.contains("pgrst202")
            || normalized.contains("schema cache")
            || normalized.contains("could not find the function") {
            let fallback = purpose == .receiptProcessing
                ? "Use On-Device Scan"
                : "Continue Without AI"
            return "Cloud AI is temporarily unavailable. Choose \(fallback) below and try again later."
        }

        if statusCode == 401 || statusCode == 403 {
            return "Your session could not authorize this privacy choice. Sign in again and retry."
        }

        if statusCode >= 500 {
            return "Cloud AI is temporarily unavailable. Your data was not sent. Try again later."
        }

        return ReceiptStorage.messageField(from: rawResponse)
            ?? "Your privacy choice could not be saved. Your data was not sent."
    }

    func setConsent(_ granted: Bool, purpose: AIConsentPurpose, accessToken: String) async throws {
        _ = try await rpc("set_ai_consent", purpose: purpose, accessToken: accessToken, body: [
            "p_purpose": purpose.rawValue,
            "p_consent_version": purpose.consentVersion,
            "p_granted": granted,
        ])
    }

    /// The server's record for the current consent version. The Edge Functions enforce
    /// this same check, so it is the truth when another device granted or revoked.
    func hasConsent(_ purpose: AIConsentPurpose, accessToken: String) async throws -> Bool {
        let data = try await rpc("has_ai_consent", purpose: purpose, accessToken: accessToken, body: [
            "p_purpose": purpose.rawValue,
            "p_consent_version": purpose.consentVersion,
        ])
        return try JSONDecoder().decode(Bool.self, from: data)
    }

    /// Hydrates device-local `AIConsentPreferences` from the server so returning users
    /// signing in on a new device aren't re-prompted for AI disclosures they already granted.
    func syncLocalPreferences(userID: UUID, accessToken: String) async {
        for purpose in AIConsentPurpose.allCases {
            guard !AIConsentPreferences.hasDecision(purpose, userID: userID) else { continue }
            if let granted = try? await hasConsent(purpose, accessToken: accessToken), granted {
                AIConsentPreferences.setGranted(true, purpose: purpose, userID: userID)
            }
        }
    }

    private func rpc(_ name: String, purpose: AIConsentPurpose, accessToken: String,
                     body: [String: Any]) async throws -> Data {
        guard let url = URL(string: "\(SupabaseConfig.url)/rest/v1/rpc/\(name)") else {
            throw AuthError(message: "Supabase isn't configured.")
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue(SupabaseConfig.anonKey, forHTTPHeaderField: "apikey")
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, response) = try await BackendSecurity.secureSession.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            let status = (response as? HTTPURLResponse)?.statusCode ?? -1
            throw AuthError(
                message: Self.userFacingErrorMessage(data: data, statusCode: status, purpose: purpose),
                statusCode: status
            )
        }
        return data
    }
}

/// Contextual, unbundled consent shown before the first transfer for each AI purpose.
struct AIConsentDisclosureView: View {
    let purpose: AIConsentPurpose
    let onDecision: (Bool) -> Void

    @Environment(TripStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var isSaving = false
    @State private var errorMessage: String?
    @State private var showPrivacyPolicy = false

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    Image(systemName: "sparkles.rectangle.stack.fill")
                        .font(.system(size: 42))
                        .foregroundStyle(Theme.accent)

                    Text(LocalizedStringKey(purpose.title))
                        .font(.app(.title2, .bold))
                    Text(LocalizedStringKey(purpose.disclosure))
                        .font(.app(.body))
                    Label("Providers: \(purpose.providerSummary)", systemImage: "network")
                        .font(.app(.subheadline))
                    Text("TripSplit does not use this content for advertising and does not log receipt images, receipt text, or itinerary prompts. Provider handling is described in the Privacy Policy.")
                        .font(.app(.footnote))
                        .foregroundStyle(.secondary)

                    Button("Read Privacy Policy") { showPrivacyPolicy = true }
                        .font(.app(.subheadline, .semibold))

                    if let errorMessage {
                        Text(verbatim: errorMessage)
                            .font(.app(.footnote))
                            .foregroundStyle(Theme.negative)
                    }

                    Button { save(granted: true) } label: {
                        Label("Allow Cloud AI", systemImage: "checkmark.shield.fill")
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 12)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(isSaving)

                    Button { save(granted: false) } label: {
                        Text(purpose == .receiptProcessing ? "Use On-Device Scan" : "Continue Without AI")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    .disabled(isSaving)
                }
                .padding(24)
            }
            .navigationTitle("AI Privacy")
            .navigationBarTitleDisplayMode(.inline)
            .interactiveDismissDisabled(isSaving)
            .sheet(isPresented: $showPrivacyPolicy) { PrivacyPolicyView() }
        }
    }

    private func save(granted: Bool) {
        guard !isSaving else { return }
        isSaving = true
        errorMessage = nil
        Task {
            do {
                if let token = try await store.authorizedAccessToken() {
                    if granted {
                        try await AIConsentService.shared.setConsent(true, purpose: purpose, accessToken: token)
                    } else {
                        // A declined transfer is safe immediately. Persist revocation
                        // best-effort so another client cannot use an older grant.
                        try? await AIConsentService.shared.setConsent(false, purpose: purpose, accessToken: token)
                    }
                } else if granted {
                    throw AuthError(message: "Sign in before enabling cloud AI.")
                }
                AIConsentPreferences.setGranted(granted, purpose: purpose, userID: store.currentUser.id)
                onDecision(granted)
                dismiss()
            } catch {
                errorMessage = (error as? AuthError)?.message ?? "Your privacy choice could not be saved."
            }
            isSaving = false
        }
    }
}

struct AIPrivacyChoicesView: View {
    @AppStorage("onboardingAnalyticsEnabled") private var analyticsEnabled = true
    @Environment(TripStore.self) private var store
    @Environment(\.openURL) private var openURL
    @Environment(\.scenePhase) private var scenePhase
    @State private var workingPurpose: AIConsentPurpose?
    @State private var allowingPurpose: AIConsentPurpose?
    @State private var message: String?
    /// Mirrors `AIConsentPreferences`, which is plain UserDefaults and so not observable.
    @State private var granted: [AIConsentPurpose: Bool] = [:]
    @State private var locationStatus = CLLocationManager().authorizationStatus
    @State private var hasSearchHistory = AIPrivacyChoicesView.storedSearchHistory

    private static var storedSearchHistory: Bool {
        TripStore.searchHistoryKeys.contains { UserDefaults.standard.object(forKey: $0) != nil }
    }

    var body: some View {
        List {
            Section {
                Toggle("Help improve onboarding", isOn: $analyticsEnabled)
            } header: {
                Text("Usage measurement")
            } footer: {
                Text("Shares onboarding and guide actions and completion timing with TripSplit. No names, trip details, receipt contents, or financial amounts are included. Turning this off clears unsent events and stops future collection.")
            }

            Section {
                ForEach(AIConsentPurpose.allCases) { purpose in
                    let isGranted = granted[purpose] ?? false
                    HStack {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(LocalizedStringKey(purpose.title))
                            Text(isGranted ? LocalizedStringKey("Allowed") : LocalizedStringKey("Not allowed"))
                                .font(.app(.caption)).foregroundStyle(.secondary)
                        }
                        Spacer()
                        if workingPurpose == purpose {
                            ProgressView()
                        } else if isGranted {
                            Button("Revoke", role: .destructive) { revoke(purpose) }
                                // Names the purpose so the two identical buttons are
                                // distinguishable in the VoiceOver rotor and Voice Control.
                                .accessibilityLabel(Text("Revoke \(Text(LocalizedStringKey(purpose.title)))"))
                        } else {
                            // Opens the same disclosure the feature shows on first use,
                            // so consent given here is as informed as consent given there.
                            Button("Allow") { allowingPurpose = purpose }
                                .accessibilityLabel(Text("Allow \(Text(LocalizedStringKey(purpose.title)))"))
                        }
                    }
                }
            } header: {
                Text("Cloud AI")
            } footer: {
                Text("Revocation blocks future cloud transfers. On-device and manual features remain available.")
            }
            if let message { Section { Text(verbatim: message).foregroundStyle(Theme.negative) } }

            Section {
                LabeledContent("Location access") { Text(locationStatusLabel) }
                Button("Open iOS Settings") {
                    if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
                }
            } header: {
                Text("Location")
            } footer: {
                Text("Used to center the map and show nearby places. TripSplit does not store your device location. Location access is changed in iOS Settings.")
            }

            Section {
                Button("Clear search history", role: .destructive) {
                    for key in TripStore.searchHistoryKeys { UserDefaults.standard.removeObject(forKey: key) }
                    hasSearchHistory = false
                }
                .disabled(!hasSearchHistory)
            } header: {
                Text("Search history")
            } footer: {
                Text(hasSearchHistory
                     ? LocalizedStringKey("Recent Map and Explore searches are kept on this device only. Signing out also clears them.")
                     : LocalizedStringKey("No recent searches are stored on this device."))
            }
        }
        .navigationTitle("Privacy & AI")
        .onChange(of: analyticsEnabled) { _, enabled in OnboardingAnalytics.shared.setEnabled(enabled) }
        .onChange(of: scenePhase) { _, phase in
            // Returning from iOS Settings may have changed the permission.
            if phase == .active { locationStatus = CLLocationManager().authorizationStatus }
        }
        .sheet(item: $allowingPurpose) { purpose in
            AIConsentDisclosureView(purpose: purpose) { _ in readLocalConsent() }
        }
        .task { await syncConsentFromServer() }
    }

    private var locationStatusLabel: LocalizedStringKey {
        switch locationStatus {
        case .authorizedAlways, .authorizedWhenInUse: "Allowed"
        case .notDetermined: "Not asked yet"
        default: "Not allowed"
        }
    }

    private func readLocalConsent() {
        let userID = store.currentUser.id
        for purpose in AIConsentPurpose.allCases {
            granted[purpose] = AIConsentPreferences.isGranted(purpose, userID: userID)
        }
    }

    /// Consent is cached per device, so a grant or revocation made on another device
    /// would otherwise show the wrong state here. A purpose with no local decision and
    /// no server grant is left undecided, so its feature still asks on first use.
    private func syncConsentFromServer() async {
        readLocalConsent()
        let userID = store.currentUser.id
        guard let token = try? await store.authorizedAccessToken() else { return }
        for purpose in AIConsentPurpose.allCases {
            guard let serverGranted = try? await AIConsentService.shared.hasConsent(purpose, accessToken: token),
                  store.currentUser.id == userID else { continue }
            let localGranted = AIConsentPreferences.isGranted(purpose, userID: userID)
            if serverGranted != localGranted, serverGranted || localGranted {
                AIConsentPreferences.setGranted(serverGranted, purpose: purpose, userID: userID)
            }
        }
        readLocalConsent()
    }

    private func revoke(_ purpose: AIConsentPurpose) {
        workingPurpose = purpose
        message = nil
        Task {
            do {
                guard let token = try await store.authorizedAccessToken() else {
                    throw AuthError(message: "Sign in to update this choice.")
                }
                try await AIConsentService.shared.setConsent(false, purpose: purpose, accessToken: token)
                AIConsentPreferences.setGranted(false, purpose: purpose, userID: store.currentUser.id)
                readLocalConsent()
            } catch {
                message = (error as? AuthError)?.message ?? "Your privacy choice could not be saved."
            }
            workingPurpose = nil
        }
    }
}
