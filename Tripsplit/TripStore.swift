import SwiftUI
import Observation
import Combine
import UIKit

// MARK: - Trip Store

/// Latest-wins writer for the offline trips snapshot. Rapid UI mutations used to spawn
/// one detached full-array JSON encode/write each, allowing redundant work and an older
/// snapshot to finish after a newer one. This actor debounces writes and verifies the
/// caller's revision again after encoding before touching disk.
private actor TripsCacheWriter {
    private var latestRevision = 0
    private var pendingTask: Task<Void, Never>?

    func schedule(trips: [Trip], at url: URL, revision: Int) {
        guard revision > latestRevision else { return }
        latestRevision = revision
        pendingTask?.cancel()
        pendingTask = Task {
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled else { return }
            let data = await Task.detached(priority: .utility) {
                try? JSONEncoder().encode(trips)
            }.value
            guard !Task.isCancelled, revision == latestRevision, let data else { return }
            do {
                try data.write(to: url, options: [.atomic, .completeFileProtection])
                try FileManager.default.setAttributes(
                    [.protectionKey: FileProtectionType.complete],
                    ofItemAtPath: url.path
                )
            } catch {
                BackendSecurity.log("Protected trip cache write failed", error: error)
            }
        }
    }

    func cancel(through revision: Int) {
        // Ignore an older account-cancellation message if a newer account's scheduled
        // write reached the actor first.
        guard revision >= latestRevision else { return }
        latestRevision = revision
        pendingTask?.cancel()
        pendingTask = nil
    }
}

/// The app's in-memory source of truth for the current user and their trips.
/// All balance figures on the home screen are derived from here.
///
/// Main-actor isolated so its `@Observable` state (`trips`, `syncState`, `currentUser`, …)
/// is only ever mutated on the main thread. Network I/O still runs off-main because the
/// actual requests live in their own actors (`TripsRepository`, `ReceiptStorage`, …) and
/// the `await` points release the main thread. Mutating observable state off the main
/// thread (as the old non-isolated `persist`/`loadFromCloud` did) is undefined behavior
/// and was crashing the app right after sign-in once a trip needed re-syncing.
@Observable
@MainActor
final class TripStore {
    /// The home card always reports in USD, regardless of each trip's own currency.
    static let baseCurrency = "USD"

    var currentUser: Person
    var trips: [Trip]
    var blockedUserIDs: Set<UUID> = []
    @ObservationIgnored var hasLoadedBlockedUsers = false

    /// The signed-in user's profile photo, persisted across launches as JPEG data.
    var profileImageData: Data?

    /// The signed-in user's cloud-backed personal information (name, birthday, bio,
    /// visited places). Loaded from `public.profiles` on sign-in and saved back on edit;
    /// `displayName`/`avatarPath` are mirrored onto `currentUser`.
    var userProfile = UserProfile()

    /// Exchange rates with base USD (`usdRates["EUR"]` = EUR per 1 USD), used to
    /// convert each trip's currency into USD for the aggregated home card.
    var usdRates: [String: Double] = [:]

    /// The signed-in user's Supabase access token. Set by the app when the auth
    /// session changes; persistence to the cloud is skipped while this is nil.
    var accessToken: String?

    /// Called when Supabase rejects a request because the access token expired.
    @ObservationIgnored var refreshAccessToken: (() async throws -> String?)?

    /// Live cloud-sync status, surfaced in the UI so failed saves aren't silent.
    enum SyncState: Equatable { case idle, syncing, failed }
    var syncState: SyncState = .idle

    /// State of the latest cloud read. This is separate from `syncState`, which only
    /// describes writes, so an unreachable server is never mistaken for an empty account.
    enum CloudLoadState: Equatable {
        case idle, loading, loaded
        case failed(String)
    }
    var cloudLoadState: CloudLoadState = .idle
    @ObservationIgnored private var cloudLoadRevision = 0

    /// A user-facing reason for the most recent sync failure (e.g. an expired session),
    /// shown in the failure banner. Nil for generic server/HTTP failures.
    var syncErrorMessage: String?

    /// Number of in-flight cloud saves. The "Saving to cloud…" banner is only shown when a
    /// save is still running after a short grace period — flipping `syncState` synchronously
    /// on every tap inserted/removed the banner (a full home-screen relayout) twice per
    /// mutation, which is what made buttons feel laggy.
    @ObservationIgnored private var activeSaveCount = 0

    /// Persistence is latest-wins per trip. A burst of edits gets one cloud write after a
    /// short debounce; edits arriving during a request are serialized into one follow-up
    /// request, so an older response can never overwrite a newer snapshot.
    @ObservationIgnored private var pendingTripSaves: [Trip.ID: Trip] = [:]
    @ObservationIgnored private var tripSaveRevisions: [Trip.ID: Int] = [:]
    @ObservationIgnored private var tripSaveTasks: [Trip.ID: Task<Void, Never>] = [:]
    @ObservationIgnored private var tripSaveWorkerIDs: [Trip.ID: UUID] = [:]

    /// The offline cache is also debounced and revisioned so rapid edits don't repeatedly
    /// encode the complete trips array or finish writes out of order.
    @ObservationIgnored private let cacheWriter = TripsCacheWriter()
    @ObservationIgnored private var cacheRevision = 0

    /// Marks a cloud save as started; shows the syncing banner only if it's still running
    /// after 400 ms so quick saves never cause layout churn.
    private func beginSyncActivity() {
        activeSaveCount += 1
        Task {
            try? await Task.sleep(for: .milliseconds(400))
            if activeSaveCount > 0 && syncState != .failed { syncState = .syncing }
        }
    }

    /// Marks a cloud save as finished, updating the visible state once nothing is in flight.
    private func endSyncActivity(failed: Bool, message: String? = nil) {
        activeSaveCount = max(0, activeSaveCount - 1)
        if failed {
            syncState = .failed
            syncErrorMessage = message
        } else if activeSaveCount == 0 {
            syncState = .idle
            syncErrorMessage = nil
        }
    }

    /// Builds the failure-banner subtitle. Client-side problems (session/network, which
    /// carry no HTTP status) already have a meaningful message. For a server rejection
    /// (401/403 — where an unauthenticated write surfaces), it probes whether the session
    /// is actually accepted, so we can tell "your session isn't reaching the server"
    /// (sign in again) from a transient/genuine-permission error.
    private func syncFailureMessage(_ error: Error) async -> String? {
        guard let authError = error as? AuthError else { return nil }
        if authError.statusCode == nil { return authError.message }
        guard authError.statusCode == 401 || authError.statusCode == 403 else { return nil }
        guard let token = try? await authorizedAccessToken(),
              await AuthService.shared.isSessionAccepted(accessToken: token) else {
            return "Your session isn't reaching the server. Please sign out and sign in again."
        }
        return authError.message
    }

    /// IDs of trips deleted locally whose cloud delete hasn't succeeded yet (e.g. the
    /// delete happened offline). Persisted so the deletion survives relaunch, retried on
    /// the next sync, and used to stop `loadFromCloud` from resurrecting them.
    private(set) var pendingDeletions: Set<Trip.ID> = []

    enum ProfileSyncState { case synced, pending, syncing }
    private(set) var profileSyncState: ProfileSyncState = .synced
    private var profileEditGeneration = 0
    private var profileRevision: UUID?
    private var pendingAvatarUpload = false
    private var profileSyncTask: Task<Bool, Never>?
    private var profileSyncGeneration = UUID()
    // Injectable for deterministic recovery and concurrent-edit tests.
    var profileSyncTransport: ((UserProfile, Data?, UUID) async throws -> String?)?

    private static let pendingDeletionsKey = "tripsplit.pendingDeletions"
    /// The `@AppStorage` keys behind Map and Explore search history (`MapFeature.swift`,
    /// `ExploreScreen.swift`). Add any new device-wide history key here so sign-out clears it.
    static let searchHistoryKeys = [
        "mapRecentSearches", "mapLastSearchCache", "mapValidatedItineraryStops", "exploreRecentSearches",
    ]
    private struct StoredProfile: Codable {
        var name: String
        var imageData: Data?
        var avatarURL: String?
        // Optional so profiles cached before these fields existed still decode.
        var dateOfBirth: Date?
        var bio: String?
        var visitedPlaces: [String]?
        var savedPlaceKeys: [String]?
        var savedMapPlaces: [SavedMapPlace]?
        var savedDestinationIDs: [String]?
        /// Cached so a launch before the cloud fetch lands doesn't show every section as
        /// visible — and, worse, save that back over the user's hidden ones.
        var visibility: ProfileVisibility?
        /// Cached for the same reason: a bookmark saved before the cloud fetch lands
        /// pushes the whole profile, and an empty showcase would overwrite the real one.
        var showcase: ProfileShowcase?
        var pendingRevision: UUID?
        var pendingAvatarUpload: Bool?
    }

    /// Returns a UserDefaults key scoped to the given user UUID, so different accounts
    /// on the same device never share profile data.
    private static func profileKey(for userID: UUID) -> String {
        "tripsplit.profile.\(userID.uuidString)"
    }

