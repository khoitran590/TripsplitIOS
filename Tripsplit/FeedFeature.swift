import SwiftUI
import PhotosUI
import UIKit
import MapKit

// MARK: - Trip feed models

/// A post on a trip's feed: text and/or photos shared by a member, with comments and
/// emoji reactions from the group. Unlike expenses, feed posts do NOT live in the trip's
/// JSON blob — each post is its own row in `public.trip_feed_posts`, so posting,
/// commenting, and reacting never race with expense edits or with activity on other
/// posts. Photos follow the receipts-bucket convention: the post stores object *paths*
/// resolved to signed URLs at display time.
nonisolated struct FeedPost: Identifiable, Codable {
    var id = UUID()
    var authorID: Person.ID
    var authorName: String
    var text: String
    var photoPaths: [String] = []
    /// Optional place tag the author attached when posting (display name only).
    var locationName: String?
    /// Exact selected place when the author chose a MapKit result. Legacy posts retain
    /// only `locationName` and are destination-biased geocoded by the Map tab.
    var location: ExpenseLocation?
    var date: Date
    var comments: [ExpenseComment] = []
    /// Emoji reactions: emoji → the members who dropped it.
    var reactions: [String: [Person.ID]] = [:]

    init(
        id: UUID = UUID(),
        authorID: Person.ID,
        authorName: String,
        text: String,
        photoPaths: [String] = [],
        locationName: String? = nil,
        location: ExpenseLocation? = nil,
        date: Date = Date(),
        comments: [ExpenseComment] = [],
        reactions: [String: [Person.ID]] = [:]
    ) {
        self.id = id
        self.authorID = authorID
        self.authorName = authorName
        self.text = text
        self.photoPaths = photoPaths
        self.locationName = locationName
        self.location = location
        self.date = date
        self.comments = comments
        self.reactions = reactions
    }
}

/// A group poll embedded inside a feed post. Options are encoded inside `FeedPost.text`
/// via `[poll]...[/poll]` and votes live in `FeedPost.reactions["poll:<index>"]` so they
/// sync through the existing `update_feed_interactions` RPC with zero schema drift.
nonisolated struct FeedPoll: Equatable, Sendable {
    var options: [String]

    static func reactionKey(for index: Int) -> String { "poll:\(index)" }
    static func isPollReactionKey(_ key: String) -> Bool { key.hasPrefix("poll:") }
}

/// A snapshot of a trip expense shared to the feed. Encoded inside `FeedPost.text`
/// via `[expense]...[/expense]` so members can see the bill summary and tap through
/// to `ExpenseDetailView`.
nonisolated struct FeedExpenseSnapshot: Equatable, Sendable {
    var expenseID: UUID
    var title: String
    var amountText: String
    var payerName: String
    var participantCount: Int
    var itemCount: Int
}

/// Parsed representation of `FeedPost.text`, separating user caption text from any
/// attached `FeedPoll` or `FeedExpenseSnapshot`.
nonisolated struct FeedParsedContent: Equatable, Sendable {
    var caption: String
    var poll: FeedPoll?
    var expense: FeedExpenseSnapshot?
}

extension FeedPost {
    private static let pollStartTag = "[poll]"
    private static let pollEndTag = "[/poll]"
    private static let expenseStartTag = "[expense]"
    private static let expenseEndTag = "[/expense]"

    nonisolated static func composeBody(
        caption: String,
        poll: FeedPoll? = nil,
        expense: FeedExpenseSnapshot? = nil
    ) -> String {
        var parts: [String] = []
        let trimmed = caption.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            parts.append(trimmed)
        }
        if let poll {
            let cleanOptions = poll.options
                .map { $0.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            if cleanOptions.count >= 2 {
                parts.append(([pollStartTag] + cleanOptions + [pollEndTag]).joined(separator: "\n"))
            }
        }
        if let expense {
            let safeTitle = expense.title.replacingOccurrences(of: "|", with: "/").replacingOccurrences(of: "\n", with: " ")
            let safeAmount = expense.amountText.replacingOccurrences(of: "|", with: "/").replacingOccurrences(of: "\n", with: " ")
            let safePayer = expense.payerName.replacingOccurrences(of: "|", with: "/").replacingOccurrences(of: "\n", with: " ")
            let payload = "\(expense.expenseID.uuidString)|\(safeTitle)|\(safeAmount)|\(safePayer)|\(expense.participantCount)|\(expense.itemCount)"
            parts.append("\(expenseStartTag)\n\(payload)\n\(expenseEndTag)")
        }
        return parts.joined(separator: "\n")
    }

    private static let parsedContentLock = NSLock()
    private static var parsedContentCache: [String: FeedParsedContent] = [:]

    nonisolated var parsedContent: FeedParsedContent {
        Self.parsedContentLock.lock()
        if let hit = Self.parsedContentCache[text] {
            Self.parsedContentLock.unlock()
            return hit
        }
        Self.parsedContentLock.unlock()

        var remaining = text
        var parsedPoll: FeedPoll?
        var parsedExpense: FeedExpenseSnapshot?

        if let start = remaining.range(of: Self.pollStartTag),
           let end = remaining.range(of: Self.pollEndTag, range: start.upperBound..<remaining.endIndex) {
            let inner = String(remaining[start.upperBound..<end.lowerBound])
            let options = inner
                .components(separatedBy: .newlines)
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            if options.count >= 2 {
                parsedPoll = FeedPoll(options: options)
            }
            remaining.removeSubrange(start.lowerBound..<end.upperBound)
        }

        if let start = remaining.range(of: Self.expenseStartTag),
           let end = remaining.range(of: Self.expenseEndTag, range: start.upperBound..<remaining.endIndex) {
            let inner = String(remaining[start.upperBound..<end.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
            let fields = inner.components(separatedBy: "|")
            if fields.count >= 5, let id = UUID(uuidString: fields[0]) {
                let count = Int(fields[4]) ?? 1
                let items = fields.count >= 6 ? (Int(fields[5]) ?? 0) : 0
                parsedExpense = FeedExpenseSnapshot(
                    expenseID: id,
                    title: fields[1],
                    amountText: fields[2],
                    payerName: fields[3],
                    participantCount: count,
                    itemCount: items
                )
            }
            remaining.removeSubrange(start.lowerBound..<end.upperBound)
        }

        let parsed = FeedParsedContent(
            caption: remaining.trimmingCharacters(in: .whitespacesAndNewlines),
            poll: parsedPoll,
            expense: parsedExpense
        )
        Self.parsedContentLock.lock()
        if Self.parsedContentCache.count >= 512 { Self.parsedContentCache.removeAll(keepingCapacity: true) }
        Self.parsedContentCache[text] = parsed
        Self.parsedContentLock.unlock()
        return parsed
    }
}

// MARK: - Feed repository (Supabase PostgREST)

/// Reads and writes `public.trip_feed_posts` directly over PostgREST. RLS scopes every
/// operation to trip members (see `supabase_schema.sql`): members read, authors insert
/// and edit their own posts, and authors or the trip owner delete. Comments/reactions go
/// through a database RPC which rejects attempts to alter another user's interactions.
actor FeedRepository {
    static let shared = FeedRepository()

    private let session: URLSession
    init(session: URLSession = BackendSecurity.secureSession) { self.session = session }

    /// One table row. `comments`/`reactions` round-trip through the same Codable shapes
    /// the app uses elsewhere; dates inside them are client-encoded ISO 8601.
    private struct Row: Codable {
        var id: UUID
        var tripID: UUID
        var authorID: UUID
        var authorName: String
        var body: String
        var photoPaths: [String]
        var locationName: String?
        var locationLatitude: Double?
        var locationLongitude: Double?
        var locationAddress: String?
        var comments: [ExpenseComment]
        var reactions: [String: [UUID]]
        var createdAt: Date

        enum CodingKeys: String, CodingKey {
            case id
            case tripID = "trip_id"
            case authorID = "author_id"
            case authorName = "author_name"
            case body
            case photoPaths = "photo_paths"
            case locationName = "location_name"
            case locationLatitude = "location_latitude"
            case locationLongitude = "location_longitude"
            case locationAddress = "location_address"
            case comments
            case reactions
            case createdAt = "created_at"
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            id = try c.decode(UUID.self, forKey: .id)
            tripID = try c.decode(UUID.self, forKey: .tripID)
            authorID = try c.decode(UUID.self, forKey: .authorID)
            authorName = try c.decode(String.self, forKey: .authorName)
            body = try c.decode(String.self, forKey: .body)
            photoPaths = try c.decode([String].self, forKey: .photoPaths)
            locationName = try c.decodeIfPresent(String.self, forKey: .locationName)
            locationLatitude = try c.decodeIfPresent(Double.self, forKey: .locationLatitude)
            locationLongitude = try c.decodeIfPresent(Double.self, forKey: .locationLongitude)
            locationAddress = try c.decodeIfPresent(String.self, forKey: .locationAddress)
            comments = try c.decodeIfPresent([ExpenseComment].self, forKey: .comments) ?? []
            reactions = try c.decodeIfPresent([String: [UUID]].self, forKey: .reactions) ?? [:]
            createdAt = try c.decode(Date.self, forKey: .createdAt)
        }

        init(post: FeedPost, tripID: UUID) {
            id = post.id
            self.tripID = tripID
            authorID = post.authorID
            authorName = post.authorName
            body = post.text
            photoPaths = post.photoPaths
            locationName = post.locationName
            locationLatitude = post.location?.latitude
            locationLongitude = post.location?.longitude
            locationAddress = post.location?.address
            comments = post.comments
            reactions = post.reactions
            createdAt = post.date
        }

        var post: FeedPost {
            FeedPost(
                id: id,
                authorID: authorID,
                authorName: authorName,
                text: body,
                photoPaths: photoPaths,
                locationName: locationName,
                location: locationLatitude.flatMap { latitude in
                    locationLongitude.map { longitude in
                        ExpenseLocation(
                            name: locationName ?? "Place",
                            address: locationAddress,
                            latitude: latitude,
                            longitude: longitude
                        )
                    }
                },
                date: createdAt,
                comments: comments,
                reactions: reactions
            )
        }
    }

    /// Columns accepted when creating a post. Interaction state and timestamps are
    /// intentionally omitted: Postgres owns their defaults, so a client cannot seed a
    /// new post with forged comments/reactions or manipulate feed ordering.
    private struct InsertRow: Encodable {
        let id: UUID
        let tripID: UUID
        let authorID: UUID
        let authorName: String
        let body: String
        let photoPaths: [String]
        let locationName: String?
        let locationLatitude: Double?
        let locationLongitude: Double?
        let locationAddress: String?

        enum CodingKeys: String, CodingKey {
            case id
            case tripID = "trip_id"
            case authorID = "author_id"
            case authorName = "author_name"
            case body
            case photoPaths = "photo_paths"
            case locationName = "location_name"
            case locationLatitude = "location_latitude"
            case locationLongitude = "location_longitude"
            case locationAddress = "location_address"
        }

        init(post: FeedPost, tripID: UUID) {
            id = post.id
            self.tripID = tripID
            authorID = post.authorID
            authorName = post.authorName
            body = post.text
            photoPaths = post.photoPaths
            locationName = post.locationName
            locationLatitude = post.location?.latitude
            locationLongitude = post.location?.longitude
            locationAddress = post.location?.address
        }
    }

    private let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }()

    /// Postgres renders `timestamptz` with fractional seconds, while dates the client
    /// wrote inside jsonb have none — accept both.
    private let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom(BackendDate.decode)
        return decoder
    }()

