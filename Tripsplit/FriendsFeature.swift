import SwiftUI

// MARK: - Models

/// A profile viewed through its share link. Decoded from the `profile_by_token` RPC,
/// which returns identity + a lightweight trip summary regardless of trip membership.
nonisolated struct PublicProfile: Decodable {
    let userID: UUID
    var isSelf: Bool = false
    /// Relationship of the viewer to this profile: `none`, `requested` (I sent a
    /// pending request), `incoming` (they sent me one), or `accepted`.
    var friendStatus: String = "none"
    var displayName: String = ""
    var avatarPath: String?
    var bio: String = ""
    /// Month and day only — the server never sends the year.
    var birthday: MonthDay?
    var visitedPlaceNames: [String] = []
    var trips: [PublicTripSummary] = []
    var showcase = ProfileShowcase()
    /// Whether the owner shares badges; friends' devices compute them from what's shown.
    var badgesVisible = true

    enum CodingKeys: String, CodingKey {
        case userID, isSelf, friendStatus, displayName, avatarPath, bio
        case birthday, visitedPlaces, trips, showcase, badgesVisible
    }

    init(userID: UUID) {
        self.userID = userID
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        userID = try c.decode(UUID.self, forKey: .userID)
        isSelf = try c.decodeIfPresent(Bool.self, forKey: .isSelf) ?? false
        friendStatus = try c.decodeIfPresent(String.self, forKey: .friendStatus) ?? "none"
        displayName = try c.decodeIfPresent(String.self, forKey: .displayName) ?? ""
        avatarPath = try c.decodeIfPresent(String.self, forKey: .avatarPath)
        bio = try c.decodeIfPresent(String.self, forKey: .bio) ?? ""
        if let raw = try c.decodeIfPresent(String.self, forKey: .birthday) {
            birthday = MonthDay(serverValue: raw)
        }
        visitedPlaceNames = try c.decodeIfPresent([String].self, forKey: .visitedPlaces) ?? []
        trips = try c.decodeIfPresent([PublicTripSummary].self, forKey: .trips) ?? []
        showcase = (try? c.decodeIfPresent(ProfileShowcase.self, forKey: .showcase)) ?? ProfileShowcase()
        badgesVisible = try c.decodeIfPresent(Bool.self, forKey: .badgesVisible) ?? true
    }

    /// The owner's own profile as a friend would receive it from `profile_by_token`,
    /// built from local data for "Viewing as Friends". Mirrors the server's filtering —
    /// keep the two in step (`20260928000000_profile_showcase.sql`).
    @MainActor
    static func preview(of profile: UserProfile, user: Person, trips: [Trip]) -> PublicProfile {
        let visible = profile.visibility
        var preview = PublicProfile(userID: user.id)
        preview.displayName = user.name
        preview.avatarPath = user.avatarURL
        preview.bio = visible.bio ? profile.bio : ""
        if visible.birthday, let dob = profile.dateOfBirth {
            preview.birthday = MonthDay(date: dob, calendar: UserProfile.dobCalendar)
        }
        preview.visitedPlaceNames = visible.places ? profile.visitedPlaces : []
        // `profile_by_token` lists trips the owner created, archived or not.
        preview.trips = visible.trips
            ? trips.filter { $0.creatorID == user.id }
                .sorted { ($0.startDate ?? .distantPast) > ($1.startDate ?? .distantPast) }
                .map(PublicTripSummary.init(trip:))
            : []
        preview.badgesVisible = visible.badges
        var showcase = ProfileShowcase()
        showcase.cover = profile.showcase.cover
        if visible.details {
            showcase.homeBase = profile.showcase.homeBase
            showcase.languages = profile.showcase.languages
            showcase.travelStyles = profile.showcase.travelStyles
        }
        if visible.bio { showcase.prompts = profile.showcase.prompts }
        if visible.places {
            showcase.favoritePlace = profile.showcase.favoritePlace
            showcase.favoriteMemory = profile.showcase.favoriteMemory
        }
        if visible.badges { showcase.pinnedBadges = profile.showcase.pinnedBadges }
        if visible.bucketList { showcase.bucketList = profile.showcase.bucketList }
        if visible.moments { showcase.moments = profile.showcase.moments }
        preview.showcase = showcase
        return preview
    }

    /// The counts a friend's device can derive from what this profile shares, for badges.
    @MainActor var visibleStats: ProfileStats {
        var stats = ProfileStats()
        let places = visitedPlaces
        stats.places = places.count
        stats.countries = Set(places.compactMap { PlaceRegion.isoCode(forRegionIn: $0.name) }).count
        stats.trips = trips.count
        stats.days = ProfileStats.daysAway(spans: trips.map { ($0.startDate, $0.endDate) })
        return stats
    }

    /// Pinned badges when the owner picked some, otherwise what the shared counts earn.
    @MainActor var displayedBadges: [ProfileBadge] {
        guard badgesVisible else { return [] }
        let pinned = showcase.pinned
        return pinned.isEmpty ? Array(ProfileBadge.earned(for: visibleStats).prefix(ProfileBadge.pinLimit)) : pinned
    }

    /// A safe, non-empty display name for headers.
    var name: String { displayName.trimmingCharacters(in: .whitespaces).isEmpty ? "TripSplit User" : displayName }

    /// A `Person` shim so the shared avatar/initials views can render this profile.
    @MainActor var person: Person {
        Person(id: userID, name: name, color: personColor(for: userID), avatarURL: avatarPath)
    }

    /// Stored place names first, then trip locations not already listed — mirrors the
    /// owner's own "Where I've been" merge, with trip dates attached where known.
    @MainActor var visitedPlaces: [VisitedPlace] {
        var places = visitedPlaceNames.map { VisitedPlace(name: $0, date: nil) }
        for trip in trips {
            guard let location = trip.location?.trimmingCharacters(in: .whitespaces), !location.isEmpty else { continue }
            let date = trip.startDate ?? trip.endDate
            if let index = places.firstIndex(where: { $0.name.caseInsensitiveCompare(location) == .orderedSame }) {
                if places[index].date == nil, let date {
                    places[index] = VisitedPlace(name: places[index].name, date: date)
                }
            } else {
                places.append(VisitedPlace(name: location, date: date))
            }
        }
        return places
    }
}