    /// Stores the signed-in user's avatar bytes on disk instead of inside `UserDefaults`,
    /// keeping the preferences plist small and fast to rewrite on bookmark/showcase edits.
    nonisolated private static func profileImageCacheURL(for userID: UUID) -> URL {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        return caches.appendingPathComponent("profile-avatar-\(userID.uuidString.lowercased()).jpg")
    }

    init() {
        currentUser = Person(name: "", color: Color(hex: 0x6366F1))
        profileImageData = nil
        trips = []
        pendingDeletions = Self.loadPendingDeletions()
    }

    private static func loadPendingDeletions() -> Set<Trip.ID> {
        guard let raw = UserDefaults.standard.array(forKey: pendingDeletionsKey) as? [String] else { return [] }
        return Set(raw.compactMap(UUID.init(uuidString:)))
    }

    private func savePendingDeletions() {
        UserDefaults.standard.set(pendingDeletions.map(\.uuidString), forKey: Self.pendingDeletionsKey)
    }

    // MARK: Local trips cache (instant/offline launch)

    /// On-disk snapshot of the signed-in user's trips so a relaunch paints real data
    /// immediately (including offline) instead of an empty list while `loadFromCloud`
    /// round-trips. Keyed by user UUID so accounts on the same device never see each
    /// other's trips. Lives in Caches: losing it only costs the instant first paint —
    /// Supabase stays the source of truth.
    nonisolated private static func tripsCacheURL(for userID: UUID) -> URL {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        return caches.appendingPathComponent("trips-\(userID.uuidString.lowercased()).json")
    }

    /// Snapshots the current trips and writes them to the local cache off the main actor.
    private func cacheTripsLocally() {
        let snapshot = trips
        let userID = currentUser.id
        cacheRevision += 1
        let revision = cacheRevision
        let url = Self.tripsCacheURL(for: userID)
        Task {
            await cacheWriter.schedule(trips: snapshot, at: url, revision: revision)
        }
    }

    private func cancelPendingCacheWrite() {
        cacheRevision += 1
        let revision = cacheRevision
        Task { await cacheWriter.cancel(through: revision) }
    }

    nonisolated private static func loadCachedTrips(for userID: UUID) -> [Trip]? {
        guard let data = try? Data(contentsOf: tripsCacheURL(for: userID)) else { return nil }
        return try? JSONDecoder().decode([Trip].self, from: data)
    }

    /// Fills an empty trips list from the local cache while the cloud fetch is in flight.
    /// Only ever *fills* — if `loadFromCloud` lands first (or the user switched accounts
    /// mid-read), the cached copy is discarded so it can never clobber fresher data.
    private func restoreCachedTrips(for userID: UUID) {
        guard trips.isEmpty else { return }
        Task {
            let cached = await Task.detached(priority: .userInitiated) {
                Self.loadCachedTrips(for: userID)
            }.value
            guard let cached, !cached.isEmpty,
                  self.trips.isEmpty, self.currentUser.id == userID else { return }
            self.trips = cached.filter { !self.pendingDeletions.contains($0.id) }
        }
    }

    /// Updates the signed-in user's display name and photo, persisting both so they
    /// survive across launches. Also pushes the updated name into every trip immediately.
    func updateProfile(name: String, imageData: Data?) {
        let nameChanged = currentUser.name != name
        currentUser.name = name
        userProfile.displayName = name
        profileImageData = imageData
        persistLocalProfile()
        guard nameChanged else { return }
        for index in trips.indices {
            if let memberIndex = trips[index].members.firstIndex(where: { $0.id == currentUser.id }) {
                trips[index].members[memberIndex].name = name
                persist(trips[index])
            }
        }
    }

    /// Clears the in-memory profile. Called on sign-out so the next account starts blank.
    func resetProfile() {
        profileSyncTask?.cancel()
        profileSyncTask = nil
        profileSyncGeneration = UUID()
        profileEditGeneration += 1
        profileRevision = nil
        pendingAvatarUpload = false
        profileSyncState = .synced
        currentUser.avatarURL = nil
        currentUser.name = ""
        profileImageData = nil
        userProfile = UserProfile()
    }

    /// Removes every user-scoped local copy after sign-out or account deletion. Cloud
    /// data remains authoritative; this prevents the next device user from recovering
    /// trip/profile/media data from the prior account's caches.
    func purgeLocalData(for userID: UUID) async {
        OnboardingAnalytics.shared.purge(for: userID)
        do {
            try CommunityDraftLibrary(accountID: userID).purge()
        } catch {
            BackendSecurity.log("Community guide draft purge failed", error: error)
        }
        UserDefaults.standard.removeObject(forKey: "tripsplit.lastVisitedTrip.\(userID.uuidString.lowercased())")
        cancelScheduledTripSaves()
        cancelPendingCacheWrite()
        UserDefaults.standard.removeObject(forKey: Self.profileKey(for: userID))
        UserDefaults.standard.removeObject(forKey: Self.pendingDeletionsKey)
        // Map/Explore search history is stored device-wide, not per user, so it would
        // otherwise be shown to the next account that signs in on this device.
        for key in Self.searchHistoryKeys { UserDefaults.standard.removeObject(forKey: key) }
        pendingDeletions = []
        do {
            let url = Self.tripsCacheURL(for: userID)
            if FileManager.default.fileExists(atPath: url.path) {
                try FileManager.default.removeItem(at: url)
            }
            let avatarURL = Self.profileImageCacheURL(for: userID)
            if FileManager.default.fileExists(atPath: avatarURL.path) {
                try FileManager.default.removeItem(at: avatarURL)
            }
        } catch {
            BackendSecurity.log("Trip cache purge failed", error: error)
        }
        await TripsRepository.shared.clearCachedState()
        await ImageCache.shared.removeAll()
        if currentUser.id == userID {
            resetProfile()
            resetFeedState()
            blockedUserIDs = []
            resetSignedImageURLs()
            trips = []
        }
    }

    /// Writes the full profile (name, avatar path, birthday, bio, places) to UserDefaults
    /// keyed by user UUID, while keeping the raw avatar JPEG in a separate Caches file so
    /// UserDefaults never rewrites multi-hundred-KB image blobs on bookmark/showcase edits.
    private func persistLocalProfile() {
        let avatarFile = Self.profileImageCacheURL(for: currentUser.id)
        if let profileImageData {
            try? profileImageData.write(to: avatarFile, options: [.atomic, .completeFileProtection])
        } else if FileManager.default.fileExists(atPath: avatarFile.path) {
            try? FileManager.default.removeItem(at: avatarFile)
        }
        let stored = StoredProfile(
            name: currentUser.name,
            imageData: nil,
            avatarURL: currentUser.avatarURL,
            dateOfBirth: userProfile.dateOfBirth,
            bio: userProfile.bio,
            visitedPlaces: userProfile.visitedPlaces,
            savedPlaceKeys: userProfile.savedPlaceKeys,
            savedMapPlaces: userProfile.savedMapPlaces,
            savedDestinationIDs: userProfile.savedDestinationIDs,
            visibility: userProfile.visibility,
            showcase: userProfile.showcase,
            pendingRevision: profileRevision,
            pendingAvatarUpload: pendingAvatarUpload
        )
        if let data = try? JSONEncoder().encode(stored) {
            UserDefaults.standard.set(data, forKey: Self.profileKey(for: currentUser.id))
        }
    }

    /// Saves an edited profile: applies it locally (and to every trip via the display
    /// name), uploads a new avatar when the photo changed, then upserts the row in
    /// `public.profiles` so the profile follows the account to other devices.
    ///
    /// `imageData == nil` means "no new photo picked", not "remove" — after a reinstall
    /// the local JPEG cache is empty while the cloud avatar still exists, and treating
    /// nil as removal wiped it. Removal is explicit via `removePhoto`.
    ///
    /// Returns whether the avatar upload and the cloud row both went through. The local
    /// copy is saved either way, so a false result means "this device is up to date but
    /// your other devices are not" — worth telling the user, not worth discarding edits.
    /// Applies the edit before starting any network work. The persisted revision and
    /// JPEG are the durable retry queue; a cloud read cannot overwrite a pending edit.
    func queueProfileSave(_ profile: UserProfile, imageData: Data?, removePhoto: Bool = false) {
        let previousImage = profileImageData
        userProfile = profile
        userProfile.avatarPath = currentUser.avatarURL
        if removePhoto {
            currentUser.avatarURL = nil
            userProfile.avatarPath = nil
            pendingAvatarUpload = false
        } else if let imageData, imageData != previousImage || currentUser.avatarURL == nil {
            pendingAvatarUpload = true
        }
        profileEditGeneration += 1
        profileRevision = UUID()
        profileSyncState = .pending
        updateProfile(name: profile.displayName, imageData: removePhoto ? nil : (imageData ?? previousImage))
        scheduleProfileSync()
    }

    @discardableResult
    func saveProfile(_ profile: UserProfile, imageData: Data?, removePhoto: Bool = false) async -> Bool {
        queueProfileSave(profile, imageData: imageData, removePhoto: removePhoto)
        return await retryProfileSync()
    }

    private func markProfilePending() {
        profileEditGeneration += 1
        profileRevision = UUID()
        profileSyncState = .pending
        persistLocalProfile()
        scheduleProfileSync()
    }