    nonisolated struct Cursor: Equatable, Sendable {
        let createdAt: String // Preserve PostgreSQL microseconds exactly across pages.
        let id: UUID
    }

    struct Page {
        let posts: [FeedPost]
        let next: Cursor?
    }

    private struct PageRow: Decodable {
        let row: Row
        let timestamp: String
        init(from decoder: Decoder) throws {
            row = try Row(from: decoder)
            let c = try decoder.container(keyedBy: Row.CodingKeys.self)
            timestamp = try c.decode(String.self, forKey: .createdAt)
        }
    }

    func fetchPage(tripID: UUID, accessToken: String, before: Cursor? = nil,
                   locationsOnly: Bool = false, limit: Int = 40) async throws -> Page {
        let size = min(max(limit, 1), 100)
        var query = URLComponents()
        query.path = "/rest/v1/trip_feed_posts"
        let columns = "id,trip_id,author_id,author_name,body,photo_paths,location_name,location_latitude,location_longitude,location_address,created_at"
        query.queryItems = [
            URLQueryItem(name: "trip_id", value: "eq.\(tripID.uuidString)"),
            URLQueryItem(name: "select", value: locationsOnly ? columns : columns + ",comments,reactions"),
            URLQueryItem(name: "order", value: "created_at.desc,id.desc"),
            URLQueryItem(name: "limit", value: String(size))
        ]
        if let before {
            query.queryItems?.append(URLQueryItem(name: "or", value:
                "(created_at.lt.\(before.createdAt),and(created_at.eq.\(before.createdAt),id.lt.\(before.id.uuidString)))"))
        }
        if locationsOnly { query.queryItems?.append(URLQueryItem(name: "and", value: "(or(location_name.not.is.null,location_latitude.not.is.null))")) }
        // A positive timezone offset must survive PostgREST's form-query decoding.
        let path = query.string!.replacingOccurrences(of: "+", with: "%2B")
        let data = try await send("GET", path, accessToken: accessToken)
        let rows = try decoder.decode([PageRow].self, from: data)
        let cursor = rows.count == size ? rows.last.map { Cursor(createdAt: $0.timestamp, id: $0.row.id) } : nil
        return Page(posts: rows.map { $0.row.post }, next: cursor)
    }

    /// Complete paged reads for map projections and integration callers. Feed UI uses
    /// fetchPage directly, so scrolling does not eagerly download its entire history.
    func fetch(tripID: UUID, accessToken: String, locationsOnly: Bool = false) async throws -> [FeedPost] {
        var posts: [FeedPost] = []
        var cursor: Cursor?
        repeat {
            try Task.checkCancellation()
            let page = try await fetchPage(tripID: tripID, accessToken: accessToken,
                                           before: cursor, locationsOnly: locationsOnly)
            posts.append(contentsOf: page.posts)
            cursor = page.next
        } while cursor != nil
        return posts
    }

    /// A post of the user's own that carries photos: just enough to offer its photos as
    /// profile Moments.
    nonisolated struct PhotoPost: Decodable, Sendable {
        let tripID: UUID
        let photoPaths: [String]
        let locationName: String?

        enum CodingKeys: String, CodingKey {
            case tripID = "trip_id"
            case photoPaths = "photo_paths"
            case locationName = "location_name"
        }
    }

    /// The author's own posts that have photos, newest first, across every trip they can
    /// still read (RLS limits rows to trips they're a member of).
    func photoPosts(authorID: UUID, accessToken: String) async throws -> [PhotoPost] {
        let path = "/rest/v1/trip_feed_posts?author_id=eq.\(authorID.uuidString.lowercased())"
            + "&select=trip_id,photo_paths,location_name&order=created_at.desc&limit=200"
        let data = try await send("GET", path, accessToken: accessToken)
        return try decoder.decode([PhotoPost].self, from: data).filter { !$0.photoPaths.isEmpty }
    }

    func insert(_ post: FeedPost, tripID: UUID, accessToken: String) async throws {
        let body = try encoder.encode(InsertRow(post: post, tripID: tripID))
        _ = try await send(
            "POST",
            "/rest/v1/trip_feed_posts",
            accessToken: accessToken,
            body: body,
            extraHeaders: ["Prefer": "return=minimal"]
        )
    }

    /// Pushes one post's comments and reactions through the hardened interaction RPC.
    /// The database validates that the caller changed only their own comments/reactions;
    /// a stale snapshot is rejected rather than overwriting another member's new activity.
    func updateInteractions(for post: FeedPost, accessToken: String) async throws {
        struct Parameters: Encodable {
            let postID: UUID
            let comments: [ExpenseComment]
            let reactions: [String: [UUID]]

            enum CodingKeys: String, CodingKey {
                case postID = "p_post_id"
                case comments = "p_comments"
                case reactions = "p_reactions"
            }
        }
        let body = try encoder.encode(Parameters(
            postID: post.id,
            comments: post.comments,
            reactions: post.reactions
        ))
        _ = try await send(
            "POST",
            "/rest/v1/rpc/update_feed_interactions",
            accessToken: accessToken,
            body: body,
            extraHeaders: ["Prefer": "return=minimal"]
        )
    }

    /// Rewrites a post's text and location tag (the author editing their own post).
    func updateBody(postID: UUID, text: String, locationName: String?, location: ExpenseLocation?, accessToken: String) async throws {
        struct Patch: Encodable {
            let body: String
            // Encode nil explicitly so clearing a location tag nulls the column
            // (encodeIfPresent would omit the key and leave the old tag in place).
            let locationName: String?
            let locationLatitude: Double?
            let locationLongitude: Double?
            let locationAddress: String?
            enum CodingKeys: String, CodingKey {
                case body
                case locationName = "location_name"
                case locationLatitude = "location_latitude"
                case locationLongitude = "location_longitude"
                case locationAddress = "location_address"
            }
            func encode(to encoder: Encoder) throws {
                var c = encoder.container(keyedBy: CodingKeys.self)
                try c.encode(body, forKey: .body)
                try c.encode(locationName, forKey: .locationName)
                try c.encode(locationLatitude, forKey: .locationLatitude)
                try c.encode(locationLongitude, forKey: .locationLongitude)
                try c.encode(locationAddress, forKey: .locationAddress)
            }
        }
        let body = try encoder.encode(Patch(
            body: text,
            locationName: locationName,
            locationLatitude: location?.latitude,
            locationLongitude: location?.longitude,
            locationAddress: location?.address
        ))
        _ = try await send(
            "PATCH",
            "/rest/v1/trip_feed_posts?id=eq.\(postID.uuidString)",
            accessToken: accessToken,
            body: body,
            extraHeaders: ["Prefer": "return=minimal"]
        )
    }

    func delete(postID: UUID, accessToken: String) async throws {
        _ = try await send("DELETE", "/rest/v1/trip_feed_posts?id=eq.\(postID.uuidString)", accessToken: accessToken)
    }

    private func send(
        _ method: String,
        _ path: String,
        accessToken: String,
        body: Data? = nil,
        extraHeaders: [String: String] = [:]
    ) async throws -> Data {
        guard SupabaseConfig.isConfigured, let url = URL(string: SupabaseConfig.url + path) else {
            throw AuthError(message: "Supabase isn't configured.")
        }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue(SupabaseConfig.anonKey, forHTTPHeaderField: "apikey")
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        for (key, value) in extraHeaders { request.setValue(value, forHTTPHeaderField: key) }
        request.httpBody = body

        let (data, response): (Data, URLResponse)
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            BackendSecurity.log("Feed network failure", error: error)
            throw AuthError(message: "Couldn't reach the server. Check your connection.")
        }
        guard let http = response as? HTTPURLResponse else {
            BackendSecurity.log("Feed request returned no HTTP response")
            throw AuthError(message: "No response from the server.")
        }
        guard (200..<300).contains(http.statusCode) else {
            BackendSecurity.log("Feed request rejected", statusCode: http.statusCode)
            let detail = ReceiptStorage.messageField(from: String(data: data, encoding: .utf8) ?? "")
            throw AuthError(
                message: detail.map { "Feed request failed: \($0)" } ?? "Feed request failed (HTTP \(http.statusCode)).",
                statusCode: http.statusCode
            )
        }
        return data
    }
}

// MARK: - TripStore feed methods

/// Feed operations follow the app's concurrency rule: network I/O in the
/// `FeedRepository` actor, state applied back on the main actor. Interactions
/// (comments/reactions) update local state optimistically, then patch the row; on
/// failure the feed reloads from the server so the UI never drifts from the truth.
extension TripStore {
    func feedPosts(for tripID: Trip.ID) -> [FeedPost] {
        feedPostsByTrip[tripID] ?? []
    }

    /// True once `loadFeed` has completed at least once for the trip, so the UI can
    /// distinguish "still loading" from "genuinely empty".
    func hasLoadedFeed(for tripID: Trip.ID) -> Bool {
        feedPostsByTrip[tripID] != nil
    }

    func loadFeed(for tripID: Trip.ID) async throws {
        try await loadFeedPage(for: tripID, append: false)
    }

    func loadMoreFeed(for tripID: Trip.ID) async throws {
        guard feedNextCursors[tripID] != nil, feedRequests[tripID] == nil else { return }
        try await loadFeedPage(for: tripID, append: true)
    }

    private func loadFeedPage(for tripID: Trip.ID, append: Bool) async throws {
        if AppStoreDemoData.isEnabled {
            if feedPostsByTrip[tripID] == nil { feedPostsByTrip[tripID] = [] }
            return
        }
        let epoch = feedEpoch
        let requestID = UUID()
        feedRequests[tripID] = requestID
        defer { if feedRequests[tripID] == requestID { feedRequests[tripID] = nil } }
        let cursor = append ? feedNextCursors[tripID] : nil
        guard let accessToken = try await authorizedAccessToken() else {
            throw AuthError(message: "Sign in to view the trip feed.")
        }
        let needsBlockedFetch = !hasLoadedBlockedUsers || !append
        let existingBlocked = blockedUserIDs
        let (page, blocked) = try await withFreshTokenIfNeeded(initialToken: accessToken) { token in
            async let page = FeedRepository.shared.fetchPage(tripID: tripID, accessToken: token, before: cursor)
            async let blocked: Set<UUID> = needsBlockedFetch
                ? ModerationService.shared.blockedUserIDs(accessToken: token)
                : existingBlocked
            return try await (page, blocked)
        }
        try Task.checkCancellation()
        guard epoch == feedEpoch, feedRequests[tripID] == requestID else { return }
        blockedUserIDs = blocked
        hasLoadedBlockedUsers = true
        let visible = page.posts.compactMap { filteredPost($0, blocked: blocked) }
        var posts = append ? (feedPostsByTrip[tripID] ?? []).compactMap { filteredPost($0, blocked: blocked) } : []
        let existingIDs = Set(posts.map(\.id))
        posts.append(contentsOf: visible.filter { !existingIDs.contains($0.id) })
        feedPostsByTrip[tripID] = posts
        feedNextCursors[tripID] = page.next
    }