/// A trip as shown on someone else's profile: just enough to render a cover card.
nonisolated struct PublicTripSummary: Identifiable, Decodable {
    let id: UUID
    var name: String = "Trip"
    var location: String?
    var startDate: Date?
    var endDate: Date?
    var coverImageURL: String?

    enum CodingKeys: String, CodingKey {
        case id, name, location, startDate, endDate, coverImageURL
    }

    /// Trip dates round-trip through the blob as ISO-8601 strings (`.iso8601` strategy).

    /// A local trip as `profile_by_token` would summarize it (for the friends preview).
    init(trip: Trip) {
        id = trip.id
        name = trip.name
        location = trip.location
        startDate = trip.startDate
        endDate = trip.endDate
        coverImageURL = trip.coverImageURL
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? "Trip"
        location = try c.decodeIfPresent(String.self, forKey: .location)
        if let raw = try c.decodeIfPresent(String.self, forKey: .startDate) { startDate = BackendDate.parse(raw) }
        if let raw = try c.decodeIfPresent(String.self, forKey: .endDate) { endDate = BackendDate.parse(raw) }
        coverImageURL = try c.decodeIfPresent(String.self, forKey: .coverImageURL)
    }

    /// Compact "Apr 2025" style label, matching the profile's place cards.
    var dateText: String? {
        (startDate ?? endDate)?.formatted(.dateTime.month(.abbreviated).year())
    }
}

/// An accepted friend, from the `friends_overview` RPC. Carries the friend's own
/// share token so tapping their row opens their full profile.
nonisolated struct Friend: Identifiable, Decodable {
    let userID: UUID
    var displayName: String = ""
    var avatarPath: String?
    var bio: String = ""
    var shareToken: String = ""
    var id: UUID { userID }

    var name: String { displayName.trimmingCharacters(in: .whitespaces).isEmpty ? "TripSplit User" : displayName }
    @MainActor var person: Person { Person(id: userID, name: name, color: personColor(for: userID), avatarURL: avatarPath) }
}

/// A pending friend request (incoming or outgoing).
nonisolated struct FriendRequest: Identifiable, Decodable {
    let friendshipID: UUID
    let userID: UUID
    var displayName: String = ""
    var avatarPath: String?
    var id: UUID { friendshipID }

    var name: String { displayName.trimmingCharacters(in: .whitespaces).isEmpty ? "TripSplit User" : displayName }
    @MainActor var person: Person { Person(id: userID, name: name, color: personColor(for: userID), avatarURL: avatarPath) }
}

nonisolated struct FriendsOverview: Decodable {
    var friends: [Friend] = []
    var incoming: [FriendRequest] = []
    var outgoing: [FriendRequest] = []
}

/// Wraps a share token so it can drive an `.sheet(item:)` presentation.
struct SharedProfileLink: Identifiable {
    let id = UUID()
    let token: String
}

/// Deterministic member-palette color for a user id. Uses raw UUID bytes (not
/// `hashValue`, which is per-launch randomized) so a person keeps one color.
func personColor(for id: UUID) -> Color {
    let bytes = id.uuid
    let index = Int(bytes.0 ^ bytes.7 ^ bytes.15) % memberPalette.count
    return Color(hex: memberPalette[index])
}

// MARK: - Repository (Supabase RPC)