    private func scheduleProfileSync() {
        guard profileRevision != nil, profileSyncTask == nil else { return }
        let userID = currentUser.id
        let generation = profileSyncGeneration
        profileSyncTask = Task { [weak self] in
            guard let self else { return false }
            let success = await self.drainProfileQueue(userID: userID, generation: generation)
            if self.profileSyncGeneration == generation { self.profileSyncTask = nil }
            return success
        }
    }

    @discardableResult
    func retryProfileSync() async -> Bool {
        scheduleProfileSync()
        return await profileSyncTask?.value ?? (profileRevision == nil)
    }

    private func drainProfileQueue(userID: UUID, generation: UUID) async -> Bool {
        while let revision = profileRevision {
            guard currentUser.id == userID, profileSyncGeneration == generation, !Task.isCancelled else { return false }
            profileSyncState = .syncing
            var snapshot = userProfile
            snapshot.displayName = currentUser.name
            snapshot.avatarPath = currentUser.avatarURL
            let image = pendingAvatarUpload ? profileImageData : nil
            do {
                let avatar: String?
                if let profileSyncTransport {
                    avatar = try await profileSyncTransport(snapshot, image, userID)
                } else {
                    guard let token = try await authorizedAccessToken() else {
                        guard currentUser.id == userID, profileSyncGeneration == generation else { return false }
                        profileSyncState = .pending
                        return false
                    }
                    guard currentUser.id == userID, profileSyncGeneration == generation else { return false }
                    if let image {
                        let path = "\(userID.uuidString.lowercased())/profile.jpg"
                        avatar = try await withFreshTokenIfNeeded(initialToken: token) { token in
                            try await ReceiptStorage.shared.upload(image, path: path, assetType: "avatar", recordID: userID, accessToken: token)
                        }
                        snapshot.avatarPath = avatar
                    } else { avatar = snapshot.avatarPath }
                    guard currentUser.id == userID, profileSyncGeneration == generation else { return false }
                    // A newer photo or removal must be uploaded after this request, not
                    // overwritten locally by this older upload's completion.
                    if profileRevision != revision { continue }
                    try await withFreshTokenIfNeeded(initialToken: token) { token in
                        try await ProfilesRepository.shared.update(snapshot, userID: userID, accessToken: token)
                    }
                }
                guard currentUser.id == userID, profileSyncGeneration == generation else { return false }
                guard profileRevision == revision else { continue }
                currentUser.avatarURL = avatar
                userProfile.avatarPath = avatar
                pendingAvatarUpload = false
                profileRevision = nil
                profileSyncState = .synced
                persistLocalProfile()
                for index in trips.indices {
                    if let member = trips[index].members.firstIndex(where: { $0.id == userID }) {
                        trips[index].members[member].name = currentUser.name
                        trips[index].members[member].avatarURL = avatar
                        persist(trips[index])
                    }
                }
            } catch {
                guard currentUser.id == userID, profileSyncGeneration == generation else { return false }
                if profileRevision != revision { continue }
                profileSyncState = .pending
                BackendSecurity.log("Profile sync pending", error: error)
                return false
            }
        }
        return true
    }

    /// Updates the cloud-backed bookmark lists (map places and/or Explore destinations),
    /// persisting locally and upserting `public.profiles` so they survive reinstalls.
    func updateSavedPlaces(
        mapKeys: [String]? = nil,
        mapPlaces: [SavedMapPlace]? = nil,
        destinationIDs: [String]? = nil
    ) {
        if let mapKeys { userProfile.savedPlaceKeys = mapKeys }
        if let mapPlaces { userProfile.savedMapPlaces = mapPlaces }
        if let destinationIDs { userProfile.savedDestinationIDs = destinationIDs }
        markProfilePending()
    }

    /// Applies a quick showcase edit made outside the editor (pinning a badge, picking a
    /// card cover), persisting locally and upserting `public.profiles`.
    func updateShowcase(_ change: (inout ProfileShowcase) -> Void) {
        change(&userProfile.showcase)
        markProfilePending()
    }

    /// Applies a quick privacy change made outside the editor (the bucket list's
    /// visibility button), persisting locally and upserting `public.profiles`.
    func updateVisibility(_ change: (inout ProfileVisibility) -> Void) {
        change(&userProfile.visibility)
        markProfilePending()
    }

    /// Loads the account's profile row from Supabase, replacing the local cache. When
    /// the cloud row is still empty (fresh account or pre-profile install) but a local
    /// profile exists, the local one is pushed up instead.
    func loadProfileFromCloud() async {
        if profileRevision != nil {
            await retryProfileSync()
            guard profileRevision == nil else { return }
        }
        let generation = profileSyncGeneration
        let editGeneration = profileEditGeneration
        guard let accessToken = try? await authorizedAccessToken() else { return }
        let userID = currentUser.id
        guard let fetched = try? await withFreshTokenIfNeeded(initialToken: accessToken, operation: { token in
            try await ProfilesRepository.shared.fetch(userID: userID, accessToken: token)
        }) else { return }

        guard currentUser.id == userID, profileSyncGeneration == generation, profileEditGeneration == editGeneration, profileRevision == nil else { return }
        if fetched.displayName.trimmingCharacters(in: .whitespaces).isEmpty && !currentUser.name.isEmpty {
            // Cloud row never populated — seed it from this device's profile.
            markProfilePending()
            await retryProfileSync()
            return
        }
        // Bookmarks saved on this device before the cloud fetch (e.g. while offline, or
        // made before bookmarks became cloud-backed) are merged in rather than clobbered.
        let localPlaceKeys = userProfile.savedPlaceKeys
        let localMapPlaces = userProfile.savedMapPlaces
        let localDestinationIDs = userProfile.savedDestinationIDs
        userProfile = fetched
        userProfile.savedPlaceKeys = fetched.savedPlaceKeys
            + localPlaceKeys.filter { !fetched.savedPlaceKeys.contains($0) }
        userProfile.savedMapPlaces = fetched.savedMapPlaces
            + localMapPlaces.filter { local in
                !fetched.savedMapPlaces.contains { $0.key == local.key }
            }
        userProfile.savedDestinationIDs = fetched.savedDestinationIDs
            + localDestinationIDs.filter { !fetched.savedDestinationIDs.contains($0) }
        currentUser.name = fetched.displayName
        if currentUser.avatarURL != fetched.avatarPath { profileImageData = nil }
        currentUser.avatarURL = fetched.avatarPath.flatMap { $0.isEmpty ? nil : $0 }
        persistLocalProfile()
        if userProfile.savedPlaceKeys != fetched.savedPlaceKeys
            || userProfile.savedMapPlaces != fetched.savedMapPlaces
            || userProfile.savedDestinationIDs != fetched.savedDestinationIDs {
            markProfilePending()
            await retryProfileSync()
        }
    }

    private static func loadProfile(for userID: UUID) -> StoredProfile? {
        let key = profileKey(for: userID)
        guard let data = UserDefaults.standard.data(forKey: key),
              var decoded = try? JSONDecoder().decode(StoredProfile.self, from: data) else { return nil }
        if decoded.imageData == nil,
           let diskAvatar = try? Data(contentsOf: profileImageCacheURL(for: userID)) {
            decoded.imageData = diskAvatar
        }
        return decoded
    }

    /// Active (non-archived) trips available on this device. Cloud loads are already
    /// filtered by Supabase RLS, so every fetched row is a trip this account can access.
    /// Trips the user archived are excluded here so they drop out of the home cards,
    /// totals, and pickers, but remain reachable via `archivedTrips`.
    var myTrips: [Trip] { trips.filter { !$0.isArchived(for: currentUser.id) } }

    var recommendedTrip: Trip? {
        let active = myTrips
        if let saved = UserDefaults.standard.string(forKey: "tripsplit.lastVisitedTrip.\(currentUser.id.uuidString.lowercased())"),
           let id = UUID(uuidString: saved), let trip = active.first(where: { $0.id == id }) { return trip }
        let today = Calendar.current.startOfDay(for: Date())
        if let ongoing = active.first(where: { ($0.startDate ?? .distantFuture) <= today && ($0.endDate ?? .distantPast) >= today }) { return ongoing }
        if let upcoming = active.filter({ ($0.startDate ?? .distantPast) > today }).min(by: { $0.startDate! < $1.startDate! }) { return upcoming }
        return active.first
    }

    func recordTripVisit(_ id: Trip.ID) {
        guard myTrips.contains(where: { $0.id == id }) else { return }
        UserDefaults.standard.set(id.uuidString, forKey: "tripsplit.lastVisitedTrip.\(currentUser.id.uuidString.lowercased())")
    }

    /// Number of pending repayment records across active trips waiting on the current
    /// user (as creditor) to confirm.
    var pendingSettlementConfirmationsCount: Int {
        let me = currentUser.id
        var count = 0
        for trip in myTrips {
            for settlement in trip.settlements() where settlement.to.id == me {
                let key = "\(settlement.from.id.uuidString)->\(settlement.to.id.uuidString)"
                count += (trip.settlementRecords[key] ?? []).filter { $0.status == .pending }.count
            }
        }
        return count
    }


    /// Trips the signed-in user has archived for themselves.
    var archivedTrips: [Trip] { trips.filter { $0.isArchived(for: currentUser.id) } }