    /// The user's own trip-feed photos, newest first, offered as profile Moments. Each is
    /// captioned with its post's place, or its trip's name.
    func myFeedPhotos() async throws -> [ProfileMoment] {
        guard let accessToken = try await authorizedAccessToken() else {
            throw AuthError(message: "Sign in to choose Moments.")
        }
        let me = currentUser.id
        let posts = try await withFreshTokenIfNeeded(initialToken: accessToken) { token in
            try await FeedRepository.shared.photoPosts(authorID: me, accessToken: token)
        }
        return posts.flatMap { post in
            let place = post.locationName.map(PlaceKey.displayName(of:)) ?? ""
            let caption = place.isEmpty ? (trips.first { $0.id == post.tripID }?.name ?? "") : place
            return post.photoPaths.map { ProfileMoment(path: $0, caption: caption) }
        }
    }

    /// Independent projection keeps map pins complete even when only the first feed
    /// page is visible. Comments and reactions are not transferred for map reads.
    func feedPlaces(for tripID: Trip.ID) async throws -> [FeedPost] {
        let epoch = feedEpoch
        guard let accessToken = try await authorizedAccessToken() else { return [] }
        let (posts, blocked) = try await withFreshTokenIfNeeded(initialToken: accessToken) { token in
            async let posts = FeedRepository.shared.fetch(tripID: tripID, accessToken: token, locationsOnly: true)
            async let blocked = ModerationService.shared.blockedUserIDs(accessToken: token)
            return try await (posts, blocked)
        }
        try Task.checkCancellation()
        guard epoch == feedEpoch else { return [] }
        return posts.compactMap { filteredPost($0, blocked: blocked) }
    }

    private func filteredPost(_ post: FeedPost, blocked: Set<UUID>) -> FeedPost? {
        guard !blocked.contains(post.authorID) else { return nil }
        var visible = post
        visible.comments.removeAll { blocked.contains($0.authorID) }
        visible.reactions = visible.reactions.mapValues { $0.filter { !blocked.contains($0) } }
        return visible
    }

    func reportContent(_ target: ModerationTarget, reason: ReportReason, details: String) async throws {
        guard let accessToken = try await authorizedAccessToken() else {
            throw AuthError(message: "Sign in to submit a report.")
        }
        try await withFreshTokenIfNeeded(initialToken: accessToken) { token in
            try await ModerationService.shared.report(target, reason: reason, details: details, accessToken: token)
        }
    }

    func blockUser(_ userID: UUID) async throws {
        guard let accessToken = try await authorizedAccessToken() else {
            throw AuthError(message: "Sign in to block an account.")
        }
        try await withFreshTokenIfNeeded(initialToken: accessToken) { token in
            try await ModerationService.shared.setBlocked(true, userID: userID, accessToken: token)
        }
        blockedUserIDs.insert(userID)
        for tripID in Array(feedPostsByTrip.keys) {
            feedPostsByTrip[tripID] = feedPostsByTrip[tripID]?.compactMap {
                filteredPost($0, blocked: blockedUserIDs)
            }
        }
    }

    /// Settings → Blocked accounts reads the list from the server, so it's complete even
    /// before any trip feed has loaded.
    func refreshBlockedUsers() async throws {
        guard let accessToken = try await authorizedAccessToken() else {
            throw AuthError(message: "Sign in to see blocked accounts.")
        }
        blockedUserIDs = try await withFreshTokenIfNeeded(initialToken: accessToken) { token in
            try await ModerationService.shared.blockedUserIDs(accessToken: token)
        }
    }

    /// Their posts reappear the next time a feed loads; the friendship removed when
    /// blocking is not restored.
    func unblockUser(_ userID: UUID) async throws {
        guard let accessToken = try await authorizedAccessToken() else {
            throw AuthError(message: "Sign in to unblock an account.")
        }
        try await withFreshTokenIfNeeded(initialToken: accessToken) { token in
            try await ModerationService.shared.setBlocked(false, userID: userID, accessToken: token)
        }
        blockedUserIDs.remove(userID)
    }

    /// Uploads one feed photo to the shared private `receipts` bucket and returns its
    /// storage path, namespaced under the uploader's lowercased user id for storage RLS.
    func uploadFeedPhoto(_ jpeg: Data, tripID: Trip.ID, postID: FeedPost.ID, index: Int) async throws -> String {
        let path = "\(currentUser.id.uuidString.lowercased())/feed-\(postID.uuidString.lowercased())-\(index).jpg"
        guard let accessToken = try await authorizedAccessToken() else {
            throw AuthError(message: "Sign in to upload feed photos.")
        }
        return try await withFreshTokenIfNeeded(initialToken: accessToken) { token in
            try await ReceiptStorage.shared.upload(
                jpeg,
                path: path,
                assetType: "feed_photo",
                tripID: tripID,
                recordID: postID,
                accessToken: token
            )
        }
    }

    /// Inserts the post on the server first, then shows it — a post that failed to save
    /// should never appear in the feed.
    func addFeedPost(_ post: FeedPost, to tripID: Trip.ID) async throws {
        if AppStoreDemoData.isEnabled {
            feedPostsByTrip[tripID, default: []].insert(post, at: 0)
            return
        }
        guard let accessToken = try await authorizedAccessToken() else {
            throw AuthError(message: "Sign in to post to the trip feed.")
        }
        try await withFreshTokenIfNeeded(initialToken: accessToken) { token in
            try await FeedRepository.shared.insert(post, tripID: tripID, accessToken: token)
        }
        feedPostsByTrip[tripID, default: []].insert(post, at: 0)
    }

    /// Rewrites the current user's own post (text + location tag) locally, then patches
    /// the row; a failed patch reloads the feed to resync (same pattern as interactions).
    func editFeedPost(_ postID: FeedPost.ID, in tripID: Trip.ID, text: String, locationName: String?, location: ExpenseLocation?) {
        guard var posts = feedPostsByTrip[tripID],
              let index = posts.firstIndex(where: { $0.id == postID }),
              posts[index].authorID == currentUser.id
        else { return }
        posts[index].text = text
        posts[index].locationName = locationName
        posts[index].location = location
        feedPostsByTrip[tripID] = posts
        Task {
            guard let accessToken = try? await authorizedAccessToken() else { return }
            do {
                try await withFreshTokenIfNeeded(initialToken: accessToken) { token in
                    try await FeedRepository.shared.updateBody(
                        postID: postID, text: text, locationName: locationName, location: location, accessToken: token
                    )
                }
            } catch {
                try? await loadFeed(for: tripID)
            }
        }
    }

    /// A member may delete their own posts; the trip creator may delete any post.
    /// (Mirrors the table's delete RLS policy.)
    func canDeleteFeedPost(_ post: FeedPost, in trip: Trip) -> Bool {
        post.authorID == currentUser.id || isCreator(of: trip)
    }

    func deleteFeedPost(_ postID: FeedPost.ID, in tripID: Trip.ID) {
        feedPostsByTrip[tripID]?.removeAll { $0.id == postID }
        Task {
            guard let accessToken = try? await authorizedAccessToken() else { return }
            do {
                try await withFreshTokenIfNeeded(initialToken: accessToken) { token in
                    try await FeedRepository.shared.delete(postID: postID, accessToken: token)
                }
            } catch {
                try? await loadFeed(for: tripID)
            }
        }
    }

    func addFeedComment(_ text: String, to postID: FeedPost.ID, in tripID: Trip.ID) {
        mutateFeedPost(postID, in: tripID) { post in
            post.comments.append(ExpenseComment(
                authorID: currentUser.id,
                authorName: currentUser.name,
                text: text
            ))
        }
    }

    /// Rewrites the current user's own comment in place and stamps it as edited.
    func editFeedComment(_ commentID: ExpenseComment.ID, text: String, in postID: FeedPost.ID, tripID: Trip.ID) {
        mutateFeedPost(postID, in: tripID) { post in
            guard let index = post.comments.firstIndex(where: { $0.id == commentID }),
                  post.comments[index].authorID == currentUser.id
            else { return }
            post.comments[index].text = text
            post.comments[index].editedAt = Date()
        }
    }

    func deleteFeedComment(_ commentID: ExpenseComment.ID, from postID: FeedPost.ID, in tripID: Trip.ID) {
        mutateFeedPost(postID, in: tripID) { post in
            guard post.comments.contains(where: {
                $0.id == commentID && $0.authorID == currentUser.id
            }) else { return }
            post.comments.removeAll { $0.id == commentID && $0.authorID == currentUser.id }
        }
    }

    /// Adds the current user's reaction with `emoji`, or removes it if already present.
    func toggleFeedReaction(_ emoji: String, on postID: FeedPost.ID, in tripID: Trip.ID) {
        mutateFeedPost(postID, in: tripID) { post in
            var reactors = post.reactions[emoji] ?? []
            if let existing = reactors.firstIndex(of: currentUser.id) {
                reactors.remove(at: existing)
            } else {
                reactors.append(currentUser.id)
            }
            post.reactions[emoji] = reactors.isEmpty ? nil : reactors
        }
    }

    /// Votes (or changes the current user's vote) on a feed post poll. Stored inside
    /// `post.reactions["poll:<index>"]` so it syncs through `update_feed_interactions`
    /// while modifying only the caller's own UUID across the poll keys.
    func toggleFeedPollVote(optionIndex: Int, optionCount: Int, on postID: FeedPost.ID, in tripID: Trip.ID) {
        mutateFeedPost(postID, in: tripID) { post in
            let targetKey = FeedPoll.reactionKey(for: optionIndex)
            let alreadyVoted = (post.reactions[targetKey] ?? []).contains(currentUser.id)
            for idx in 0..<max(optionCount, optionIndex + 1) {
                let key = FeedPoll.reactionKey(for: idx)
                var voters = post.reactions[key] ?? []
                voters.removeAll { $0 == currentUser.id }
                post.reactions[key] = voters.isEmpty ? nil : voters
            }
            if !alreadyVoted {
                var voters = post.reactions[targetKey] ?? []
                voters.append(currentUser.id)
                post.reactions[targetKey] = voters
            }
        }
    }

    /// Whether a feed post is pinned to the top of the trip's feed.
    func isFeedPostPinned(_ postID: FeedPost.ID, in tripID: Trip.ID) -> Bool {
        trip(tripID)?.pinnedFeedPostIDs.contains(postID) ?? false
    }

    /// Pins or unpins a feed post on the trip, persisting to the shared trip state.
    func togglePinnedFeedPost(_ postID: FeedPost.ID, in tripID: Trip.ID) {
        guard var updated = trip(tripID) else { return }
        if let idx = updated.pinnedFeedPostIDs.firstIndex(of: postID) {
            updated.pinnedFeedPostIDs.remove(at: idx)
        } else {
            updated.pinnedFeedPostIDs.insert(postID, at: 0)
        }
        updateTrip(updated)
    }

    /// Whether an `ExpenseLocation` is already saved in the trip's `sharedMapPlaces`.
    func isFeedLocationBookmarked(_ location: ExpenseLocation, in tripID: Trip.ID) -> Bool {
        guard let trip = trip(tripID) else { return false }
        let key = Self.savedMapKey(for: location)
        return trip.sharedMapPlaces.contains { $0.key == key || $0.name.caseInsensitiveCompare(location.name) == .orderedSame }
    }