/// Direct REST calls to the friends/profile RPCs. Stateless actor mirroring
/// `ProfilesRepository`; all functions are `security definer` and granted to
/// `authenticated`, so a valid user JWT is required.
actor FriendsRepository {
    static let shared = FriendsRepository()
    private let session = BackendSecurity.secureSession

    func profile(token: String, accessToken: String) async throws -> PublicProfile {
        let data = try await rpc("profile_by_token", ["p_token": token], accessToken: accessToken)
        return try JSONDecoder().decode(PublicProfile.self, from: data)
    }

    func overview(accessToken: String) async throws -> FriendsOverview {
        let data = try await rpc("friends_overview", [:], accessToken: accessToken)
        return try JSONDecoder().decode(FriendsOverview.self, from: data)
    }

    /// Returns the resulting edge state: `requested` or `accepted`.
    func sendRequest(token: String, accessToken: String) async throws -> String {
        let data = try await rpc("send_friend_request", ["p_token": token], accessToken: accessToken)
        return (try? JSONDecoder().decode(String.self, from: data)) ?? "requested"
    }

    func respond(friendshipID: UUID, accept: Bool, accessToken: String) async throws {
        _ = try await rpc("respond_friend_request",
                          ["p_friendship_id": friendshipID.uuidString, "p_accept": accept],
                          accessToken: accessToken)
    }

    func removeFriend(userID: UUID, accessToken: String) async throws {
        _ = try await rpc("remove_friend", ["p_other_user_id": userID.uuidString], accessToken: accessToken)
    }

    private func rpc(_ name: String, _ params: [String: Any], accessToken: String) async throws -> Data {
        let body = try JSONSerialization.data(withJSONObject: params)
        return try await send("POST", "/rest/v1/rpc/\(name)", accessToken: accessToken, body: body)
    }

    private func send(_ method: String, _ path: String, accessToken: String, body: Data? = nil) async throws -> Data {
        guard SupabaseConfig.isConfigured, let url = URL(string: SupabaseConfig.url + path) else {
            throw AuthError(message: "Supabase isn't configured.")
        }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue(SupabaseConfig.anonKey, forHTTPHeaderField: "apikey")
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = body

        let (data, response): (Data, URLResponse)
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            BackendSecurity.log("Friends network failure", error: error)
            throw AuthError(message: "Couldn't reach the server. Check your connection.")
        }
        guard let http = response as? HTTPURLResponse else {
            throw AuthError(message: "No response from the server.")
        }
        guard (200..<300).contains(http.statusCode) else {
            // Surface the server's own message (e.g. "This profile link is invalid.") when present.
            let serverMessage = (try? JSONDecoder().decode(PostgRESTError.self, from: data))?.message
            BackendSecurity.log("Friends request rejected", statusCode: http.statusCode)
            throw AuthError(message: serverMessage ?? "Request failed (HTTP \(http.statusCode)).",
                            statusCode: http.statusCode)
        }
        return data
    }

    private struct PostgRESTError: Decodable { let message: String? }
}

// MARK: - Store

/// Main-actor observable holder for the signed-in user's friends graph and share
/// token. Reuses `TripStore` for token acquisition/refresh and image signing so the
/// same session handling covers friends requests. Injected via `.environment`.
@MainActor
@Observable
final class FriendsStore {
    var friends: [Friend] = []
    var incoming: [FriendRequest] = []
    var outgoing: [FriendRequest] = []
    private(set) var shareToken: String?

    /// Set once from `ContentView`; used only for token/session plumbing.
    @ObservationIgnored weak var store: TripStore?

    /// Pulls the friends overview and (once) the user's own share token.
    func refresh() async {
        guard let store, let token = try? await store.authorizedAccessToken() else { return }
        if let overview = try? await store.withFreshTokenIfNeeded(initialToken: token, operation: { t in
            try await FriendsRepository.shared.overview(accessToken: t)
        }) {
            friends = overview.friends
            incoming = overview.incoming
            outgoing = overview.outgoing
        }
        if shareToken == nil {
            let userID = store.currentUser.id
            shareToken = try? await store.withFreshTokenIfNeeded(initialToken: token) { t in
                try await ProfilesRepository.shared.fetchShareToken(userID: userID, accessToken: t)
            } ?? nil
        }
    }

    /// The shareable deep link, mirroring trip invite links (`tripsplit://profile?token=…`).
    func shareURL() -> URL? {
        guard let shareToken else { return nil }
        var components = URLComponents()
        components.scheme = "tripsplit"
        components.host = "profile"
        components.queryItems = [URLQueryItem(name: "token", value: shareToken)]
        return components.url
    }

    func viewProfile(token: String) async throws -> PublicProfile {
        guard let store, let accessToken = try await store.authorizedAccessToken() else {
            throw AuthError(message: "Sign in to view profiles.")
        }
        return try await store.withFreshTokenIfNeeded(initialToken: accessToken) { t in
            try await FriendsRepository.shared.profile(token: token, accessToken: t)
        }
    }