    /// Archives or restores a trip for the current user only. Archiving is view state,
    /// not deletion: the trip stays in the cloud and stays visible to other members.
    func setArchived(_ archived: Bool, for tripID: Trip.ID) {
        guard let index = trips.firstIndex(where: { $0.id == tripID }) else { return }
        let me = currentUser.id
        if archived {
            guard !trips[index].archivedBy.contains(me) else { return }
            trips[index].archivedBy.append(me)
        } else {
            trips[index].archivedBy.removeAll { $0 == me }
        }
        persist(trips[index])
    }

    /// Converts an amount in `code` into USD using the cached rates.
    func toUSD(_ amount: Double, from code: String) -> Double {
        if code == Self.baseCurrency { return amount }
        guard let rate = usdRates[code], rate > 0 else { return amount }
        return amount / rate
    }

    /// Cached conversion through the USD-based rate table. Returning nil is important:
    /// relabeling an unconverted value would make the home total confidently wrong.
    func cachedConversion(_ amount: Double, from source: String, to target: String) -> Double? {
        if source == target { return amount }
        let usdAmount: Double
        if source == Self.baseCurrency {
            usdAmount = amount
        } else {
            guard let sourceRate = usdRates[source], sourceRate > 0 else { return nil }
            usdAmount = amount / sourceRate
        }
        if target == Self.baseCurrency { return usdAmount }
        guard let targetRate = usdRates[target], targetRate > 0 else { return nil }
        return usdAmount * targetRate
    }

    /// Loads USD-based rates so the home card can normalize every trip's currency.
    func refreshRates() async {
        if let rates = try? await CurrencyService.shared.rates(base: Self.baseCurrency) {
            if rates != usdRates {
                usdRates = rates
            }
        }
    }

    /// The multiplier to convert an amount from `from` into `to` (e.g. 1 USD → ~25,000 VND).
    /// Returns 1 when the currencies match, or `nil` when live rates can't be fetched so
    /// callers can avoid silently relabeling amounts without actually converting them.
    func conversionRate(from: String, to: String) async -> Double? {
        if from == to { return 1 }
        guard let rates = try? await CurrencyService.shared.rates(base: from),
              let rate = rates[to], rate > 0 else { return nil }
        return rate
    }

    /// Returns a copy of `trip` with every monetary value multiplied by `rate`: member
    /// budgets, each expense's amount / tax / tip / per-member shares / receipt-item prices
    /// and exact-amount splits, and recorded settlement payments. Used when a trip's
    /// currency changes so stored amounts reflect the real converted value instead of being
    /// relabeled (e.g. a 100 USD expense becoming the equivalent VND amount, not "100 ₫").
    func applyingCurrencyConversion(_ trip: Trip, rate: Double) -> Trip {
        func conv(_ value: Double) -> Double { SplitEngine.roundToTwo(value * rate) }
        var converted = trip
        converted.budgets = converted.budgets.mapValues(conv)
        func convertExpense(_ expense: Expense) -> Expense {
            var e = expense
            e.amount = conv(e.amount)
            e.tax = conv(e.tax)
            e.tip = conv(e.tip)
            e.shares = e.shares.mapValues(conv)
            e.items = e.items.map { item in
                var i = item
                i.price = conv(i.price)
                i.amounts = i.amounts.mapValues(conv)
                return i
            }
            return e
        }
        converted.expenses = converted.expenses.map(convertExpense)
        converted.deletedExpenses = converted.deletedExpenses.map(convertExpense)
        converted.settlementRecords = converted.settlementRecords.mapValues { records in
            records.map { record in
                var r = record
                r.amount = conv(r.amount)
                return r
            }
        }
        if var itinerary = converted.itinerary {
            itinerary.totalBudget = conv(itinerary.totalBudget)
            itinerary.days = itinerary.days.map { day in
                var d = day
                d.stops = d.stops.map { stop in
                    var s = stop
                    s.cost = conv(s.cost)
                    return s
                }
                return d
            }
            if var suggestion = itinerary.suggestion {
                suggestion.days = suggestion.days.map { day in
                    var d = day
                    d.stops = d.stops.map { stop in
                        var s = stop
                        s.cost = conv(s.cost)
                        return s
                    }
                    return d
                }
                itinerary.suggestion = suggestion
            }
            converted.itinerary = itinerary
        }
        return converted
    }

    /// All four home-card figures, aggregated in USD. Computed in a single pass over the
    /// trips so `settlements()` (expense aggregation plus member sorting) runs once per
    /// trip per render instead of once per figure.
    struct HomeBudgetTrip: Identifiable {
        let id: Trip.ID
        let name: String
        let currencyCode: String
        let budget: Double
        let spent: Double
        /// `spent` in the home currency; nil while that rate is unavailable.
        var convertedSpent: Double? = nil
    }

    struct HomeTripSummary {
        let budget: Double
        let spent: Double
        let owedByMe: Double
        let owedToMe: Double
    }

    struct HomeTotals {
        var budget = 0.0, spent = 0.0, youOwe = 0.0, owedToYou = 0.0
        var unavailableCurrencies: Set<String> = []
        var budgetedTripCount = 0
        var totalTripCount = 0
        var budgetTrips: [HomeBudgetTrip] = []
        var settlementTripIDs: [Trip.ID] = []
        var tripSummaries: [Trip.ID: HomeTripSummary] = [:]
        var available: Double { SplitEngine.roundToTwo(budget - spent) }
    }

    var homeTotals: HomeTotals { homeTotals(in: Self.baseCurrency) }

    func homeTotals(in displayCurrency: String) -> HomeTotals {
        var totals = HomeTotals()
        let me = currentUser.id
        for trip in myTrips {
            let code = trip.currencyCode
            let nativeBudget = trip.budget(for: me)
            let nativeSpent = trip.spent(for: me)
            totals.totalTripCount += 1
            let convertedBudget = cachedConversion(nativeBudget, from: code, to: displayCurrency)
            let convertedSpent = cachedConversion(nativeSpent, from: code, to: displayCurrency)

            if nativeBudget > 0 {
                totals.budgetedTripCount += 1
                totals.budgetTrips.append(
                    HomeBudgetTrip(
                        id: trip.id,
                        name: trip.name,
                        currencyCode: code,
                        budget: nativeBudget,
                        spent: nativeSpent,
                        convertedSpent: convertedSpent
                    )
                )
            }

            if let budget = convertedBudget, let spent = convertedSpent {
                totals.budget += budget
                totals.spent += spent
            } else {
                totals.unavailableCurrencies.insert(code)
            }

            var hasOpenSettlement = false
            var nativeOwedByMe = 0.0
            var nativeOwedToMe = 0.0
            for s in trip.settlements() {
                let key = "\(s.from.id.uuidString)->\(s.to.id.uuidString)"
                let confirmed = (trip.settlementRecords[key] ?? [])
                    .filter { $0.status == .confirmed }
                    .reduce(0.0) { $0 + $1.amount }
                let remaining = max(0, SplitEngine.roundToTwo(s.amount - confirmed))
                if s.from.id == me { nativeOwedByMe += remaining }
                if s.to.id == me { nativeOwedToMe += remaining }
                if remaining > 0.005 && (s.from.id == me || s.to.id == me) {
                    hasOpenSettlement = true
                }
                guard let converted = cachedConversion(remaining, from: code, to: displayCurrency) else {
                    totals.unavailableCurrencies.insert(code)
                    continue
                }
                if s.from.id == me { totals.youOwe += converted }
                if s.to.id == me { totals.owedToYou += converted }
            }
            totals.tripSummaries[trip.id] = HomeTripSummary(
                budget: nativeBudget,
                spent: nativeSpent,
                owedByMe: nativeOwedByMe,
                owedToMe: nativeOwedToMe
            )
            if hasOpenSettlement {
                totals.settlementTripIDs.append(trip.id)
            }
        }
        totals.budget = SplitEngine.roundToTwo(totals.budget)
        totals.spent = SplitEngine.roundToTwo(totals.spent)
        totals.youOwe = SplitEngine.roundToTwo(totals.youOwe)
        totals.owedToYou = SplitEngine.roundToTwo(totals.owedToYou)
        return totals
    }

    func trip(_ id: Trip.ID) -> Trip? { trips.first { $0.id == id } }

    func isCreator(of trip: Trip) -> Bool { trip.creatorID == currentUser.id }

    func addTrip(_ trip: Trip) {
        if myTrips.isEmpty {
            UserDefaults.standard.set(true, forKey: FirstTripChecklist.key(userID: currentUser.id, tripID: trip.id))
        }
        trips.append(trip)
        persist(trip)
    }

    func addExpense(_ expense: Expense, to tripID: Trip.ID) {
        guard let index = trips.firstIndex(where: { $0.id == tripID }) else { return }
        trips[index].expenses.append(expense)
        if expense.amount.isFinite, expense.amount > 0 {
            OnboardingAnalytics.shared.record(.firstExpenseSaved, source: .trip, userID: currentUser.id)
        }
        persist(trips[index])
    }

    /// Replaces an existing expense (matched by id) and syncs the change.
    func updateExpense(_ expense: Expense, in tripID: Trip.ID) {
        guard let index = trips.firstIndex(where: { $0.id == tripID }),
              let expenseIndex = trips[index].expenses.firstIndex(where: { $0.id == expense.id }) else { return }
        trips[index].expenses[expenseIndex] = expense
        persist(trips[index])
    }