    /// Toggles an `ExpenseLocation` in the trip's `sharedMapPlaces` wishlist.
    @discardableResult
    func toggleBookmarkFeedLocation(_ location: ExpenseLocation, in tripID: Trip.ID) -> Bool {
        guard var updated = trip(tripID) else { return false }
        let key = Self.savedMapKey(for: location)
        if let idx = updated.sharedMapPlaces.firstIndex(where: { $0.key == key || $0.name.caseInsensitiveCompare(location.name) == .orderedSame }) {
            updated.sharedMapPlaces.remove(at: idx)
            updateTrip(updated)
            return false
        } else {
            let saved = SavedMapPlace(
                key: key,
                name: location.name,
                latitude: location.latitude,
                longitude: location.longitude,
                address: location.address,
                category: MapCategory.search.rawValue
            )
            updated.sharedMapPlaces.append(saved)
            updateTrip(updated)
            return true
        }
    }

    private static func savedMapKey(for location: ExpenseLocation) -> String {
        "\(location.name)@\(String(format: "%.4f,%.4f", location.latitude, location.longitude))"
    }

    /// Shares an existing trip expense to the Trip Feed as a rich snapshot post.
    func shareExpenseToFeed(_ expense: Expense, note: String = "", in tripID: Trip.ID) async throws {
        guard let trip = trip(tripID) else { return }
        let payer = trip.members.first { $0.id == expense.payerID }
        let payerName = payer?.name.isEmpty == false ? payer!.name : (expense.payerID == currentUser.id ? "You" : "Tripmate")
        let participantCount = max(1, expense.shares.isEmpty ? expense.participantIDs.count : expense.shares.filter { $0.value > 0.005 }.count)
        let snapshot = FeedExpenseSnapshot(
            expenseID: expense.id,
            title: expense.title,
            amountText: money(expense.amount, trip.currencyCode),
            payerName: payerName,
            participantCount: participantCount,
            itemCount: expense.items.count
        )
        let body = FeedPost.composeBody(caption: note, expense: snapshot)
        let post = FeedPost(
            authorID: currentUser.id,
            authorName: currentUser.name,
            text: body,
            locationName: expense.location?.name,
            location: expense.location
        )
        try await addFeedPost(post, to: tripID)
    }

    /// Applies `change` to the post locally (instant UI), then patches the row's
    /// comments/reactions on the server; a failed patch reloads the feed to resync.
    private func mutateFeedPost(_ postID: FeedPost.ID, in tripID: Trip.ID, change: (inout FeedPost) -> Void) {
        guard var posts = feedPostsByTrip[tripID],
              let index = posts.firstIndex(where: { $0.id == postID })
        else { return }
        change(&posts[index])
        let updated = posts[index]
        feedPostsByTrip[tripID] = posts
        Task {
            guard let accessToken = try? await authorizedAccessToken() else { return }
            do {
                try await withFreshTokenIfNeeded(initialToken: accessToken) { token in
                    try await FeedRepository.shared.updateInteractions(for: updated, accessToken: token)
                }
            } catch {
                try? await loadFeed(for: tripID)
            }
        }
    }
}

// MARK: - Feed views

/// Filter modes for the Trip Feed tab: stream of all posts, shared 3-column photo
/// album, location-tagged posts, or pinned logistics/polls/shared expenses.
enum TripFeedFilter: String, CaseIterable, Identifiable {
    case all, photos, places, highlights
    var id: Self { self }

    var title: LocalizedStringKey {
        switch self {
        case .all: "All"
        case .photos: "Photo Album"
        case .places: "Places"
        case .highlights: "Polls & Info"
        }
    }

    var icon: String {
        switch self {
        case .all: "rectangle.stack"
        case .photos: "photo.on.rectangle"
        case .places: "mappin.and.ellipse"
        case .highlights: "pin.fill"
        }
    }
}

/// One photo tile in the Shared Trip Photo Album grid.
private struct FeedAlbumPhotoItem: Identifiable {
    let postID: FeedPost.ID
    let photoIndex: Int
    let path: String
    let allPathsInPost: [String]
    let authorName: String
    let locationName: String?
    let caption: String
    let date: Date

    var id: String { "\(postID.uuidString)-\(photoIndex)" }
}

/// Full-screen lightbox target for inspecting, zooming, and sharing feed photos.
private struct FeedLightboxPresentation: Identifiable {
    let id = UUID()
    let paths: [String]
    let initialIndex: Int
    let authorName: String
    let locationName: String?
    let caption: String
    let date: Date
}

/// Pre-filled expense request triggered from a location pill on a feed post.
private struct FeedLocationExpenseDraft: Identifiable {
    let id = UUID()
    let title: String
    let location: ExpenseLocation?
}

/// Suggested place derived from the trip's own itinerary stops, expenses, or saved map places.
struct FeedSuggestedPlace: Identifiable, Equatable {
    var name: String
    var subtitle: String
    var location: ExpenseLocation?

    var id: String { "\(name.lowercased())|\(subtitle.lowercased())" }
}

extension Trip {
    /// Collects unique place suggestions from this trip's itinerary stops, logged
    /// expenses, and bookmarked map places so tagging a feed post takes one tap.
    var feedSuggestedPlaces: [FeedSuggestedPlace] {
        var results: [FeedSuggestedPlace] = []
        var seen: Set<String> = []

        if let itinerary {
            for (dayIndex, day) in itinerary.days.enumerated() {
                for stop in day.stops {
                    let trimmed = stop.name.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !trimmed.isEmpty, seen.insert(trimmed.lowercased()).inserted else { continue }
                    let loc: ExpenseLocation? = stop.latitude.flatMap { lat in
                        stop.longitude.map { lon in
                            ExpenseLocation(name: trimmed, address: stop.address ?? stop.area, latitude: lat, longitude: lon)
                        }
                    }
                    results.append(FeedSuggestedPlace(
                        name: trimmed,
                        subtitle: stop.address ?? "Day \(dayIndex + 1) itinerary stop",
                        location: loc
                    ))
                }
            }
        }

        for expense in expenses {
            if let loc = expense.location {
                let trimmed = loc.name.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty, seen.insert(trimmed.lowercased()).inserted else { continue }
                results.append(FeedSuggestedPlace(
                    name: trimmed,
                    subtitle: loc.address ?? "From trip expense",
                    location: loc
                ))
            }
        }

        for place in sharedMapPlaces {
            let trimmed = place.name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, seen.insert(trimmed.lowercased()).inserted else { continue }
            results.append(FeedSuggestedPlace(
                name: trimmed,
                subtitle: place.address ?? "Saved on trip map",
                location: ExpenseLocation(
                    name: trimmed,
                    address: place.address,
                    latitude: place.latitude,
                    longitude: place.longitude
                )
            ))
        }

        return results
    }
}

/// The Feed tab of a trip: a composer for new posts (text, up to 4 photos, quick group
/// polls, and 1-tap itinerary location tags), a filter bar (`All`, `Photo Album`,
/// `Places`, `Polls & Info`), pinned posts, and the group's posts.
struct TripFeedView: View {
    @Environment(TripStore.self) private var store
    let tripID: Trip.ID

    @State private var filter: TripFeedFilter = .all
    @State private var loadError: String?
    @State private var isReloading = false
    @State private var olderPostsError: String?
    @State private var lightbox: FeedLightboxPresentation?

    private var posts: [FeedPost] { store.feedPosts(for: tripID) }

    /// Sorts pinned posts to the top while preserving chronological order within pinned
    /// and unpinned groups.
    private var orderedPosts: [FeedPost] {
        let pinnedIDs = Set(store.trip(tripID)?.pinnedFeedPostIDs ?? [])
        guard !pinnedIDs.isEmpty else { return posts }
        let pinned = posts.filter { pinnedIDs.contains($0.id) }
        let unpinned = posts.filter { !pinnedIDs.contains($0.id) }
        return pinned + unpinned
    }

    private var filteredPosts: [FeedPost] {
        let pinnedIDs = Set(store.trip(tripID)?.pinnedFeedPostIDs ?? [])
        switch filter {
        case .all:
            return orderedPosts
        case .photos:
            return orderedPosts.filter { !$0.photoPaths.isEmpty }
        case .places:
            return orderedPosts.filter { ($0.locationName?.isEmpty == false) || $0.location != nil }
        case .highlights:
            return orderedPosts.filter { post in
                let parsed = post.parsedContent
                return pinnedIDs.contains(post.id) || parsed.poll != nil || parsed.expense != nil
            }
        }
    }

    private var albumPhotos: [FeedAlbumPhotoItem] {
        posts.flatMap { post in
            let parsed = post.parsedContent
            return post.photoPaths.enumerated().map { index, path in
                FeedAlbumPhotoItem(
                    postID: post.id,
                    photoIndex: index,
                    path: path,
                    allPathsInPost: post.photoPaths,
                    authorName: post.authorName.isEmpty ? "Member" : post.authorName,
                    locationName: post.locationName,
                    caption: parsed.caption,
                    date: post.date
                )
            }
        }
    }

    private func feedFeaturePill(_ title: LocalizedStringKey, icon: String) -> some View {
        Label(title, systemImage: icon)
            .font(.app(.caption, .semibold))
            .foregroundStyle(Theme.accent)
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(Theme.accent.opacity(0.12), in: .capsule)
    }

    var body: some View {
        FeedComposerCard(tripID: tripID)

        if let loadError {
            TripCard(title: "Trip Feed", icon: "photo.on.rectangle.angled") {
                VStack(spacing: 10) {
                    Text(verbatim: loadError)
                        .font(Theme.Typography.secondary).foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                    Button("Retry") { Task { await reload() } }
                        .buttonStyle(.borderedProminent)
                        .tint(Theme.accent)
                }
                .frame(maxWidth: .infinity)
            }
        } else if !store.hasLoadedFeed(for: tripID) {
            ProgressView()
                .frame(maxWidth: .infinity)
                .padding(.vertical, 32)
        } else if posts.isEmpty {
            TripCard(title: "Trip Feed", icon: "photo.on.rectangle.angled") {
                VStack(spacing: 14) {
                    ContentUnavailableView(
                        "No posts yet",
                        systemImage: "photo.on.rectangle.angled",
                        description: Text("Share trip photos, run quick group polls, tag places, or post an expense summary using the composer above.")
                    )
                    HStack(spacing: 8) {
                        feedFeaturePill("Photos", icon: "photo")
                        feedFeaturePill("Polls", icon: "chart.bar")
                        feedFeaturePill("Expenses", icon: "dollarsign.circle")
                    }
                }
                .frame(maxWidth: .infinity)
            }
        } else {
            feedFilterBar

            if filter == .photos {
                photoAlbumBentoGrid
            } else if filteredPosts.isEmpty {
                TripCard(title: "Trip Feed", icon: filter.icon) {
                    ContentUnavailableView(
                        "No matching posts",
                        systemImage: filter.icon,
                        description: Text("Switch filters or share a new post above.")
                    )
                    .frame(maxWidth: .infinity)
                }
            } else {
                LazyVStack(spacing: Theme.Space.section) {
                    ForEach(filteredPosts) { post in
                        FeedPostCard(tripID: tripID, post: post) { initialIndex in
                            openLightbox(for: post, initialIndex: initialIndex)
                        }
                    }
                }
            }
        }

        if let olderPostsError {
            Text(verbatim: olderPostsError).font(Theme.Typography.metadata).foregroundStyle(.secondary)
        }
        if store.feedNextCursors[tripID] != nil {
            Button {
                Task {
                    do { try await store.loadMoreFeed(for: tripID); olderPostsError = nil }
                    catch { olderPostsError = "Couldn't load older posts. Try again." }
                }
            } label: {
                if store.feedRequests[tripID] != nil { ProgressView() }
                else { Text("Load older posts") }
            }
            .disabled(store.feedRequests[tripID] != nil)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 12)
        }

