import SwiftUI

/// A machine-readable copy of what TripSplit holds about the signed-in account, for the
/// access/portability request the privacy policy promises. Shared trips are included in
/// full because their expenses and settlements are part of the user's own records.
struct AccountDataExport: Encodable {
    struct Account: Encodable {
        let userID: String
        let email: String?
    }

    struct PrivacyChoices: Encodable {
        let usageMeasurementEnabled: Bool
        let cloudReceiptScanningAllowed: Bool
        let aiItineraryPlanningAllowed: Bool
    }

    let exportedAt: Date
    let policyVersion: String
    let account: Account
    let profile: UserProfile
    let privacyChoices: PrivacyChoices
    let blockedUserIDs: [UUID]
    let trips: [Trip]
    /// Feed posts the user wrote, across every trip they can still read.
    let feedPosts: [FeedPost]
    let note = "Photos are listed by their storage path. Email support@tripsplit.app for copies of the image files."

    /// Pretty-printed JSON with ISO 8601 dates, written with file protection because it
    /// contains the same financial records as the trip cache.
    func write(to directory: URL = FileManager.default.temporaryDirectory) throws -> URL {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let day = exportedAt.formatted(.iso8601.year().month().day())
        let url = directory.appendingPathComponent("TripSplit-data-\(day).json")
        try encoder.encode(self).write(to: url, options: [.atomic, .completeFileProtection])
        return url
    }
}

/// Pushed from Settings → Download my data.
struct DownloadDataView: View {
    @Environment(AuthStore.self) private var auth
    @Environment(TripStore.self) private var store
    @AppStorage("onboardingAnalyticsEnabled") private var analyticsEnabled = true

    @State private var isPreparing = false
    @State private var exportURL: URL?
    @State private var errorMessage: String?

    var body: some View {
        List {
            Section {
                Text("Creates a JSON file with your profile, privacy choices, every trip you belong to (expenses, settlements, itineraries and comments), and the feed posts you wrote.")
                Text("Photos are listed by reference, not embedded. The file contains financial details about you and other trip members, so share it carefully.")
                    .foregroundStyle(.secondary)
            }
            .font(.app(.footnote))

            Section {
                if let exportURL {
                    ShareLink(item: exportURL) {
                        Label("Save or share file", systemImage: "square.and.arrow.up")
                    }
                } else if isPreparing {
                    ProgressView("Preparing your data…")
                } else {
                    Button("Prepare my data") { prepare() }
                }
                if let errorMessage {
                    Text(verbatim: errorMessage)
                        .font(.app(.footnote))
                        .foregroundStyle(Theme.negative)
                }
            } footer: {
                if exportURL != nil {
                    Text("The file is removed from this device when you leave this page.")
                }
            }
        }
        .navigationTitle("Download my data")
        .navigationBarTitleDisplayMode(.inline)
        .onDisappear {
            if let exportURL { try? FileManager.default.removeItem(at: exportURL) }
        }
    }

    private func prepare() {
        isPreparing = true
        errorMessage = nil
        let userID = store.currentUser.id
        Task {
            defer { isPreparing = false }
            do {
                // A failed save means the cloud copy is behind; export what the user sees.
                let trips = store.trips
                guard let token = try await store.authorizedAccessToken() else {
                    throw AuthError(message: "Sign in to download your data.")
                }
                var posts: [FeedPost] = []
                for trip in trips {
                    let tripPosts = try await store.withFreshTokenIfNeeded(initialToken: token) { token in
                        try await FeedRepository.shared.fetch(tripID: trip.id, accessToken: token)
                    }
                    posts.append(contentsOf: tripPosts.filter { $0.authorID == userID })
                }
                guard store.currentUser.id == userID else { return }
                let export = AccountDataExport(
                    exportedAt: Date(),
                    policyVersion: LegalDocument.privacyPolicy.version,
                    account: .init(userID: userID.uuidString.lowercased(), email: auth.email),
                    profile: store.userProfile,
                    privacyChoices: .init(
                        usageMeasurementEnabled: analyticsEnabled,
                        cloudReceiptScanningAllowed: AIConsentPreferences.isGranted(.receiptProcessing, userID: userID),
                        aiItineraryPlanningAllowed: AIConsentPreferences.isGranted(.itineraryGeneration, userID: userID)
                    ),
                    blockedUserIDs: store.blockedUserIDs.sorted { $0.uuidString < $1.uuidString },
                    trips: trips,
                    feedPosts: posts
                )
                exportURL = try export.write()
            } catch {
                errorMessage = (error as? AuthError)?.message
                    ?? "Your data could not be prepared. Check your connection and try again."
            }
        }
    }
}