    /// Soft-deletes an expense: pulls it out of the active split/settle math and into
    /// the trip's "Recently Deleted" list. It still counts toward `spent(for:)`, so the
    /// budget isn't refunded, and it can be restored later. Comments are kept so a
    /// restore brings the whole thread back.
    func deleteExpense(_ expenseID: Expense.ID, from tripID: Trip.ID) {
        guard let index = trips.firstIndex(where: { $0.id == tripID }),
              let eIndex = trips[index].expenses.firstIndex(where: { $0.id == expenseID }) else { return }
        var removed = trips[index].expenses.remove(at: eIndex)
        removed.deletedAt = Date()
        trips[index].deletedExpenses.insert(removed, at: 0)
        persist(trips[index])
    }

    /// Soft-deletes multiple expenses from one trip with a single cloud write. Used by the
    /// home screen's multi-select delete so a batch action doesn't fan out into N upserts.
    func deleteExpenses(_ expenseIDs: Set<Expense.ID>, from tripID: Trip.ID) {
        guard !expenseIDs.isEmpty,
              let index = trips.firstIndex(where: { $0.id == tripID }) else { return }
        var removed: [Expense] = []
        trips[index].expenses.removeAll { expense in
            guard expenseIDs.contains(expense.id) else { return false }
            var deleted = expense
            deleted.deletedAt = Date()
            removed.append(deleted)
            return true
        }
        guard !removed.isEmpty else { return }
        trips[index].deletedExpenses.insert(contentsOf: removed, at: 0)
        persist(trips[index])
    }

    /// Restores a previously soft-deleted expense back into the active list, returning it
    /// to the split/settle math (its budget contribution was never removed).
    func restoreExpense(_ expenseID: Expense.ID, in tripID: Trip.ID) {
        guard let index = trips.firstIndex(where: { $0.id == tripID }),
              let dIndex = trips[index].deletedExpenses.firstIndex(where: { $0.id == expenseID }) else { return }
        var restored = trips[index].deletedExpenses.remove(at: dIndex)
        restored.deletedAt = nil
        trips[index].expenses.append(restored)
        persist(trips[index])
    }

    /// Replaces a whole trip (name, members, budgets, …) and syncs the change.
    func updateTrip(_ trip: Trip) {
        guard let index = trips.firstIndex(where: { $0.id == trip.id }) else { return }
        trips[index] = trip
        persist(trip)
    }

    func addManualMember(name: String, to tripID: Trip.ID) {
        guard let index = trips.firstIndex(where: { $0.id == tripID }) else { return }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let color = Color(hex: memberPalette[max(trips[index].members.count - 1, 0) % memberPalette.count])
        let member = Person(name: trimmed, color: color)
        trips[index].members.append(member)
        trips[index].budgets[member.id] = 0
        persist(trips[index])
    }

    func inviteMember(email: String, displayName _: String?, to tripID: Trip.ID) async throws {
        guard trips.contains(where: { $0.id == tripID }) else { return }
        let trimmedEmail = email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmedEmail.isEmpty else { return }
        guard let accessToken = try await authorizedAccessToken() else {
            throw AuthError(message: "Sign in to invite members.")
        }

        _ = try await withFreshTokenIfNeeded(initialToken: accessToken) { token in
            try await TripsRepository.shared.inviteMember(tripID: tripID, email: trimmedEmail, accessToken: token)
        }
        // The response is intentionally generic and membership stays pending until the
        // recipient explicitly accepts. Never expose whether the address has an account.
    }

    func createInvitationLink(for tripID: Trip.ID) async throws -> URL {
        guard let accessToken = try await authorizedAccessToken() else {
            throw AuthError(message: "Sign in to create an invitation link.")
        }
        let token = try await withFreshTokenIfNeeded(initialToken: accessToken) { token in
            try await TripsRepository.shared.createInvitationLink(tripID: tripID, accessToken: token)
        }
        var components = URLComponents()
        components.scheme = "tripsplit"
        components.host = "invite"
        components.queryItems = [URLQueryItem(name: "token", value: token)]
        guard let url = components.url else {
            throw AuthError(message: "Couldn't create an invitation link.")
        }
        return url
    }

    func removeMemberAccess(_ userID: UUID, from tripID: Trip.ID) async throws {
        guard let accessToken = try await authorizedAccessToken() else {
            throw AuthError(message: "Sign in to manage trip access.")
        }
        try await withFreshTokenIfNeeded(initialToken: accessToken) { token in
            try await TripsRepository.shared.removeMember(
                tripID: tripID,
                userID: userID,
                accessToken: token
            )
        }
    }

    func leaveTrip(_ tripID: Trip.ID) async throws {
        guard let accessToken = try await authorizedAccessToken() else {
            throw AuthError(message: "Sign in to leave this trip.")
        }
        try await withFreshTokenIfNeeded(initialToken: accessToken) { token in
            try await TripsRepository.shared.leaveTrip(tripID: tripID, accessToken: token)
        }
        cancelScheduledSave(for: tripID)
        trips.removeAll { $0.id == tripID }
        cacheTripsLocally()
    }

    @discardableResult
    func acceptInvitationLink(_ url: URL) async throws -> Trip.ID? {
        guard let token = invitationToken(from: url) else { return nil }
        guard let accessToken = try await authorizedAccessToken() else {
            throw AuthError(message: "Sign in to accept this invitation.")
        }
        let tripID = try await withFreshTokenIfNeeded(initialToken: accessToken) { tokenValue in
            try await TripsRepository.shared.acceptInvitation(token: token, accessToken: tokenValue)
        }
        await loadFromCloud()
        if let index = trips.firstIndex(where: { $0.id == tripID }),
           !trips[index].members.contains(where: { $0.id == currentUser.id }) {
            trips[index].members.append(currentUser)
            trips[index].budgets[currentUser.id] = trips[index].budgets[currentUser.id] ?? 0
            persist(trips[index])
        }
        return tripID
    }

    func previewInvitationLink(_ url: URL) async throws -> TripsRepository.InvitationPreview? {
        guard let token = invitationToken(from: url) else { return nil }
        guard let accessToken = try await authorizedAccessToken() else {
            throw AuthError(message: "Sign in to view this invitation.")
        }
        return try await withFreshTokenIfNeeded(initialToken: accessToken) { accessToken in
            try await TripsRepository.shared.previewInvitation(token: token, accessToken: accessToken)
        }
    }

    func declineInvitationLink(_ url: URL) async throws {
        guard let token = invitationToken(from: url) else {
            throw AuthError(message: "This invitation link is invalid.")
        }
        guard let accessToken = try await authorizedAccessToken() else {
            throw AuthError(message: "Sign in to decline this invitation.")
        }
        try await withFreshTokenIfNeeded(initialToken: accessToken) { accessToken in
            try await TripsRepository.shared.declineInvitation(token: token, accessToken: accessToken)
        }
    }

    func pendingInvitations(for tripID: Trip.ID) async throws -> [TripsRepository.PendingInvitation] {
        guard let accessToken = try await authorizedAccessToken() else {
            throw AuthError(message: "Sign in to manage invitations.")
        }
        return try await withFreshTokenIfNeeded(initialToken: accessToken) { accessToken in
            try await TripsRepository.shared.pendingInvitations(tripID: tripID, accessToken: accessToken)
        }
    }

    func revokeInvitation(_ invitationID: UUID) async throws {
        guard let accessToken = try await authorizedAccessToken() else {
            throw AuthError(message: "Sign in to manage invitations.")
        }
        try await withFreshTokenIfNeeded(initialToken: accessToken) { accessToken in
            try await TripsRepository.shared.revokeInvitation(id: invitationID, accessToken: accessToken)
        }
    }

    private func invitationToken(from url: URL) -> String? {
        let isCustomFallback = url.scheme?.lowercased() == "tripsplit" && url.host?.lowercased() == "invite"
        let isUniversalLink = url.scheme?.lowercased() == "https" && url.path == "/invite"
        guard isCustomFallback || isUniversalLink,
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let token = components.queryItems?.first(where: { $0.name == "token" })?.value,
              token.range(of: "^[a-f0-9]{36,64}$", options: .regularExpression) != nil else {
            return nil
        }
        return token
    }

    /// Sets a member's budget on a trip and syncs the change.
    func setBudget(_ amount: Double, for userID: Person.ID, in tripID: Trip.ID) {
        guard let index = trips.firstIndex(where: { $0.id == tripID }) else { return }
        trips[index].budgets[userID] = amount
        persist(trips[index])
    }

    /// Deletes a trip locally and from the cloud. If the cloud delete fails (or there's
    /// no token yet), the id is queued so the deletion is retried later and the trip isn't
    /// resurrected by `loadFromCloud` in the meantime.
    func deleteTrip(_ tripID: Trip.ID) {
        cancelScheduledSave(for: tripID)
        trips.removeAll { $0.id == tripID }
        pendingDeletions.insert(tripID)
        savePendingDeletions()
        cacheTripsLocally()

        beginSyncActivity()
        Task {
            do {
                guard let accessToken = try await authorizedAccessToken(requireServerAccepted: true) else {
                    self.endSyncActivity(failed: false)
                    return
                }
                try await TripsRepository.shared.delete(id: tripID, accessToken: accessToken)
                self.pendingDeletions.remove(tripID)
                self.savePendingDeletions()
                self.endSyncActivity(failed: false)
            } catch {
                self.endSyncActivity(failed: true)
            }
        }
    }