        // `task` (not onAppear+Task) so leaving the tab cancels an in-flight load.
        Color.clear.frame(height: 0)
            .task { if !store.hasLoadedFeed(for: tripID) { await reload() } }
            .fullScreenCover(item: $lightbox) { presentation in
                FeedPhotoLightboxView(presentation: presentation)
            }
    }

    private var feedFilterBar: some View {
        HStack(spacing: 8) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(TripFeedFilter.allCases) { item in
                        Button {
                            withAnimation(.snappy) { filter = item }
                        } label: {
                            HStack(spacing: 5) {
                                Image(systemName: item.icon)
                                    .font(.app(.caption2, .bold))
                                Text(item.title)
                                    .font(.app(.caption, .semibold))
                                if item == .photos && !albumPhotos.isEmpty {
                                    Text(verbatim: "\(albumPhotos.count)")
                                        .font(.app(.caption2, .bold))
                                        .opacity(0.85)
                                }
                            }
                            .foregroundStyle(filter == item ? Theme.onAccent : Theme.ink)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)
                            .background(
                                filter == item ? AnyShapeStyle(Theme.accent) : AnyShapeStyle(Theme.surface),
                                in: .capsule
                            )
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            Spacer(minLength: 4)
            Button {
                Task { await reload() }
            } label: {
                if isReloading {
                    ProgressView().controlSize(.small)
                } else {
                    Image(systemName: "arrow.clockwise")
                        .font(.app(.caption, .bold))
                        .foregroundStyle(.secondary)
                        .frame(width: 34, height: 34)
                        .background(Theme.surface, in: .circle)
                }
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Refresh feed")
        }
    }

    /// 3-column Shared Trip Photo Album Bento Grid aggregating every uploaded feed photo.
    @ViewBuilder
    private var photoAlbumBentoGrid: some View {
        let items = albumPhotos
        if items.isEmpty {
            TripCard(title: "Photo Album", icon: "photo.on.rectangle") {
                ContentUnavailableView(
                    "No trip photos yet",
                    systemImage: "photo.badge.plus",
                    description: Text("Photos shared in the feed appear here as a shared album for the whole trip.")
                )
                .frame(maxWidth: .infinity)
            }
        } else {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Label("Shared Trip Album (\(items.count))", systemImage: "photo.stack.fill")
                        .font(Theme.Typography.rowTitle)
                        .foregroundStyle(Theme.ink)
                    Spacer()
                    Text("Tap any photo to zoom or save")
                        .font(Theme.Typography.metadata)
                        .foregroundStyle(Theme.textSecondary)
                }
                let columns = [
                    GridItem(.flexible(), spacing: 8),
                    GridItem(.flexible(), spacing: 8),
                    GridItem(.flexible(), spacing: 8)
                ]
                LazyVGrid(columns: columns, spacing: 8) {
                    ForEach(items) { item in
                        Button {
                            lightbox = FeedLightboxPresentation(
                                paths: item.allPathsInPost,
                                initialIndex: item.photoIndex,
                                authorName: item.authorName,
                                locationName: item.locationName,
                                caption: item.caption,
                                date: item.date
                            )
                        } label: {
                            FeedPhotoView(path: item.path)
                                .frame(height: 112)
                                .frame(maxWidth: .infinity)
                                .clipShape(.rect(cornerRadius: 14))
                                .overlay(alignment: .bottomLeading) {
                                    if let loc = item.locationName, !loc.isEmpty {
                                        Text(verbatim: loc)
                                            .font(.app(.caption2, .semibold))
                                            .foregroundStyle(.white)
                                            .lineLimit(1)
                                            .padding(.horizontal, 6)
                                            .padding(.vertical, 2)
                                            .background(.black.opacity(0.55), in: .capsule)
                                            .padding(6)
                                    }
                                }
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .padding(14)
            .readableSurface(cornerRadius: Theme.cardRadius)
        }
    }

    private func openLightbox(for post: FeedPost, initialIndex: Int) {
        let parsed = post.parsedContent
        lightbox = FeedLightboxPresentation(
            paths: post.photoPaths,
            initialIndex: initialIndex,
            authorName: post.authorName.isEmpty ? "Member" : post.authorName,
            locationName: post.locationName,
            caption: parsed.caption,
            date: post.date
        )
    }

    private func reload() async {
        isReloading = true
        defer { isReloading = false }
        do {
            try await store.loadFeed(for: tripID)
            loadError = nil
            olderPostsError = nil
        } catch {
            loadError = (error as? AuthError)?.message ?? "Couldn't load the trip feed."
        }
    }
}

/// Inline composer: a text field plus a multi-photo picker. Photos are uploaded to the
/// private `receipts` bucket first (paths namespaced under the poster's lowercased user
/// id), then the post row is inserted and shown.
private struct FeedComposerCard: View {
    @Environment(TripStore.self) private var store
    let tripID: Trip.ID

    @State private var text = ""
    @State private var picks: [PhotosPickerItem] = []
    @State private var previews: [UIImage] = []
    @State private var locationName: String?
    @State private var selectedLocation: ExpenseLocation?
    @State private var showLocationPicker = false
    @State private var isCreatingPoll = false
    @State private var pollOptions: [String] = ["", ""]
    @State private var isPosting = false
    @State private var postError: String?

    private var validPoll: FeedPoll? {
        guard isCreatingPoll else { return nil }
        let cleaned = pollOptions
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        return cleaned.count >= 2 ? FeedPoll(options: cleaned) : nil
    }

    private var canPost: Bool {
        guard !isPosting else { return false }
        if isCreatingPoll && validPoll == nil { return false }
        return !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || !previews.isEmpty
            || validPoll != nil
    }

    private var suggestedPlaces: [FeedSuggestedPlace] {
        Array((store.trip(tripID)?.feedSuggestedPlaces ?? []).prefix(5))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                AvatarView(person: store.currentUser, imageData: store.profileImageData, size: 34)
                TextField(isCreatingPoll ? "Ask the group a question…" : "Share a moment from the trip…", text: $text, axis: .vertical)
                    .lineLimit(1...4)
            }

            if isCreatingPoll {
                pollComposerSection
            }

            if !previews.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(Array(previews.enumerated()), id: \.offset) { index, image in
                            Image(uiImage: image)
                                .resizable().scaledToFill()
                                .frame(width: 72, height: 72)
                                .clipShape(.rect(cornerRadius: 10))
                                .overlay(alignment: .topTrailing) {
                                    Button {
                                        previews.remove(at: index)
                                        if index < picks.count { picks.remove(at: index) }
                                    } label: {
                                        Image(systemName: "xmark.circle.fill")
                                            .font(Theme.Typography.body)
                                            .foregroundStyle(.white, .black.opacity(0.55))
                                    }
                                    .buttonStyle(.plain)
                                    .padding(3)
                                }
                        }
                    }
                }
            }

            if let locationName {
                HStack(spacing: 4) {
                    Image(systemName: "mappin.and.ellipse")
                        .font(.app(.caption, .semibold))
                    Text(verbatim: locationName)
                        .font(.app(.caption, .semibold))
                        .lineLimit(1)
                    Button {
                        self.locationName = nil
                        self.selectedLocation = nil
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(Theme.Typography.metadata)
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }
                .foregroundStyle(Theme.accent)
                .padding(.horizontal, 10).padding(.vertical, 5)
                .background(Theme.accent.opacity(0.12), in: .capsule)
            } else if !suggestedPlaces.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        Text("Trip stops:")
                            .font(.app(.caption2, .semibold))
                            .foregroundStyle(Theme.textSecondary)
                        ForEach(suggestedPlaces) { place in
                            Button {
                                locationName = place.name
                                selectedLocation = place.location
                            } label: {
                                HStack(spacing: 3) {
                                    Image(systemName: "mappin")
                                        .font(.app(.caption2))
                                    Text(verbatim: place.name)
                                        .font(.app(.caption2, .semibold))
                                        .lineLimit(1)
                                }
                                .foregroundStyle(Theme.ink)
                                .padding(.horizontal, 9)
                                .padding(.vertical, 4)
                                .background(Theme.fieldBackground, in: .capsule)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }

            if let postError {
                Text(verbatim: postError).font(Theme.Typography.metadata).foregroundStyle(Theme.negative)
            }

            HStack(spacing: 12) {
                PhotosPicker(selection: $picks, maxSelectionCount: 4, matching: .images) {
                    Label("Photos", systemImage: "photo.badge.plus")
                        .font(Theme.Typography.rowTitle)
                }
                Button {
                    showLocationPicker = true
                } label: {
                    Label("Place", systemImage: "mappin.and.ellipse")
                        .font(Theme.Typography.rowTitle)
                }
                Button {
                    withAnimation(.snappy) {
                        isCreatingPoll.toggle()
                        if !isCreatingPoll { pollOptions = ["", ""] }
                    }
                } label: {
                    Label("Poll", systemImage: isCreatingPoll ? "chart.bar.doc.horizontal.fill" : "chart.bar.doc.horizontal")
                        .font(Theme.Typography.rowTitle)
                        .foregroundStyle(isCreatingPoll ? Theme.accent : .primary)
                }
                Spacer()
                Button {
                    Task { await submit() }
                } label: {
                    if isPosting {
                        ProgressView().frame(minWidth: 44)
                    } else {
                        Text("Post").font(.app(.subheadline, .bold)).frame(minWidth: 44)
                    }
                }
                .buttonStyle(.borderedProminent)
                .tint(Theme.accent)
                .disabled(!canPost)
            }
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .readableSurface(cornerRadius: Theme.cardRadius)
        .onChange(of: picks) { _, newPicks in
            Task { await loadPreviews(newPicks) }
        }
        .sheet(isPresented: $showLocationPicker) {
            FeedLocationPicker(
                tripID: tripID,
                locationName: $locationName,
                location: $selectedLocation
            )
        }
    }

    private var pollComposerSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label("Group Poll (choose 2–4 options)", systemImage: "chart.bar.doc.horizontal")
                    .font(.app(.caption, .bold))
                    .foregroundStyle(Theme.accent)
                Spacer()
                Button("Remove") {
                    withAnimation(.snappy) {
                        isCreatingPoll = false
                        pollOptions = ["", ""]
                    }
                }
                .font(.app(.caption, .semibold))
                .foregroundStyle(.secondary)
                .buttonStyle(.plain)
            }

            ForEach(pollOptions.indices, id: \.self) { index in
                HStack(spacing: 8) {
                    TextField("Option \(index + 1)", text: $pollOptions[index])
                        .font(Theme.Typography.secondary)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .background(Theme.fieldBackground, in: .rect(cornerRadius: 10))
                    if pollOptions.count > 2 {
                        Button {
                            pollOptions.remove(at: index)
                        } label: {
                            Image(systemName: "minus.circle.fill")
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            if pollOptions.count < 4 {
                Button {
                    withAnimation(.snappy) { pollOptions.append("") }
                } label: {
                    Label("Add option", systemImage: "plus.circle.fill")
                        .font(.app(.caption, .semibold))
                        .foregroundStyle(Theme.accent)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(12)
        .background(Theme.fieldBackground.opacity(0.55), in: .rect(cornerRadius: 14))
    }

    private func loadPreviews(_ items: [PhotosPickerItem]) async {
        var images: [UIImage] = []
        for item in items {
            if let data = try? await item.loadTransferable(type: Data.self),
               let prepared = await UploadImagePreparation.preparedImage(
                from: data,
                maxPixelSize: 2_200,
                compressionQuality: 0.82
               ) {
                images.append(prepared.image)
            }
        }
        previews = images
    }

    private func submit() async {
        isPosting = true
        postError = nil
        defer { isPosting = false }

        let postID = UUID()
        var paths: [String] = []
        for (index, image) in previews.enumerated() {
            let jpeg = await UploadImagePreparation.jpegData(
                from: image,
                maxPixelSize: 2_200,
                compressionQuality: 0.72
            )
            guard let jpeg else {
                postError = "Couldn't read one of the photos."
                return
            }
            do {
                paths.append(try await store.uploadFeedPhoto(
                    jpeg,
                    tripID: tripID,
                    postID: postID,
                    index: index
                ))
            } catch {
                postError = (error as? AuthError)?.message ?? "Couldn't upload the photos. Check your connection and try again."
                return
            }
        }

        let composedBody = FeedPost.composeBody(caption: text, poll: validPoll)
        let post = FeedPost(
            id: postID,
            authorID: store.currentUser.id,
            authorName: store.currentUser.name,
            text: composedBody,
            photoPaths: paths,
            locationName: locationName,
            location: selectedLocation
        )
        do {
            try await store.addFeedPost(post, to: tripID)
        } catch {
            postError = (error as? AuthError)?.message ?? "Couldn't publish the post. Check your connection and try again."
            return
        }
        text = ""
        picks = []
        previews = []
        locationName = nil
        selectedLocation = nil
        isCreatingPoll = false
        pollOptions = ["", ""]
    }
}

/// Sheet for tagging a post with a place: offers 1-tap suggestions from the trip's own
/// itinerary stops, logged expenses, and bookmarked map places, followed by MapKit
/// autocomplete over the typed query.
private struct FeedLocationPicker: View {
    @Environment(TripStore.self) private var store
    var tripID: Trip.ID? = nil
    @Binding var locationName: String?
    @Binding var location: ExpenseLocation?
    @Environment(\.dismiss) private var dismiss

    @State private var query = ""
    @State private var completer = LocationCompleter()

    private var tripSuggestions: [FeedSuggestedPlace] {
        guard let tripID, let trip = store.trip(tripID) else { return [] }
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return trip.feedSuggestedPlaces }
        return trip.feedSuggestedPlaces.filter {
            $0.name.localizedCaseInsensitiveContains(trimmed)
                || $0.subtitle.localizedCaseInsensitiveContains(trimmed)
        }
    }

    var body: some View {
        NavigationStack {
            List {
                if !query.trimmingCharacters(in: .whitespaces).isEmpty {
                    Button {
                        choose(query.trimmingCharacters(in: .whitespaces))
                    } label: {
                        Label {
                            Text("Use \u{201C}\(query.trimmingCharacters(in: .whitespaces))\u{201D}")
                        } icon: {
                            Image(systemName: "mappin.and.ellipse")
                        }
                    }
                }
                if !tripSuggestions.isEmpty {
                    Section("From your trip") {
                        ForEach(tripSuggestions) { suggestion in
                            Button {
                                locationName = suggestion.name
                                location = suggestion.location
                                dismiss()
                            } label: {
                                HStack(spacing: 10) {
                                    Image(systemName: "mappin.circle.fill")
                                        .foregroundStyle(Theme.accent)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(verbatim: suggestion.name)
                                            .font(Theme.Typography.rowTitle)
                                        Text(verbatim: suggestion.subtitle)
                                            .font(Theme.Typography.metadata)
                                            .foregroundStyle(.secondary)
                                    }
                                }
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                if !completer.results.isEmpty {
                    Section("Search results") {
                        ForEach(completer.results, id: \.self) { completion in
                            Button {
                                Task { await choose(completion) }
                            } label: {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(verbatim: completion.title).font(Theme.Typography.rowTitle)
                                    if !completion.subtitle.isEmpty {
                                        Text(verbatim: completion.subtitle)
                                            .font(Theme.Typography.metadata).foregroundStyle(.secondary)
                                    }
                                }
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
            .searchable(text: $query, prompt: "Search for a place")
            .onChange(of: query) { _, newValue in
                completer.search(newValue)
            }
            .navigationTitle("Tag Location")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }

    private func choose(_ name: String) {
        locationName = name
        location = nil
        dismiss()
    }

    private func choose(_ completion: MKLocalSearchCompletion) async {
        let fallbackName = completion.subtitle.isEmpty
            ? completion.title
            : "\(completion.title), \(completion.subtitle)"
        let request = MKLocalSearch.Request(completion: completion)
        guard let item = try? await MKLocalSearch(request: request).start().mapItems.first else {
            choose(fallbackName)
            return
        }
        let name = item.name ?? completion.title
        locationName = name
        location = ExpenseLocation(
            name: name,
            address: item.address?.fullAddress,
            latitude: item.location.coordinate.latitude,
            longitude: item.location.coordinate.longitude
        )
        dismiss()
    }
}

/// Thin `@Observable` wrapper around `MKLocalSearchCompleter` (delegate-based, main-thread).
@Observable @MainActor
private final class LocationCompleter: NSObject, @preconcurrency MKLocalSearchCompleterDelegate {
    private(set) var results: [MKLocalSearchCompletion] = []
    private let completer = MKLocalSearchCompleter()

    override init() {
        super.init()
        completer.delegate = self
        completer.resultTypes = [.pointOfInterest, .address]
    }

    func search(_ query: String) {
        let trimmed = query.trimmingCharacters(in: .whitespaces)
        if trimmed.isEmpty {
            results = []
            completer.cancel()
        } else {
            completer.queryFragment = trimmed
        }
    }

    // MKLocalSearchCompleter delivers delegate callbacks on the main queue.
    func completerDidUpdateResults(_ completer: MKLocalSearchCompleter) {
        results = completer.results
    }

    func completer(_ completer: MKLocalSearchCompleter, didFailWithError error: Error) {
        results = []
    }
}

/// One post in the trip feed: author header, pinned badge, interactive location pill,
/// text, 2×2 Bento photo grid, interactive poll or shared expense card, decluttered
/// emoji reaction bar with "who reacted" inspection, and comments.
private struct FeedPostCard: View {
    @Environment(TripStore.self) private var store
    let tripID: Trip.ID
    let post: FeedPost
    var onSelectPhoto: (Int) -> Void = { _ in }

    @State private var newComment = ""
    @State private var editingCommentID: ExpenseComment.ID?
    @State private var editedCommentText = ""
    @State private var isEditingPost = false
    @State private var editedPostText = ""
    @State private var editedLocation: String?
    @State private var editedExactLocation: ExpenseLocation?
    @State private var showEditLocationPicker = false
    @State private var showReactionPicker = false
    @State private var expenseAtLocationDraft: FeedLocationExpenseDraft?
    @State private var reportTarget: ModerationTarget?
    @State private var blockUserID: UUID?
    @State private var moderationError: String?

    private static let quickEmojis = ["👍", "❤️", "😂", "😮", "🎉", "🔥"]

    private var author: Person {
        store.trip(tripID)?.members.first { $0.id == post.authorID }
            ?? Person(id: post.authorID, name: post.authorName.isEmpty ? "Member" : post.authorName, color: .gray)
    }

    private var parsedContent: FeedParsedContent { post.parsedContent }
    private var isPinned: Bool { store.isFeedPostPinned(post.id, in: tripID) }

    var body: some View {
        let parsed = parsedContent
        VStack(alignment: .leading, spacing: 12) {
            if isPinned {
                HStack(spacing: 5) {
                    Image(systemName: "pin.fill")
                        .font(.app(.caption2, .bold))
                    Text("PINNED LOGISTICS")
                        .font(.app(.caption2, .bold))
                        .tracking(0.6)
                }
                .foregroundStyle(Theme.accent)
                .padding(.horizontal, 9)
                .padding(.vertical, 4)
                .background(Theme.accent.opacity(0.12), in: .capsule)
            }
            header
            if isEditingPost {
                postEditor
            } else if !parsed.caption.isEmpty {
                Text(verbatim: parsed.caption).font(Theme.Typography.secondary)
            }
            if let poll = parsed.poll {
                pollCard(poll)
            }
            if let expenseSnapshot = parsed.expense {
                sharedExpenseCard(expenseSnapshot)
            }
            if !post.photoPaths.isEmpty {
                photosBentoGrid
            }
            reactionBar
            if !post.comments.isEmpty {
                Divider()
                ForEach(post.comments) { comment in
                    commentRow(comment)
                }
            }
            commentField
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .readableSurface(cornerRadius: Theme.cardRadius)
        .sheet(item: $expenseAtLocationDraft) { draft in
            AddExpenseView(
                tripID: tripID,
                prefillTitle: draft.title,
                prefillLocation: draft.location,
                startWithFullSplit: true
            )
        }
        .sheet(item: $reportTarget) { target in
            ReportContentView(target: target)
        }
        .confirmationDialog(
            "Block this account?",
            isPresented: Binding(
                get: { blockUserID != nil },
                set: { if !$0 { blockUserID = nil } }
            ),
            titleVisibility: .visible
        ) {
            Button("Block Account", role: .destructive) {
                guard let userID = blockUserID else { return }
                blockUserID = nil
                Task {
                    do { try await store.blockUser(userID) }
                    catch { moderationError = (error as? AuthError)?.message ?? "The account could not be blocked." }
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Their feed posts and comments will be hidden immediately, and direct feed interaction will be disabled in both directions. You can unblock them in Settings → Blocked accounts.")
        }
        .alert(
            "Safety action failed",
            isPresented: Binding(
                get: { moderationError != nil },
                set: { if !$0 { moderationError = nil } }
            )
        ) { Button("OK", role: .cancel) {} } message: { Text(verbatim: moderationError ?? "") }
    }

    private var header: some View {
        HStack(spacing: 10) {
            AvatarView(person: author, size: 34)
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: author.name).font(Theme.Typography.rowTitle)
                Text(post.date.formatted(.relative(presentation: .named)))
                    .font(Theme.Typography.metadata).foregroundStyle(.secondary)
                if let location = post.locationName, !location.isEmpty {
                    interactiveLocationPill(location)
                }
            }
            Spacer()
            Menu {
                Button {
                    withAnimation(.snappy) {
                        store.togglePinnedFeedPost(post.id, in: tripID)
                    }
                } label: {
                    Label(isPinned ? "Unpin from top" : "Pin to top", systemImage: isPinned ? "pin.slash" : "pin")
                }
                if let trip = store.trip(tripID) {
                    if post.authorID == store.currentUser.id {
                        Button {
                            editedPostText = parsedContent.caption
                            editedLocation = post.locationName
                            editedExactLocation = post.location
                            isEditingPost = true
                        } label: {
                            Label("Edit Post", systemImage: "pencil")
                        }
                    }
                    if store.canDeleteFeedPost(post, in: trip) {
                        Button(role: .destructive) {
                            store.deleteFeedPost(post.id, in: tripID)
                        } label: {
                            Label("Delete Post", systemImage: "trash")
                        }
                    }
                }
                if post.authorID != store.currentUser.id {
                    Divider()
                    Button {
                        reportTarget = ModerationTarget(
                            contentType: "post", contentID: post.id,
                            authorID: post.authorID, label: "Post"
                        )
                    } label: { Label("Report Post", systemImage: "exclamationmark.bubble") }
                    Button(role: .destructive) { blockUserID = post.authorID } label: {
                        Label("Block Account", systemImage: "person.crop.circle.badge.xmark")
                    }
                }
            } label: {
                Image(systemName: "ellipsis")
                    .font(Theme.Typography.rowTitle)
                    .foregroundStyle(.secondary)
                    .frame(width: 30, height: 30)
                    .contentShape(.rect)
            }
        }
    }

    private func interactiveLocationPill(_ locationName: String) -> some View {
        Menu {
            Button {
                expenseAtLocationDraft = FeedLocationExpenseDraft(
                    title: locationName,
                    location: post.location
                )
            } label: {
                Label("Log expense at this place", systemImage: "plus.circle")
            }

            if let exact = post.location {
                let isSaved = store.isFeedLocationBookmarked(exact, in: tripID)
                Button {
                    store.toggleBookmarkFeedLocation(exact, in: tripID)
                } label: {
                    Label(isSaved ? "Remove from trip map" : "Save to trip map",
                          systemImage: isSaved ? "bookmark.slash" : "bookmark")
                }
                Button {
                    let item = MKMapItem(
                        location: CLLocation(latitude: exact.latitude, longitude: exact.longitude),
                        address: nil
                    )
                    item.name = exact.name
                    item.openInMaps()
                } label: {
                    Label("Open in Apple Maps", systemImage: "map")
                }
            }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "mappin.and.ellipse").font(.app(.caption2, .bold))
                Text(verbatim: locationName).font(Theme.Typography.metadata).lineLimit(1)
                Image(systemName: "chevron.down").font(.system(size: 8, weight: .bold))
            }
            .foregroundStyle(Theme.accent)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(Theme.accent.opacity(0.10), in: .capsule)
        }
        .buttonStyle(.plain)
    }

    /// Interactive Bento Poll Card rendered when a post carries a `FeedPoll`.
    private func pollCard(_ poll: FeedPoll) -> some View {
        let totalVotes = poll.options.indices.reduce(0) { sum, idx in
            sum + (post.reactions[FeedPoll.reactionKey(for: idx)]?.count ?? 0)
        }
        let membersByID = Dictionary(
            (store.trip(tripID)?.members ?? []).map { ($0.id, $0.name) },
            uniquingKeysWith: { first, _ in first }
        )

        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label("Group Poll", systemImage: "chart.bar.doc.horizontal.fill")
                    .font(.app(.caption, .bold))
                    .foregroundStyle(Theme.accent)
                Spacer()
                Text("\(totalVotes) vote\(totalVotes == 1 ? "" : "s") · Tap to vote")
                    .font(.app(.caption2, .semibold))
                    .foregroundStyle(Theme.textSecondary)
            }

            ForEach(Array(poll.options.enumerated()), id: \.offset) { idx, option in
                let key = FeedPoll.reactionKey(for: idx)
                let voters = post.reactions[key] ?? []
                let myVote = voters.contains(store.currentUser.id)
                let fraction = totalVotes > 0 ? Double(voters.count) / Double(totalVotes) : 0
                let voterNames = voters.compactMap { id -> String? in
                    if id == store.currentUser.id { return String(localized: "You") }
                    return membersByID[id]
                }

                Button {
                    withAnimation(.snappy) {
                        store.toggleFeedPollVote(
                            optionIndex: idx,
                            optionCount: poll.options.count,
                            on: post.id,
                            in: tripID
                        )
                    }
                } label: {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 8) {
                            Image(systemName: myVote ? "checkmark.circle.fill" : "circle")
                                .foregroundStyle(myVote ? Theme.accent : .secondary)
                            Text(verbatim: option)
                                .font(Theme.Typography.rowTitle)
                                .foregroundStyle(Theme.ink)
                                .lineLimit(1)
                            Spacer(minLength: 4)
                            if totalVotes > 0 {
                                Text(verbatim: "\(Int((fraction * 100).rounded()))% (\(voters.count))")
                                    .font(.app(.caption, .bold))
                                    .foregroundStyle(myVote ? Theme.accent : Theme.textSecondary)
                                    .monospacedDigit()
                            }
                        }
                        MeterBar(
                            fraction: fraction,
                            colors: [myVote ? Theme.accent : Theme.textSecondary.opacity(0.45)],
                            track: Theme.surface,
                            height: 5
                        )
                        if !voterNames.isEmpty {
                            Text(verbatim: voterNames.joined(separator: ", "))
                                .font(.app(.caption2))
                                .foregroundStyle(Theme.textSecondary)
                                .lineLimit(1)
                        }
                    }
                    .padding(10)
                    .background(myVote ? Theme.accent.opacity(0.10) : Theme.fieldBackground, in: .rect(cornerRadius: 12))
                    .overlay {
                        RoundedRectangle(cornerRadius: 12)
                            .strokeBorder(myVote ? Theme.accent : .clear, lineWidth: 1)
                    }
                }
                .buttonStyle(.plain)
            }
        }
        .padding(12)
        .background(Theme.fieldBackground.opacity(0.45), in: .rect(cornerRadius: 16))
    }

    /// Rich Expense Snapshot Bento Card rendered when a post shares a trip expense.
    @ViewBuilder
    private func sharedExpenseCard(_ snapshot: FeedExpenseSnapshot) -> some View {
        let liveExpense = store.trip(tripID)?.expenses.first { $0.id == snapshot.expenseID }
        let cardContent = HStack(spacing: 12) {
            Image(systemName: "doc.text.fill")
                .font(.app(.title3, .bold))
                .foregroundStyle(Theme.accent)
                .frame(width: 40, height: 40)
                .background(Theme.accentPastel, in: .circle)

            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: snapshot.title)
                    .font(Theme.Typography.rowTitle)
                    .foregroundStyle(Theme.ink)
                    .lineLimit(1)
                Text("Paid by \(snapshot.payerName) · Split \(snapshot.participantCount) way\(snapshot.participantCount == 1 ? "" : "s")")
                    .font(Theme.Typography.metadata)
                    .foregroundStyle(Theme.textSecondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 6)

            VStack(alignment: .trailing, spacing: 2) {
                Text(verbatim: snapshot.amountText)
                    .font(.app(.subheadline, .bold))
                    .foregroundStyle(Theme.ink)
                    .monospacedDigit()
                if snapshot.itemCount > 0 {
                    Text("\(snapshot.itemCount) items")
                        .font(.app(.caption2, .semibold))
                        .foregroundStyle(Theme.accent)
                }
            }

            if liveExpense != nil {
                Image(systemName: "chevron.right")
                    .font(.app(.caption2, .bold))
                    .foregroundStyle(.secondary)
            }
        }
        .padding(12)
        .background(Theme.fieldBackground.opacity(0.65), in: .rect(cornerRadius: 14))
        .overlay {
            RoundedRectangle(cornerRadius: 14)
                .strokeBorder(Theme.separator.opacity(0.6), lineWidth: 0.5)
        }

        if let liveExpense {
            NavigationLink {
                ExpenseDetailView(tripID: tripID, expense: liveExpense)
                    .toolbar(.visible, for: .navigationBar)
            } label: {
                cardContent
            }
            .buttonStyle(.plain)
        } else {
            cardContent
        }
    }

    /// Inline editor for the author's own post: text plus a re-taggable location.
    private var postEditor: some View {
        VStack(alignment: .leading, spacing: 10) {
            TextField("Edit post", text: $editedPostText, axis: .vertical)
                .font(Theme.Typography.secondary)
                .lineLimit(1...6)
                .padding(.horizontal, 12).padding(.vertical, 8)
                .background(Theme.fieldBackground, in: .rect(cornerRadius: 12))

            HStack(spacing: 8) {
                Button {
                    showEditLocationPicker = true
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "mappin.and.ellipse").font(.app(.caption, .semibold))
                        Text(verbatim: editedLocation ?? String(localized: "Add location"))
                            .font(.app(.caption, .semibold))
                            .lineLimit(1)
                    }
                    .foregroundStyle(Theme.accent)
                    .padding(.horizontal, 10).padding(.vertical, 5)
                    .background(Theme.accent.opacity(0.12), in: .capsule)
                }
                .buttonStyle(.plain)
                if editedLocation != nil {
                    Button {
                        editedLocation = nil
                        editedExactLocation = nil
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(Theme.Typography.metadata)
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }
                Spacer()
                Button("Cancel") { isEditingPost = false }
                    .font(.app(.caption, .semibold))
                    .foregroundStyle(.secondary)
                    .buttonStyle(.plain)
                Button {
                    savePostEdit()
                } label: {
                    Text("Save").font(.app(.caption, .bold)).frame(minWidth: 40)
                }
                .buttonStyle(.borderedProminent)
                .tint(Theme.accent)
                .controlSize(.small)
                .disabled(
                    editedPostText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        && post.photoPaths.isEmpty
                )
            }
        }
        .sheet(isPresented: $showEditLocationPicker) {
            FeedLocationPicker(tripID: tripID, locationName: $editedLocation, location: $editedExactLocation)
        }
    }

    private func savePostEdit() {
        let trimmed = editedPostText.trimmingCharacters(in: .whitespacesAndNewlines)
        let currentParsed = parsedContent
        let newBody = FeedPost.composeBody(
            caption: trimmed,
            poll: currentParsed.poll,
            expense: currentParsed.expense
        )
        guard !newBody.isEmpty || !post.photoPaths.isEmpty else { return }
        if newBody != post.text || editedLocation != post.locationName || editedExactLocation != post.location {
            store.editFeedPost(
                post.id,
                in: tripID,
                text: newBody,
                locationName: editedLocation,
                location: editedExactLocation
            )
        }
        isEditingPost = false
    }

    /// Bento photo collage:
    /// - 1 photo: Full-width rounded card (210pt tall).
    /// - 2 photos: 2-column side-by-side Bento split (150pt tall).
    /// - 3 or 4 photos: 2×2 Bento photo grid.
    /// Tapping any photo opens the full-screen zoomable lightbox.
    @ViewBuilder
    private var photosBentoGrid: some View {
        let paths = post.photoPaths
        if paths.count == 1 {
            photoTile(index: 0, height: 210)
        } else if paths.count == 2 {
            HStack(spacing: 8) {
                photoTile(index: 0, height: 156)
                photoTile(index: 1, height: 156)
            }
        } else if paths.count == 3 {
            HStack(spacing: 8) {
                photoTile(index: 0, height: 196)
                VStack(spacing: 8) {
                    photoTile(index: 1, height: 94)
                    photoTile(index: 2, height: 94)
                }
            }
        } else {
            VStack(spacing: 8) {
                HStack(spacing: 8) {
                    photoTile(index: 0, height: 124)
                    photoTile(index: 1, height: 124)
                }
                HStack(spacing: 8) {
                    photoTile(index: 2, height: 124)
                    photoTile(index: 3, height: 124)
                }
            }
        }
    }

    private func photoTile(index: Int, height: CGFloat) -> some View {
        Button {
            onSelectPhoto(index)
        } label: {
            FeedPhotoView(path: post.photoPaths[index])
                .frame(height: height)
                .frame(maxWidth: .infinity)
                .clipShape(.rect(cornerRadius: 14))
                .contentShape(.rect(cornerRadius: 14))
        }
        .buttonStyle(.plain)
    }

    /// Decluttered reaction bar: only emojis with at least 1 reaction are shown by
    /// default, alongside a compact `+` emoji trigger. Long-pressing a reaction pill
    /// reveals which tripmates reacted.
    private var reactionBar: some View {
        let activeEmojis = Self.quickEmojis.filter { !(post.reactions[$0] ?? []).isEmpty }
        let visibleEmojis = showReactionPicker || activeEmojis.isEmpty ? Self.quickEmojis : activeEmojis
        return ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(visibleEmojis, id: \.self) { emoji in
                    reactionChip(emoji)
                }
                if !activeEmojis.isEmpty {
                    Button {
                        withAnimation(.snappy) { showReactionPicker.toggle() }
                    } label: {
                        Image(systemName: showReactionPicker ? "xmark" : "face.smiling")
                            .font(.app(.caption, .bold))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 7)
                            .background(Theme.fieldBackground, in: .capsule)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(showReactionPicker ? "Hide reaction picker" : "Add reaction")
                }
            }
        }
    }

    private func reactionChip(_ emoji: String) -> some View {
        let reactors = post.reactions[emoji] ?? []
        let mine = reactors.contains(store.currentUser.id)
        let membersByID = Dictionary(
            (store.trip(tripID)?.members ?? []).map { ($0.id, $0.name) },
            uniquingKeysWith: { first, _ in first }
        )
        let reactorNames = reactors.map { id -> String in
            if id == store.currentUser.id { return String(localized: "You") }
            return membersByID[id] ?? String(localized: "Tripmate")
        }

        return Button {
            store.toggleFeedReaction(emoji, on: post.id, in: tripID)
        } label: {
            HStack(spacing: 4) {
                Text(verbatim: emoji).font(Theme.Typography.secondary)
                if !reactors.isEmpty {
                    Text(verbatim: "\(reactors.count)")
                        .font(.app(.caption, .bold))
                        .foregroundStyle(mine ? Theme.accent : .secondary)
                }
            }
            .padding(.horizontal, 10).padding(.vertical, 6)
            .background(
                mine ? Theme.accent.opacity(0.18) : Theme.fieldBackground,
                in: .capsule
            )
            .overlay(
                Capsule().strokeBorder(mine ? Theme.accent : .clear, lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
        .contextMenu {
            if !reactorNames.isEmpty {
                Text(verbatim: "\(emoji) \(reactorNames.joined(separator: ", "))")
            }
            Button {
                store.toggleFeedReaction(emoji, on: post.id, in: tripID)
            } label: {
                Label(mine ? "Remove \(emoji)" : "React with \(emoji)", systemImage: mine ? "minus.circle" : "plus.circle")
            }
        }
    }

    private func commentRow(_ comment: ExpenseComment) -> some View {
        HStack(alignment: .top, spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(verbatim: comment.authorName.isEmpty ? "Member" : comment.authorName)
                        .font(.app(.caption, .semibold))
                    Text(comment.date.formatted(.relative(presentation: .named)))
                        .font(.app(.caption2)).foregroundStyle(.secondary)
                    if comment.editedAt != nil {
                        Text("(edited)")
                            .font(.app(.caption2)).foregroundStyle(.secondary)
                    }
                }
                if editingCommentID == comment.id {
                    HStack(spacing: 8) {
                        TextField("Edit comment", text: $editedCommentText, axis: .vertical)
                            .font(Theme.Typography.secondary)
                            .padding(.horizontal, 10).padding(.vertical, 6)
                            .background(Theme.fieldBackground, in: .rect(cornerRadius: 10))
                        Button {
                            saveCommentEdit(comment)
                        } label: {
                            Image(systemName: "checkmark.circle.fill")
                                .font(.app(.title3))
                                .foregroundStyle(Theme.accent)
                        }
                        .buttonStyle(.plain)
                        .disabled(editedCommentText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        Button {
                            editingCommentID = nil
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.app(.title3))
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                    }
                } else {
                    Text(verbatim: comment.text).font(Theme.Typography.secondary)
                }
            }
            Spacer(minLength: 0)
            if editingCommentID != comment.id {
                Menu {
                    if comment.authorID == store.currentUser.id {
                        Button {
                            editedCommentText = comment.text
                            editingCommentID = comment.id
                        } label: {
                            Label("Edit Comment", systemImage: "pencil")
                        }
                        Button(role: .destructive) {
                            store.deleteFeedComment(comment.id, from: post.id, in: tripID)
                        } label: {
                            Label("Delete Comment", systemImage: "trash")
                        }
                    } else {
                        Button {
                            reportTarget = ModerationTarget(
                                contentType: "comment", contentID: comment.id,
                                authorID: comment.authorID, label: "Comment"
                            )
                        } label: { Label("Report Comment", systemImage: "exclamationmark.bubble") }
                        Button(role: .destructive) { blockUserID = comment.authorID } label: {
                            Label("Block Account", systemImage: "person.crop.circle.badge.xmark")
                        }
                    }
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.app(.caption, .bold))
                        .foregroundStyle(.secondary)
                        .frame(width: 26, height: 26)
                        .contentShape(.rect)
                }
            }
        }
    }

    private func saveCommentEdit(_ comment: ExpenseComment) {
        let trimmed = editedCommentText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if trimmed != comment.text {
            store.editFeedComment(comment.id, text: trimmed, in: post.id, tripID: tripID)
        }
        editingCommentID = nil
        editedCommentText = ""
    }

    private var commentField: some View {
        HStack(spacing: 8) {
            TextField("Add a comment…", text: $newComment)
                .font(Theme.Typography.secondary)
                .padding(.horizontal, 12).padding(.vertical, 8)
                .background(Theme.fieldBackground, in: .capsule)
                .onSubmit(sendComment)
            Button(action: sendComment) {
                Image(systemName: "arrow.up.circle.fill")
                    .font(.app(.title2))
                    .foregroundStyle(Theme.accent)
            }
            .buttonStyle(.plain)
            .disabled(newComment.trimmingCharacters(in: .whitespaces).isEmpty)
        }
    }

    private func sendComment() {
        let trimmed = newComment.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        store.addFeedComment(trimmed, to: post.id, in: tripID)
        newComment = ""
    }
}

/// A feed photo loaded from its private-bucket storage path via a signed URL,
/// mirroring `TripCoverView` / `AvatarView`.
private struct FeedPhotoView: View {
    let path: String

    var body: some View {
        Theme.fieldBackground
            .overlay {
                CachedStorageImage(path: path) { phase in
                    switch phase {
                    case .success(let image):
                        image.resizable().scaledToFill()
                    case .loading:
                        ProgressView()
                    case .failure:
                        Image(systemName: "photo")
                            .font(.app(.title2))
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .clipped()
    }
}

/// Full-screen photo lightbox for feed posts and the shared trip photo album:
/// supports swipe navigation across photos, pinch-to-zoom, double-tap reset, and
/// saving/sharing the resolved image.
private struct FeedPhotoLightboxView: View {
    @Environment(\.dismiss) private var dismiss
    let presentation: FeedLightboxPresentation

    @State private var currentIndex: Int
    @State private var scale: CGFloat = 1
    @State private var savedNotice = false

    init(presentation: FeedLightboxPresentation) {
        self.presentation = presentation
        _currentIndex = State(initialValue: min(max(0, presentation.initialIndex), max(0, presentation.paths.count - 1)))
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            TabView(selection: $currentIndex) {
                ForEach(Array(presentation.paths.enumerated()), id: \.offset) { index, path in
                    CachedStorageImage(path: path) { phase in
                        switch phase {
                        case .success(let image):
                            image
                                .resizable()
                                .scaledToFit()
                                .scaleEffect(currentIndex == index ? scale : 1)
                                .gesture(
                                    MagnifyGesture()
                                        .onChanged { value in
                                            scale = min(max(1, value.magnification), 4)
                                        }
                                        .onEnded { _ in
                                            withAnimation(.spring) {
                                                if scale < 1.1 { scale = 1 }
                                            }
                                        }
                                )
                                .onTapGesture(count: 2) {
                                    withAnimation(.snappy) {
                                        scale = scale > 1 ? 1 : 2
                                    }
                                }
                        case .loading:
                            ProgressView().tint(.white)
                        case .failure:
                            Image(systemName: "photo")
                                .font(.app(.largeTitle))
                                .foregroundStyle(.white.opacity(0.6))
                        }
                    }
                    .tag(index)
                }
            }
            .tabViewStyle(.page(indexDisplayMode: presentation.paths.count > 1 ? .automatic : .never))
            .onChange(of: currentIndex) { _, _ in scale = 1 }

            VStack {
                HStack {
                    Button {
                        dismiss()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.app(.subheadline, .bold))
                            .foregroundStyle(.white)
                            .frame(width: 40, height: 40)
                            .background(.white.opacity(0.18), in: .circle)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Close photo viewer")

                    Spacer()

                    if presentation.paths.count > 1 {
                        Text("\(currentIndex + 1) of \(presentation.paths.count)")
                            .font(.app(.caption, .bold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .background(.white.opacity(0.18), in: .capsule)
                    }

                    Spacer()

                    Button {
                        Task { await saveCurrentPhotoToLibrary() }
                    } label: {
                        Label(savedNotice ? "Saved" : "Save", systemImage: savedNotice ? "checkmark" : "arrow.down.to.line")
                            .font(.app(.caption, .bold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 12)
                            .frame(minHeight: 38)
                            .background(.white.opacity(0.18), in: .capsule)
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 20)
                .padding(.top, 16)

                Spacer()

                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 8) {
                        Text(verbatim: presentation.authorName)
                            .font(.app(.subheadline, .bold))
                            .foregroundStyle(.white)
                        if let locationName = presentation.locationName, !locationName.isEmpty {
                            Text(verbatim: "· \(locationName)")
                                .font(.app(.caption, .semibold))
                                .foregroundStyle(.white.opacity(0.85))
                                .lineLimit(1)
                        }
                        Spacer()
                        Text(presentation.date.formatted(date: .abbreviated, time: .omitted))
                            .font(.app(.caption2))
                            .foregroundStyle(.white.opacity(0.7))
                    }
                    if !presentation.caption.isEmpty {
                        Text(verbatim: presentation.caption)
                            .font(.app(.footnote))
                            .foregroundStyle(.white.opacity(0.9))
                            .lineLimit(3)
                    }
                }
                .padding(16)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(.black.opacity(0.55), in: .rect(cornerRadius: 18))
                .padding(.horizontal, 16)
                .padding(.bottom, 24)
            }
        }
    }

    private func saveCurrentPhotoToLibrary() async {
        guard presentation.paths.indices.contains(currentIndex) else { return }
        let path = presentation.paths[currentIndex]
        if let image = await ImageCache.shared.image(for: path) {
            UIImageWriteToSavedPhotosAlbum(image, nil, nil, nil)
            withAnimation(.snappy) { savedNotice = true }
        }
    }
}