    /// Sends a friend request via a share token; returns the resulting edge state.
    @discardableResult
    func addFriend(token: String) async throws -> String {
        guard let store, let accessToken = try await store.authorizedAccessToken() else {
            throw AuthError(message: "Sign in to add friends.")
        }
        let status = try await store.withFreshTokenIfNeeded(initialToken: accessToken) { t in
            try await FriendsRepository.shared.sendRequest(token: token, accessToken: t)
        }
        await refresh()
        return status
    }

    func respond(_ request: FriendRequest, accept: Bool) async {
        guard let store, let accessToken = try? await store.authorizedAccessToken() else { return }
        try? await store.withFreshTokenIfNeeded(initialToken: accessToken) { t in
            try await FriendsRepository.shared.respond(friendshipID: request.friendshipID, accept: accept, accessToken: t)
        }
        await refresh()
    }

    func removeFriend(_ userID: UUID) async {
        guard let store, let accessToken = try? await store.authorizedAccessToken() else { return }
        try? await store.withFreshTokenIfNeeded(initialToken: accessToken) { t in
            try await FriendsRepository.shared.removeFriend(userID: userID, accessToken: t)
        }
        await refresh()
    }

    func reset() {
        friends = []
        incoming = []
        outgoing = []
        shareToken = nil
    }
}

// MARK: - Friends section (on the user's own profile)

/// Surfaced near the top of the Profile tab whenever someone has sent a pending friend
/// request, so it isn't buried below places and trips.
struct IncomingFriendRequestsSection: View {
    @Environment(FriendsStore.self) private var friends