    /// Retries any queued cloud deletions, removing each id from the queue once Supabase
    /// confirms it's gone. Returns whether every pending deletion succeeded.
    @discardableResult
    private func flushPendingDeletions(accessToken: String) async -> Bool {
        var allSucceeded = true
        for tripID in pendingDeletions {
            do {
                try await withFreshTokenIfNeeded(initialToken: accessToken) { token in
                    try await TripsRepository.shared.delete(id: tripID, accessToken: token)
                }
                await MainActor.run {
                    self.pendingDeletions.remove(tripID)
                    self.savePendingDeletions()
                }
            } catch {
                allSucceeded = false
            }
        }
        return allSucceeded
    }

    // MARK: Supabase sync

    /// Aligns the in-memory user's identity with their authenticated account, so shared
    /// trips and every balance figure derived from `currentUser.id` resolve consistently
    /// across launches and devices. The id is the Supabase user's stable UUID, read from
    /// the access token's `sub` claim.
    func bindIdentity(accessToken: String?) {
        guard let accessToken, let uuid = Self.userID(fromJWT: accessToken) else {
            // Signed out — clear in-memory profile and trips so nothing from the
            // previous account stays on screen. The per-user disk cache is kept, so
            // signing back in repaints instantly via `restoreCachedTrips`.
            cancelScheduledTripSaves()
            cancelPendingCacheWrite()
            resetProfile()
            resetFeedState()
            blockedUserIDs = []
            resetSignedImageURLs()
            trips = []
            cloudLoadRevision += 1
            cloudLoadState = .idle
            return
        }
        // Identity changed: drop cached feeds so a different account never sees the
        // previous user's loaded posts.
        if currentUser.id != uuid {
            resetProfile()
            cancelScheduledTripSaves()
            cancelPendingCacheWrite()
            resetFeedState()
            blockedUserIDs = []
            resetSignedImageURLs()
            cloudLoadRevision += 1
            cloudLoadState = .idle
        }
        currentUser.id = uuid
        // Load this specific user's saved profile (name, photo, avatarURL) keyed to their UUID.
        let stored = Self.loadProfile(for: uuid)
        profileRevision = stored?.pendingRevision
        pendingAvatarUpload = stored?.pendingAvatarUpload ?? false
        profileSyncState = profileRevision == nil ? .synced : .pending
        currentUser.name = stored?.name ?? ""
        profileImageData = stored?.imageData
        currentUser.avatarURL = stored?.avatarURL
        userProfile = UserProfile()
        userProfile.displayName = stored?.name ?? ""
        userProfile.avatarPath = stored?.avatarURL
        userProfile.dateOfBirth = stored?.dateOfBirth
        userProfile.bio = stored?.bio ?? ""
        userProfile.visitedPlaces = stored?.visitedPlaces ?? []
        userProfile.savedPlaceKeys = stored?.savedPlaceKeys ?? Self.legacySavedList("mapSavedPlaceKeys")
        userProfile.savedMapPlaces = stored?.savedMapPlaces ?? []
        userProfile.savedDestinationIDs = stored?.savedDestinationIDs ?? Self.legacySavedList("exploreSavedDestinationIDs")
        userProfile.visibility = stored?.visibility ?? ProfileVisibility()
        userProfile.showcase = stored?.showcase ?? ProfileShowcase()
        // Paint this user's locally cached trips right away; loadFromCloud replaces them
        // with the authoritative copy as soon as the network round-trip finishes.
        restoreCachedTrips(for: uuid)
    }

    /// Reads a bookmark list saved by pre-cloud versions as a "|"-joined @AppStorage
    /// string, so existing bookmarks are carried into the cloud-backed profile.
    private static func legacySavedList(_ key: String) -> [String] {
        (UserDefaults.standard.string(forKey: key) ?? "")
            .split(separator: "|").map(String.init)
    }