    var body: some View {
        if !friends.incoming.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text("Friend requests")
                        .font(.app(.title3, .bold))
                        .foregroundStyle(Theme.ink)
                    Text(verbatim: "\(friends.incoming.count)")
                        .font(.app(.footnote, .semibold))
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
                .accessibilityElement(children: .combine)
                .accessibilityAddTraits(.isHeader)

                ForEach(friends.incoming) { request in
                    RequestRow(request: request)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)
                        .readableSurface(cornerRadius: Theme.cardRadius)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

/// Incoming requests + accepted friends, shown as a card on `ProfileDetailView`.
/// Tapping a friend opens their full profile via `onOpenProfile`.
struct FriendsSection: View {
    @Environment(FriendsStore.self) private var friends
    /// Set to false when `IncomingFriendRequestsSection` is rendered higher on the page.
    var showsIncomingRequests = true
    /// Called with a share token to present that person's profile.
    var onOpenProfile: (String) -> Void

    /// The friend awaiting removal confirmation — unfriending is not undoable from here.
    @State private var pendingRemoval: Friend?

    var body: some View {
        // 10, matching the other Profile sections: a heading 14pt off its own content but
        // only 18 off the previous section floated between the two.
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text("Friends")
                    .font(.app(.title3, .bold))
                if !friends.friends.isEmpty {
                    Text(verbatim: "\(friends.friends.count)")
                        .font(.app(.footnote, .semibold))
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
                Spacer()
                NavigationLink {
                    FriendsListView()
                } label: {
                    Image(systemName: "chevron.right")
                        .font(.app(.footnote, .bold))
                        .foregroundStyle(.primary)
                        .frame(width: 30, height: 30)
                        .background(Theme.fieldBackground, in: .circle)
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("See all friends")
            }
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isHeader)

            if showsIncomingRequests {
                ForEach(friends.incoming) { request in
                    RequestRow(request: request)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 12)
                        .readableSurface(cornerRadius: Theme.cardRadius)
                }
            }

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 14) {
                    if let url = friends.shareURL() {
                        ShareLink(item: url) {
                            VStack(spacing: 6) {
                                Image(systemName: "plus")
                                    .font(.app(.title3, .semibold))
                                    .foregroundStyle(Theme.accent)
                                    .frame(width: 60, height: 60)
                                    .overlay(Circle().stroke(style: StrokeStyle(lineWidth: 1.5, dash: [5, 4]))
                                        .foregroundStyle(.secondary))
                                Text("Invite")
                                    .font(.app(.caption, .medium))
                                    .foregroundStyle(Theme.accent)
                                    .lineLimit(1)
                                    .frame(width: 72)
                            }
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Invite a friend")
                    }
                    ForEach(friends.friends) { friend in
                        Button { onOpenProfile(friend.shareToken) } label: {
                            VStack(spacing: 6) {
                                AvatarView(person: friend.person, size: 60)
                                Text(verbatim: friend.name)
                                    .font(.app(.caption, .medium))
                                    .foregroundStyle(.primary)
                                    .lineLimit(1)
                                    .frame(width: 72)
                            }
                        }
                        .buttonStyle(.plain)
                        // `FriendsStore.removeFriend` existed with no way to reach it
                        // from anywhere in the app.
                        .contextMenu {
                            Button("View Profile") { onOpenProfile(friend.shareToken) }
                            Button("Remove Friend", role: .destructive) {
                                pendingRemoval = friend
                            }
                        }
                    }
                    if friends.friends.isEmpty {
                        Text("Share your profile to connect with travel buddies. Friends you add show up here.")
                            .font(.app(.subheadline))
                            .foregroundStyle(.secondary)
                            .frame(width: 240, alignment: .leading)
                    }
                }
                .padding(.horizontal, 16)
            }
            .padding(.horizontal, -16)

            // Requests the user sent. They were fetched into `friends.outgoing` and then
            // never rendered, so a sent request looked like it had gone nowhere.
            if !friends.outgoing.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Sent")
                        .font(.app(.subheadline, .semibold))
                        .foregroundStyle(.secondary)
                    ForEach(friends.outgoing) { request in
                        HStack(spacing: 12) {
                            AvatarView(person: request.person, size: 32)
                            Text(verbatim: request.name)
                                .font(.app(.subheadline))
                                .lineLimit(1)
                            Spacer()
                            Text("Pending")
                                .font(.app(.caption))
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                .padding(14)
                .readableSurface(cornerRadius: Theme.cardRadius)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .confirmationDialog("Remove friend?", isPresented: .init(get: { pendingRemoval != nil },
                                                                 set: { if !$0 { pendingRemoval = nil } }),
                            titleVisibility: .visible, presenting: pendingRemoval) { friend in
            Button("Remove Friend", role: .destructive) {
                Task { await friends.removeFriend(friend.userID) }
            }
            Button("Cancel", role: .cancel) {}
        } message: { friend in
            Text("You'll both need to add each other again to reconnect. \(friend.name) isn't notified.")
        }
    }
}

/// One incoming friend request with accept/decline actions.
private struct RequestRow: View {
    @Environment(FriendsStore.self) private var friends
    let request: FriendRequest
    @State private var busy = false

    var body: some View {
        HStack(spacing: 12) {
            AvatarView(person: request.person, size: 40)
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: request.name)
                    .font(.app(.subheadline, .semibold))
                    .lineLimit(1)
                Text("wants to connect")
                    .font(.app(.caption))
                    .foregroundStyle(.secondary)
            }
            Spacer()
            if busy {
                ProgressView()
            } else {
                Button {
                    busy = true
                    Task { await friends.respond(request, accept: false); busy = false }
                } label: {
                    Image(systemName: "xmark")
                        .font(.app(.subheadline, .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 36, height: 36)
                        .background(.secondary.opacity(0.12), in: .circle)
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Decline friend request")
                Button {
                    busy = true
                    Task { await friends.respond(request, accept: true); busy = false }
                } label: {
                    Image(systemName: "checkmark")
                        .font(.app(.subheadline, .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 36, height: 36)
                        .background(Theme.accent, in: .circle)
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Accept friend request")
            }
        }
    }
}

// MARK: - Friends list (full management)

/// The whole friends graph on one screen: everyone the user is connected to, both
/// directions of pending request, and a field for pasting someone's share link. The
/// profile rail only ever showed accepted friends, and `removeFriend` had no UI at all.
struct FriendsListView: View {
    @Environment(FriendsStore.self) private var friends

    @State private var linkText = ""
    @State private var isAdding = false
    @State private var addResult: String?
    @State private var addFailure: String?
    @State private var viewingProfile: SharedProfileLink?
    @State private var pendingRemoval: Friend?

    /// Accepts a full `tripsplit://profile?token=…` link or a bare token, so pasting
    /// whatever the other person sent works either way.
    private var parsedToken: String? {
        let trimmed = linkText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let components = URLComponents(string: trimmed),
           let token = components.queryItems?.first(where: { $0.name == "token" })?.value,
           !token.isEmpty {
            return token
        }
        return trimmed.contains("/") || trimmed.contains(" ") ? nil : trimmed
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                addCard

                if !friends.incoming.isEmpty {
                    section("Requests") {
                        ForEach(friends.incoming) { RequestRow(request: $0) }
                    }
                }

                if !friends.outgoing.isEmpty {
                    section("Sent") {
                        ForEach(friends.outgoing) { request in
                            HStack(spacing: 12) {
                                AvatarView(person: request.person, size: 40)
                                Text(verbatim: request.name)
                                    .font(.app(.subheadline, .medium))
                                    .lineLimit(1)
                                Spacer()
                                Text("Pending")
                                    .font(.app(.caption))
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }

                section("Friends") {
                    if friends.friends.isEmpty {
                        Text("Share your profile to connect with travel buddies. Friends you add show up here.")
                            .font(.app(.subheadline))
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(friends.friends) { friend in
                            Button { viewingProfile = SharedProfileLink(token: friend.shareToken) } label: {
                                HStack(spacing: 12) {
                                    AvatarView(person: friend.person, size: 44)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(verbatim: friend.name)
                                            .font(.app(.subheadline, .medium))
                                            .foregroundStyle(.primary)
                                            .lineLimit(1)
                                        if !friend.bio.trimmingCharacters(in: .whitespaces).isEmpty {
                                            Text(verbatim: friend.bio)
                                                .font(.app(.caption))
                                                .foregroundStyle(.secondary)
                                                .lineLimit(1)
                                        }
                                    }
                                    Spacer(minLength: 0)
                                    Button {
                                        pendingRemoval = friend
                                    } label: {
                                        Image(systemName: "person.badge.minus")
                                            .font(.app(.subheadline))
                                            .foregroundStyle(Theme.negative)
                                            .frame(width: 36, height: 36)
                                            .contentShape(.rect)
                                    }
                                    .buttonStyle(.plain)
                                    .accessibilityLabel("Remove Friend")
                                }
                                .contentShape(.rect)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
            .padding()
            .padding(.bottom, 80) // Clearance for the floating dock.
        }
        .background { AppBackground() }
        .navigationTitle("Friends")
        .navigationBarTitleDisplayMode(.inline)
        .refreshable { await friends.refresh() }
        .task { await friends.refresh() }
        .sheet(item: $viewingProfile) { link in
            NavigationStack { SharedProfileView(token: link.token) }
        }
        .confirmationDialog("Remove friend?", isPresented: .init(get: { pendingRemoval != nil },
                                                                 set: { if !$0 { pendingRemoval = nil } }),
                            titleVisibility: .visible, presenting: pendingRemoval) { friend in
            Button("Remove Friend", role: .destructive) {
                Task { await friends.removeFriend(friend.userID) }
            }
            Button("Cancel", role: .cancel) {}
        } message: { friend in
            Text("You'll both need to add each other again to reconnect. \(friend.name) isn't notified.")
        }
    }

    private var addCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Add by link")
                .font(.app(.headline))
            Text("Paste the profile link a friend sent you.")
                .font(.app(.caption))
                .foregroundStyle(.secondary)

            HStack(spacing: 10) {
                TextField("tripsplit://profile?token=…", text: $linkText)
                    .font(.app(.subheadline))
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .lineLimit(1)
                if isAdding {
                    ProgressView()
                } else {
                    Button(action: add) {
                        Image(systemName: "plus.circle.fill")
                            .font(.app(.title3))
                            .foregroundStyle(parsedToken == nil ? .secondary : Theme.accent)
                    }
                    .buttonStyle(.plain)
                    .disabled(parsedToken == nil)
                    .accessibilityLabel("Add friend")
                }
            }
            .padding(.horizontal, 14).padding(.vertical, 12)
            .background(Theme.fieldBackground, in: .rect(cornerRadius: 12))

            if let addResult {
                Label(addResult == "accepted" ? "You're now friends" : "Request sent",
                      systemImage: addResult == "accepted" ? "checkmark.circle.fill" : "paperplane.fill")
                    .font(.app(.caption, .semibold))
                    .foregroundStyle(Theme.positive)
            }
            if let addFailure {
                Text(verbatim: addFailure)
                    .font(.app(.caption))
                    .foregroundStyle(Theme.negative)
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .readableSurface(cornerRadius: Theme.cardRadius)
    }

    private func section<Content: View>(_ title: LocalizedStringKey,
                                        @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title)
                .font(.app(.subheadline, .semibold))
                .foregroundStyle(.secondary)
            content()
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .readableSurface(cornerRadius: Theme.cardRadius)
    }

    private func add() {
        guard let token = parsedToken else { return }
        isAdding = true
        addResult = nil
        addFailure = nil
        Task {
            do {
                addResult = try await friends.addFriend(token: token)
                linkText = ""
            } catch {
                addFailure = (error as? AuthError)?.message ?? "Couldn't add that profile."
            }
            isAdding = false
        }
    }
}

// MARK: - Shared profile view (someone else's profile)

/// Renders a profile opened via its share link: identity, bio, birthday, places,
/// and trips, plus an Add-friend control reflecting the current relationship.
struct SharedProfileView: View {
    @Environment(FriendsStore.self) private var friends
    @Environment(AuthStore.self) private var auth
    @Environment(TripStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    let token: String

    @State private var profile: PublicProfile?
    @State private var loadError: String?
    @State private var isLoading = true
    @State private var friendStatus = "none"
    @State private var actionBusy = false
    @State private var reportTarget: ModerationTarget?
    @State private var profileToBlock: PublicProfile?
    @State private var safetyError: String?
    @State private var showPlanTrip = false
    @State private var showSignIn = false
    /// The trip just created from "Plan a trip together", awaiting its invite.
    @State private var plannedTrip: Trip?
    @State private var inviteURL: URL?
    @State private var inviteBusy = false
    @State private var inviteError: String?

    var body: some View {
        Group {
            if let profile {
                content(profile)
            } else if isLoading {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                errorState
            }
        }
        .background { AppBackground() }
        .navigationTitle("Profile")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if let profile, !profile.isSelf {
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        Button {
                            reportTarget = ModerationTarget(
                                contentType: "profile",
                                contentID: profile.userID,
                                authorID: profile.userID,
                                label: "profile"
                            )
                        } label: {
                            Label("Report Profile", systemImage: "exclamationmark.bubble")
                        }
                        Button(role: .destructive) { profileToBlock = profile } label: {
                            Label("Block Account", systemImage: "person.crop.circle.badge.xmark")
                        }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                    }
                    .accessibilityLabel("Profile safety options")
                }
            }
            ToolbarItem(placement: .topBarTrailing) {
                Button("Done") { dismiss() }
            }
        }
        .sheet(isPresented: $showPlanTrip) {
            AddTripView { trip in
                plannedTrip = trip
                inviteURL = nil
                inviteError = nil
                Task { await createInvite(for: trip.id) }
            }
        }
        .sheet(isPresented: $showSignIn) {
            AuthenticationSheet(reason: "Sign in to view this profile and connect with friends.")
        }
        .onChange(of: auth.isAuthenticated) { _, authenticated in
            if authenticated { Task { await load() } }
        }
        .sheet(item: $reportTarget) { target in
            ReportContentView(target: target)
        }
        .confirmationDialog(
            "Block this account?",
            isPresented: Binding(
                get: { profileToBlock != nil },
                set: { if !$0 { profileToBlock = nil } }
            ),
            titleVisibility: .visible
        ) {
            Button("Block Account", role: .destructive) {
                guard let blocked = profileToBlock else { return }
                profileToBlock = nil
                Task {
                    do {
                        try await store.blockUser(blocked.userID)
                        dismiss()
                    } catch {
                        safetyError = (error as? AuthError)?.message ?? "The account could not be blocked."
                    }
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("You will stop seeing each other's feed content and direct interactions.")
        }
        .alert("Safety action failed", isPresented: Binding(
            get: { safetyError != nil },
            set: { if !$0 { safetyError = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(verbatim: safetyError ?? "")
        }
        .task(id: token) { await load() }
    }

    private func content(_ profile: PublicProfile) -> some View {
        ScrollView {
            ProfileShowcaseContent(profile: profile, mutual: profile.isSelf ? nil : mutual(with: profile)) {
                if !profile.isSelf {
                    VStack(spacing: 10) {
                        addFriendButton
                        if friendStatus == "accepted" {
                            planTripControls(for: profile)
                        }
                    }
                }
            }
            .padding()
            .padding(.bottom, 40)
        }
    }

    @ViewBuilder
    private var addFriendButton: some View {
        switch friendStatus {
        case "accepted":
            Label("Friends", systemImage: "checkmark.circle.fill")
                .font(.app(.subheadline, .semibold))
                .foregroundStyle(Theme.positive)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 12)
                .controlSurface(in: .capsule)
        case "requested":
            Label("Request sent", systemImage: "clock")
                .font(.app(.subheadline, .semibold))
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 12)
                .controlSurface(in: .capsule)
        default:
            Button {
                actionBusy = true
                Task {
                    if let status = try? await friends.addFriend(token: token) { friendStatus = status }
                    actionBusy = false
                }
            } label: {
                Group {
                    if actionBusy {
                        ProgressView().tint(.white)
                    } else {
                        Label(friendStatus == "incoming" ? "Accept friend" : "Add friend",
                              systemImage: "person.badge.plus")
                            .font(.app(.subheadline, .semibold))
                            .foregroundStyle(Theme.onAccent)
                    }
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 12)
            }
            .buttonStyle(.plain)
            .actionFill(tint: Theme.accent)
            .disabled(actionBusy)
        }
    }

    private func mutual(with profile: PublicProfile) -> MutualContext {
        MutualContext.between(viewerID: store.currentUser.id,
                              viewerPlaces: store.profileVisitedPlaces,
                              viewerTrips: store.trips,
                              viewerBucket: store.userProfile.showcase.bucketList,
                              friend: profile)
    }

    /// "Plan a trip together": the usual new-trip sheet, then the trip's ordinary invite
    /// link to send the friend. Membership stays consent-based — they join by accepting.
    @ViewBuilder
    private func planTripControls(for profile: PublicProfile) -> some View {
        if let plannedTrip {
            VStack(alignment: .leading, spacing: 12) {
                Text("“\(plannedTrip.name)” is ready. Send \(profile.name) the invite so they can join.")
                    .font(.app(.subheadline))
                    .foregroundStyle(Theme.ink)
                    .fixedSize(horizontal: false, vertical: true)
                if let inviteURL {
                    ShareLink(item: inviteURL,
                              message: Text("Join me on “\(plannedTrip.name)” in TripSplit")) {
                        Label("Send invite to \(profile.name)", systemImage: "paperplane.fill")
                            .font(.app(.subheadline, .semibold))
                            .foregroundStyle(Theme.onAccent)
                            .frame(maxWidth: .infinity, minHeight: 44)
                    }
                    .buttonStyle(.plain)
                    .actionFill(tint: Theme.accent)
                } else {
                    Button {
                        Task { await createInvite(for: plannedTrip.id) }
                    } label: {
                        Group {
                            if inviteBusy {
                                ProgressView()
                            } else {
                                Label("Create invite link", systemImage: "link")
                            }
                        }
                        .font(.app(.subheadline, .semibold))
                        .frame(maxWidth: .infinity, minHeight: 44)
                    }
                    .buttonStyle(.plain)
                    .controlSurface(in: .capsule)
                    .disabled(inviteBusy)
                }
                if let inviteError {
                    Text(verbatim: inviteError)
                        .font(.app(.caption))
                        .foregroundStyle(Theme.negative)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .panelPadding(horizontal: 16, vertical: 14)
            .homePanel(cornerRadius: Theme.cardRadius)
        } else {
            Button { showPlanTrip = true } label: {
                Label("Plan a trip together", systemImage: "suitcase.fill")
                    .font(.app(.subheadline, .semibold))
                    .foregroundStyle(Theme.onAccent)
                    .frame(maxWidth: .infinity, minHeight: 44)
            }
            .buttonStyle(.plain)
            .actionFill(tint: Theme.accent)
        }
    }

    /// The new trip is saved to the cloud in the background, and the invite RPC needs
    /// the row to exist — so a first failure right after creating it is retried briefly.
    private func createInvite(for tripID: Trip.ID) async {
        inviteBusy = true
        inviteError = nil
        defer { inviteBusy = false }
        for attempt in 0..<3 {
            do {
                inviteURL = try await store.createInvitationLink(for: tripID)
                return
            } catch {
                if attempt == 2 {
                    inviteError = (error as? AuthError)?.message ?? String(localized: "Couldn't create the invite. Try again.")
                } else {
                    try? await Task.sleep(for: .seconds(1.5))
                }
            }
        }
    }

    private var errorState: some View {
        VStack(spacing: 14) {
            Image(systemName: "person.crop.circle.badge.exclamationmark")
                .font(.app(size: 40))
                .foregroundStyle(.secondary)
            // The error text is already-localized copy from `AuthError`; only the
            // fallback is a key this bundle can translate.
            Group {
                if let loadError {
                    Text(verbatim: loadError)
                } else {
                    Text("Couldn't load this profile.")
                }
            }
                .font(.app(.subheadline))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            if !auth.isAuthenticated {
                Button {
                    showSignIn = true
                } label: {
                    Text("Sign In")
                        .font(.app(.subheadline, .semibold))
                        .foregroundStyle(Theme.onAccent)
                        .padding(.horizontal, 24)
                        .padding(.vertical, 12)
                }
                .buttonStyle(.plain)
                .actionFill(tint: Theme.accent)
            }
        }
        .padding(32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func load() async {
        guard auth.isAuthenticated else {
            isLoading = false
            loadError = "Sign in to view this profile."
            return
        }
        isLoading = true
        do {
            let loaded = try await friends.viewProfile(token: token)
            profile = loaded
            friendStatus = loaded.friendStatus
        } catch {
            loadError = (error as? AuthError)?.message ?? "Couldn't load this profile."
        }
        isLoading = false
    }
}

/// Cover card for a trip on someone else's profile (path + name only, no full Trip).
struct SummaryTripCard: View {
    let trip: PublicTripSummary

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            cover
                .frame(width: 220, height: 148)
                .clipShape(.rect(cornerRadius: 18))

            Text(verbatim: trip.name)
                .font(.app(.subheadline, .semibold))
                .lineLimit(1)

            if let location = trip.location?.trimmingCharacters(in: .whitespaces), !location.isEmpty {
                Label {
                    Text(verbatim: location)
                } icon: {
                    Image(systemName: "mappin.and.ellipse")
                }
                .font(.app(.caption))
                .foregroundStyle(.secondary)
                .lineLimit(1)
            }

            if let dateText = trip.dateText {
                Text(verbatim: dateText)
                    .font(.app(.caption))
                    .foregroundStyle(.secondary)
            }
        }
        .frame(width: 220, alignment: .leading)
    }

    @ViewBuilder
    private var cover: some View {
        if let path = trip.coverImageURL, !path.isEmpty {
            CachedStorageImage(path: path) { phase in
                if case .success(let image) = phase {
                    image.resizable().scaledToFill()
                } else {
                    coverFallback
                }
            }
        } else {
            coverFallback
        }
    }

    private var coverFallback: some View {
        LinearGradient(colors: [personColor(for: trip.id), personColor(for: trip.id).opacity(0.6)],
                       startPoint: .topLeading, endPoint: .bottomTrailing)
            .overlay {
                Image(systemName: "airplane.departure")
                    .font(.app(size: 34, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.3))
            }
    }
}