    /// Decodes a JWT's payload (its middle segment) into a claims dictionary.
    nonisolated fileprivate static func jwtPayload(_ token: String) -> [String: Any]? {
        let parts = token.split(separator: ".")
        guard parts.count == 3 else { return nil }
        var payload = String(parts[1])
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        while payload.count % 4 != 0 { payload += "=" }
        guard let data = Data(base64Encoded: payload) else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    /// Extracts the `sub` (subject = user id) claim from a JWT access token.
    nonisolated static func userID(fromJWT token: String) -> UUID? {
        guard let sub = jwtPayload(token)?["sub"] as? String else { return nil }
        return UUID(uuidString: sub)
    }

    /// The token's expiry (`exp`), if present.
    nonisolated fileprivate static func expiration(fromJWT token: String) -> Date? {
        guard let exp = jwtPayload(token)?["exp"] as? Double else { return nil }
        return Date(timeIntervalSince1970: exp)
    }

    /// Whether `token` is a well-formed Supabase *user* JWT (carries a `sub`) that isn't
    /// already expired or about to expire. A write sent with a token that fails this check
    /// would reach Postgres as the anonymous role (`auth.uid()` null → RLS 403), so callers
    /// refresh instead of sending it.
    nonisolated fileprivate static func isUsableUserToken(_ token: String, now: Date = Date()) -> Bool {
        guard userID(fromJWT: token) != nil else { return false }
        guard jwtPayload(token)?["role"] as? String == "authenticated" else { return false }
        guard let exp = expiration(fromJWT: token) else { return true }
        return exp.timeIntervalSince(now) > 30
    }

    /// Loads the signed-in user's trips from Supabase, replacing the in-memory list.
    /// No-op when signed out (the app stays usable with local-only trips).
    ///
    /// Each creator-owned row is re-anchored to the signed-in user's stable id so trips
    /// created under a previous random local identity still show up and settle correctly.
    /// Shared trips created by other accounts are left with their original creator id.
    func loadFromCloud(forceRefresh: Bool = false) async {
        guard let accessToken = try? await authorizedAccessToken() else {
            cloudLoadState = .idle
            return
        }
        cloudLoadRevision += 1
        let revision = cloudLoadRevision
        cloudLoadState = .loading

        // Retry any queued deletions first so a trip pending deletion can't come back.
        await flushPendingDeletions(accessToken: accessToken)

        // Keep whatever we have if the server is unreachable; only replace on success.
        let loaded: [Trip]
        do {
            loaded = try await withFreshTokenIfNeeded(initialToken: accessToken) { token in
                try await TripsRepository.shared.fetch(
                    accessToken: token,
                    forceRefresh: forceRefresh
                )
            }
        }
        catch {
            guard revision == cloudLoadRevision else { return }
            let message = (error as? AuthError)?.message
                ?? String(localized: "Couldn't refresh your trips. Check your connection and try again.")
            cloudLoadState = .failed(message)
            return
        }
        guard revision == cloudLoadRevision else { return }
        var healed: [Trip] = []
        var toPersist: Set<Trip.ID> = []
        for trip in loaded {
            // Skip trips still queued for deletion (their cloud delete hasn't landed yet).
            if pendingDeletions.contains(trip.id) { continue }
            var anchored = trip.creatorID == currentUser.id || trip.members.contains { $0.id == currentUser.id }
                ? trip
                : trip.reanchoringCreator(to: currentUser.id)
            if anchored.creatorID != trip.creatorID { toPersist.insert(anchored.id) }
            // Keep the current user's name and avatar up-to-date so other members see
            // the latest profile without requiring an explicit trip edit.
            if let idx = anchored.members.firstIndex(where: { $0.id == currentUser.id }) {
                let stored = anchored.members[idx]
                if stored.name != currentUser.name || stored.avatarURL != currentUser.avatarURL {
                    anchored.members[idx].name = currentUser.name
                    anchored.members[idx].avatarURL = currentUser.avatarURL
                    toPersist.insert(anchored.id)
                }
            }
            healed.append(anchored)
        }
        // Never let the reload clobber local state the cloud hasn't seen yet:
        // - a trip with a save still in flight keeps its local (newer) copy rather
        //   than briefly rolling back to the stale cloud version;
        // - a trip missing from the cloud entirely (its first save failed, e.g.
        //   while the session was broken) is kept and re-uploaded instead of
        //   silently dropped — dropping it here destroyed the only copy.
        let cloudIDs = Set(healed.map(\.id))
        var merged = healed.map { pendingTripSaves[$0.id] ?? $0 }
        let localOnly = trips.filter { !cloudIDs.contains($0.id) && !pendingDeletions.contains($0.id) }
        merged.append(contentsOf: localOnly)
        trips = merged
        cloudLoadState = .loaded
        cacheTripsLocally()
        for trip in merged where toPersist.contains(trip.id) { persist(trip) }
        for trip in localOnly { persist(trip) }
    }

    /// Ensures loaded trips carry the current user's authoritative display name and avatar
    /// path when `loadProfileFromCloud()` and `loadFromCloud()` run concurrently at launch.
    func reconcileCurrentUserOnTrips() {
        guard !currentUser.name.isEmpty || currentUser.avatarURL != nil else { return }
        let me = currentUser.id
        for index in trips.indices {
            if let memberIndex = trips[index].members.firstIndex(where: { $0.id == me }) {
                let stored = trips[index].members[memberIndex]
                if (!currentUser.name.isEmpty && stored.name != currentUser.name)
                    || stored.avatarURL != currentUser.avatarURL {
                    if !currentUser.name.isEmpty {
                        trips[index].members[memberIndex].name = currentUser.name
                    }
                    trips[index].members[memberIndex].avatarURL = currentUser.avatarURL
                    persist(trips[index])
                }
            }
        }
    }

    /// Pushes a single shared trip (members, budgets, and expenses) to Supabase, updating
    /// `syncState` so the UI can show progress and surface failures.
    private func persist(_ trip: Trip) {
        // Every local mutation funnels through here, so this keeps the offline snapshot
        // current even when the cloud save below fails or the user is offline.
        cacheTripsLocally()
        pendingTripSaves[trip.id] = trip
        tripSaveRevisions[trip.id, default: 0] += 1
        startSaveWorkerIfNeeded(for: trip.id)
    }

    private func startSaveWorkerIfNeeded(for tripID: Trip.ID) {
        guard tripSaveTasks[tripID] == nil else { return }
        let workerID = UUID()
        tripSaveWorkerIDs[tripID] = workerID
        tripSaveTasks[tripID] = Task { [weak self] in
            await self?.drainScheduledSaves(for: tripID, workerID: workerID)
        }
    }

    /// Debounces before each request and then drains at most one request at a time for a
    /// trip. JWT validity is checked locally on the happy path; the existing 401/403 retry
    /// pipeline refreshes rejected tokens, avoiding an extra `/auth/v1/user` round-trip on
    /// every tap-triggered save.
    private func drainScheduledSaves(for tripID: Trip.ID, workerID: UUID) async {
        defer { finishSaveWorker(for: tripID, workerID: workerID) }

        while !Task.isCancelled {
            guard let revision = tripSaveRevisions[tripID],
                  let trip = pendingTripSaves[tripID] else { return }

            try? await Task.sleep(for: .milliseconds(350))
            guard !Task.isCancelled else { return }
            // More edits arrived during the debounce; restart the quiet-time window with
            // the newest snapshot instead of sending this intermediate version.
            guard tripSaveRevisions[tripID] == revision else { continue }

            beginSyncActivity()
            let accessToken: String
            do {
                guard let token = try await authorizedAccessToken() else {
                    endSyncActivity(failed: false)
                    pendingTripSaves[tripID] = nil
                    tripSaveRevisions[tripID] = nil
                    return
                }
                accessToken = token
            } catch {
                if Task.isCancelled {
                    endSyncActivity(failed: false)
                } else {
                    let message = await syncFailureMessage(error)
                    endSyncActivity(failed: true, message: message)
                }
                pendingTripSaves[tripID] = nil
                tripSaveRevisions[tripID] = nil
                return
            }

            do {
                try await withFreshTokenIfNeeded(initialToken: accessToken) { token in
                    let cloudTrip = self.tripForCloudSave(trip, accessToken: token)
                    try await TripsRepository.shared.upsert(cloudTrip, accessToken: token)
                }
                endSyncActivity(failed: false)
            } catch {
                if Task.isCancelled {
                    endSyncActivity(failed: false)
                } else {
                    let message = await syncFailureMessage(error)
                    endSyncActivity(failed: true, message: message)
                }
                pendingTripSaves[tripID] = nil
                tripSaveRevisions[tripID] = nil
                return
            }

            guard tripSaveRevisions[tripID] == revision else { continue }
            pendingTripSaves[tripID] = nil
            tripSaveRevisions[tripID] = nil
            return
        }
    }

    private func finishSaveWorker(for tripID: Trip.ID, workerID: UUID) {
        guard tripSaveWorkerIDs[tripID] == workerID else { return }
        tripSaveTasks[tripID] = nil
        tripSaveWorkerIDs[tripID] = nil
    }

    private func cancelScheduledSave(for tripID: Trip.ID) {
        tripSaveWorkerIDs[tripID] = nil
        tripSaveTasks[tripID]?.cancel()
        tripSaveTasks[tripID] = nil
        pendingTripSaves[tripID] = nil
        tripSaveRevisions[tripID] = nil
    }

    private func cancelScheduledTripSaves() {
        tripSaveTasks.values.forEach { $0.cancel() }
        tripSaveTasks = [:]
        tripSaveWorkerIDs = [:]
        pendingTripSaves = [:]
        tripSaveRevisions = [:]
    }

    /// Re-pushes every trip to Supabase. Used by the "Retry" action after a failed save.
    func retrySync() {
        cancelScheduledTripSaves()
        // Explicit retry: show progress immediately (the user asked for it), and clear the
        // failed state so the delayed-banner logic doesn't suppress the spinner.
        syncState = .syncing
        activeSaveCount += 1
        Task {
            do {
                guard let accessToken = try await authorizedAccessToken(requireServerAccepted: true) else {
                    self.endSyncActivity(failed: false)
                    return
                }
                let deletionsCleared = await flushPendingDeletions(accessToken: accessToken)
                try await upsertAllTrips(accessToken: accessToken)
                self.endSyncActivity(failed: !deletionsCleared)
            } catch {
                let message = await self.syncFailureMessage(error)
                self.endSyncActivity(failed: true, message: message)
            }
        }
    }

    /// Called before sign-out, which purges the local cache: waits for scheduled saves
    /// still inside their debounce, and if anything failed to reach the cloud, re-pushes
    /// every trip once (as Retry does). Returns false when changes would still be lost.
    func flushPendingChanges() async -> Bool {
        guard await retryProfileSync() else { return false }
        for task in Array(tripSaveTasks.values) { await task.value }
        guard syncState == .failed || !pendingDeletions.isEmpty else { return true }
        do {
            guard let accessToken = try await authorizedAccessToken(requireServerAccepted: true),
                  await flushPendingDeletions(accessToken: accessToken) else { return false }
            try await upsertAllTrips(accessToken: accessToken)
            syncState = .idle
            syncErrorMessage = nil
            return true
        } catch {
            return false
        }
    }

    private func upsertAllTrips(accessToken: String) async throws {
        for trip in trips {
            try await withFreshTokenIfNeeded(initialToken: accessToken) { token in
                let cloudTrip = self.tripForCloudSave(trip, accessToken: token)
                try await TripsRepository.shared.upsert(cloudTrip, accessToken: token)
            }
        }
    }

    func uploadReceipt(_ jpeg: Data, path: String, tripID: Trip.ID, expenseID: Expense.ID) async throws -> String {
        guard let accessToken = try await authorizedAccessToken() else {
            throw AuthError(message: "Sign in to upload the receipt photo.")
        }
        return try await withFreshTokenIfNeeded(initialToken: accessToken) { token in
            try await ReceiptStorage.shared.upload(
                jpeg,
                path: path,
                assetType: "receipt",
                tripID: tripID,
                recordID: expenseID,
                accessToken: token
            )
        }
    }

    /// Uploads a trip cover photo to the shared private `receipts` bucket and returns its
    /// storage path. The path is namespaced under the uploader's lowercased user id so
    /// storage RLS (which compares the leading folder to `auth.uid()`) accepts the write.
    func uploadTripCover(_ jpeg: Data, tripID: Trip.ID) async throws -> String {
        let path = "\(currentUser.id.uuidString.lowercased())/cover-\(tripID.uuidString.lowercased()).jpg"
        guard let accessToken = try await authorizedAccessToken() else {
            throw AuthError(message: "Sign in to upload the trip cover.")
        }
        return try await withFreshTokenIfNeeded(initialToken: accessToken) { token in
            try await ReceiptStorage.shared.upload(
                jpeg,
                path: path,
                assetType: "trip_cover",
                tripID: tripID,
                recordID: tripID,
                accessToken: token
            )
        }
    }

    /// Signed image URLs keyed by storage path, with the time they should be refreshed
    /// (kept under the server-side expiry so a cached URL never hands back an expired link).
    @ObservationIgnored private var signedURLCache: [String: (url: URL, refreshAfter: Date)] = [:]
    @ObservationIgnored private var pendingSignBatch: [String: [CheckedContinuation<URL?, Never>]] = [:]
    @ObservationIgnored private var signBatchDrainTask: Task<Void, Never>?
    @ObservationIgnored private var signedURLGeneration = 0

    /// Resolves a stored image reference (a storage path, or a legacy public/signed URL)
    /// into a currently-valid signed URL for display. Concurrent requests within a short
    /// coalescing window are signed in a single Supabase batch POST instead of fanning out.
    func signedImageURL(for stored: String) async -> URL? {
        let path = ReceiptStorage.storagePath(from: stored)
        guard !path.isEmpty else { return nil }
        if let cached = signedURLCache[path], cached.refreshAfter > Date() {
            return cached.url
        }
        return await withCheckedContinuation { continuation in
            pendingSignBatch[path, default: []].append(continuation)
            guard signBatchDrainTask == nil else { return }
            let generation = signedURLGeneration
            signBatchDrainTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(15))
                guard let self, self.signedURLGeneration == generation else { return }
                let batch = self.pendingSignBatch
                self.pendingSignBatch = [:]
                self.signBatchDrainTask = nil
                guard !batch.isEmpty else { return }

                let paths = Array(batch.keys)
                var resolved: [String: URL] = [:]
                if let accessToken = try? await self.authorizedAccessToken() {
                    resolved = (try? await self.withFreshTokenIfNeeded(initialToken: accessToken) { token in
                        try await ReceiptStorage.shared.signedURLs(
                            paths: paths,
                            expiresIn: 3600,
                            accessToken: token
                        )
                    }) ?? [:]
                }

                let isCurrentGeneration = self.signedURLGeneration == generation && !Task.isCancelled
                if isCurrentGeneration {
                    let refreshAfter = Date().addingTimeInterval(50 * 60)
                    for (batchPath, url) in resolved {
                        self.signedURLCache[batchPath] = (url, refreshAfter)
                    }
                }
                for (batchPath, waiters) in batch {
                    let url = isCurrentGeneration ? resolved[batchPath] : nil
                    for waiter in waiters {
                        waiter.resume(returning: url)
                    }
                }
            }
        }
    }

    /// Returns a cover as a UIKit image for editing. Reuses the stable-path cache
    /// first, then refreshes from a signed URL when the image is not on this device.
    func editableTripCover(from stored: String) async -> UIImage? {
        let path = ReceiptStorage.storagePath(from: stored)
        guard !path.isEmpty else { return nil }
        if let cached = await ImageCache.shared.image(for: path) { return cached }
        guard let url = await signedImageURL(for: path) else { return nil }
        return await ImageCache.shared.download(from: url, for: path)
    }

    /// Clears expired signed URL entries and queued batch tasks when the account
    /// changes, so a new user never waits on or reuses another account's image signing.
    private func resetSignedImageURLs() {
        signedURLGeneration += 1
        signedURLCache = [:]
        signBatchDrainTask?.cancel()
        signBatchDrainTask = nil
        let stranded = pendingSignBatch
        pendingSignBatch = [:]
        for waiters in stranded.values {
            for waiter in waiters {
                waiter.resume(returning: nil)
            }
        }
    }

    // Internal (not private): the trip-feed extension in FeedFeature.swift runs its
    // repository calls through the same token validation/refresh pipeline.
    func authorizedAccessToken(requireServerAccepted: Bool = false) async throws -> String? {
        // Screenshot fixtures are never a network-backed account.
        guard !AppStoreDemoData.isEnabled else { return nil }
        // Reuse the stored token only while it's a real, non-expired user JWT. Sending an
        // expired/malformed one lets the request reach Postgres as the anonymous role,
        // where RLS rejects the write with a 403 (auth.uid() is null) — the failure mode
        // that produced silent "couldn't save to cloud" errors on device.
        if let accessToken, Self.isUsableUserToken(accessToken) {
            if !requireServerAccepted {
                return accessToken
            }
            if await AuthService.shared.isSessionAccepted(accessToken: accessToken) {
                return accessToken
            }
        }
        // No usable token: try to mint a fresh one from the refresh token.
        let hadToken = accessToken != nil
        let refreshed: String?
        do {
            refreshed = try await refreshAccessToken?()
        } catch {
            // Couldn't refresh. With no prior token this is just a signed-out, local-only
            // session (stay silent); with one, the session is genuinely broken (surface it).
            if hadToken {
                throw AuthError(message: "Your session expired. Please sign in again to sync.")
            }
            return nil
        }
        // Nil means there's no session to authenticate with — callers treat that as local-only.
        guard let refreshed else { return nil }
        await MainActor.run {
            self.accessToken = refreshed
            self.bindIdentity(accessToken: refreshed)
        }
        // A refresh that still doesn't yield a usable user token means the session is broken.
        guard Self.isUsableUserToken(refreshed) else {
            throw AuthError(message: "Your session expired. Please sign in again to sync.")
        }
        if requireServerAccepted {
            guard await AuthService.shared.isSessionAccepted(accessToken: refreshed) else {
                throw AuthError(message: "Your session isn't reaching the server. Please sign out and sign in again.")
            }
        }
        return refreshed
    }

    func withFreshTokenIfNeeded<T>(
        initialToken: String,
        operation: (String) async throws -> T
    ) async throws -> T {
        do {
            return try await operation(initialToken)
        } catch let error as AuthError where error.statusCode == 401 || error.statusCode == 403 {
            // 401 = the token was expired/rejected. A 403 with our RLS setup can mean the
            // write reached Postgres unauthenticated (auth.uid() null). Both are worth one
            // retry with a freshly minted token — but only when the refresh actually yields
            // a different one, so a genuine permission 403 (e.g. editing a trip you're not a
            // member of) isn't retried in vain.
            guard let refreshed = try await refreshAccessToken?(), refreshed != initialToken else { throw error }
            await MainActor.run {
                self.accessToken = refreshed
                self.bindIdentity(accessToken: refreshed)
            }
            return try await operation(refreshed)
        }
    }

    /// Ensures a local-only trip created under a pre-auth random UUID can be inserted under
    /// the signed-in account. Existing shared trips that already include the authenticated
    /// user keep their original creator/owner id.
    private func tripForCloudSave(_ trip: Trip, accessToken: String) -> Trip {
        guard let userID = Self.userID(fromJWT: accessToken),
              trip.creatorID != userID,
              !trip.members.contains(where: { $0.id == userID }) else {
            return trip
        }
        let reanchored = trip.reanchoringCreator(to: userID)
        if let index = trips.firstIndex(where: { $0.id == trip.id }) {
            trips[index] = reanchored
        }
        return reanchored
    }

    // MARK: Settlements

    func settleKey(_ settlement: Settlement) -> String {
        "\(settlement.from.id.uuidString)->\(settlement.to.id.uuidString)"
    }

    func history(tripID: Trip.ID, for settlement: Settlement) -> [SettlementRecord] {
        trip(tripID)?.settlementRecords[settleKey(settlement)] ?? []
    }

    func setHistory(_ records: [SettlementRecord], tripID: Trip.ID, for settlement: Settlement) {
        guard let index = trips.firstIndex(where: { $0.id == tripID }) else { return }
        trips[index].settlementRecords[settleKey(settlement)] = records
        persist(trips[index])
    }

    /// Remaining on a transfer = original amount minus confirmed settlement payments.
    func remaining(tripID: Trip.ID, for settlement: Settlement) -> Double {
        let confirmed = history(tripID: tripID, for: settlement)
            .filter { $0.status == .confirmed }
            .reduce(0) { $0 + $1.amount }
        return max(0, SplitEngine.roundToTwo(settlement.amount - confirmed))
    }

    func isFullySettled(tripID: Trip.ID, _ settlement: Settlement) -> Bool {
        remaining(tripID: tripID, for: settlement) <= 0.005
    }

    /// The creditor's one-tap "they paid me back": records the full remaining balance
    /// of a transfer as an already-confirmed payment, so the debt drops out of the
    /// Settle Up card and shows under the trip's History.
    func confirmSettled(tripID: Trip.ID, settlement: Settlement) {
        guard let index = trips.firstIndex(where: { $0.id == tripID }) else { return }
        let rem = remaining(tripID: tripID, for: settlement)
        guard rem > 0.005 else { return }
        trips[index].settlementRecords[settleKey(settlement), default: []].insert(
            SettlementRecord(
                amount: rem, method: .cash,
                note: String(localized: "Marked as paid"),
                status: .confirmed, date: Date()
            ),
            at: 0
        )
        persist(trips[index])
    }

    // MARK: Comments

    func comments(for expenseID: Expense.ID, in tripID: Trip.ID) -> [ExpenseComment] {
        trip(tripID)?.comments[expenseID.uuidString] ?? []
    }

    func addComment(_ text: String, to expenseID: Expense.ID, in tripID: Trip.ID) {
        guard let index = trips.firstIndex(where: { $0.id == tripID }) else { return }
        let comment = ExpenseComment(
            authorID: currentUser.id,
            authorName: currentUser.name,
            text: text
        )
        trips[index].comments[expenseID.uuidString, default: []].append(comment)
        persist(trips[index])
    }

    func deleteComment(_ commentID: ExpenseComment.ID, from expenseID: Expense.ID, in tripID: Trip.ID) {
        guard let index = trips.firstIndex(where: { $0.id == tripID }) else { return }
        trips[index].comments[expenseID.uuidString]?.removeAll { $0.id == commentID }
        persist(trips[index])
    }

    // MARK: Feed state

    /// Feed posts per trip, newest first. Posts live in their own `trip_feed_posts`
    /// table (see `FeedFeature.swift`), loaded on demand when the Feed tab opens and
    /// mutated optimistically by the feed methods in that file. State lives here (not
    /// in the extension) because extensions can't add storage to an @Observable class.
    var feedNextCursors: [Trip.ID: FeedRepository.Cursor] = [:]
    var feedRequests: [Trip.ID: UUID] = [:]
    @ObservationIgnored var feedEpoch = UUID()

    func resetFeedState() {
        feedEpoch = UUID()
        feedPostsByTrip = [:]
        feedNextCursors = [:]
        feedRequests = [:]
        hasLoadedBlockedUsers = false
    }

    var feedPostsByTrip: [Trip.ID: [FeedPost]] = [:]
}
