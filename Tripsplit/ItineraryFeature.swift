import SwiftUI
import MapKit
import Combine
import PhotosUI

// MARK: - Models

/// What kind of place a planned stop is, driving its icon and tint in the timeline.
nonisolated enum ItineraryStopKind: String, Codable, CaseIterable, Identifiable {
    case location
    case activity
    case restaurant

    var id: Self { self }

    var icon: String {
        switch self {
        case .location: "mappin.and.ellipse"
        case .activity: "figure.hiking"
        case .restaurant: "fork.knife"
        }
    }

    var label: LocalizedStringKey {
        switch self {
        case .location: "Location"
        case .activity: "Thing to do"
        case .restaurant: "Restaurant"
        }
    }

    var tint: Color {
        switch self {
        case .location: Color(hex: 0x5B8DBE)
        case .activity: Color(hex: 0x5FA98C)
        case .restaurant: Color(hex: 0xC0895E)
        }
    }
}

/// How an itinerary coordinate was established. This is shown on the Map tab so a
/// traveler can distinguish an exact place they chose from a best-effort automatic
/// match and correct the latter when necessary.
nonisolated enum ItineraryLocationSource: String, Codable, Equatable {
    case userSelected
    case placeIdentifier
    case automatic
}

/// One planned entry in a day's timeline: a location to visit, a thing to do, or a
/// restaurant to eat at, optionally pinned to a time of day with an estimated cost
/// in the trip's currency.
nonisolated struct ItineraryStop: Identifiable, Codable, Equatable {
    var id = UUID()
    var name: String
    var kind: ItineraryStopKind = .activity
    /// Optional time-of-day slot; only the hour/minute components are meaningful.
    var time: Date? = nil
    var notes: String = ""
    var cost: Double = 0
    /// Optional MapKit coordinate. Stops saved before Phase 2 intentionally decode
    /// these as nil and remain fully usable in the planner.
    var latitude: Double? = nil
    var longitude: Double? = nil
    var address: String? = nil
    /// Neighborhood/city/country context supplied by the planner. Keeping this beside
    /// the name makes automatic lookup far less ambiguous than the trip destination alone.
    var area: String? = nil
    /// Stable Apple Maps Place ID, when MapKit supplies one. Coordinates remain stored
    /// for instant/offline display; the identifier lets the app refresh exact details.
    var placeIdentifier: String? = nil
    var resolvedName: String? = nil
    var resolutionConfidence: Double? = nil
    var locationSource: ItineraryLocationSource? = nil
    var resolutionVersion: Int? = nil
    /// The AI planner's researched venue name, address, and map listing names. They are
    /// MapKit search hints only and never become coordinates by themselves.
    var aiCanonicalName: String? = nil
    var aiAreaHint: String? = nil
    var aiAddressHint: String? = nil
    var aiAliases: [String] = []
    var aiHintConfidence: Double? = nil
    /// True when the coordinate came from the traveler tapping a real place (the stop
    /// editor's autocomplete, or "add to itinerary" on the map) rather than from the
    /// Map tab resolving the stop's name. Map keeps its hands off those pins: they are
    /// deliberate, even when they sit far outside the trip's destination.
    var isUserPlaced: Bool = false
    var communitySource: CommunityStopSource? = nil
    /// The trip creator's "why this spot" note, shown to every member. Only the
    /// creator can write it (enforced in the UI; the trip blob itself is member-writable).
    var creatorNote: String = ""
    /// Tripmates' feedback on this stop. Lives on the stop so removing the stop
    /// removes its thread too.
    var comments: [ExpenseComment] = []

    init(
        id: UUID = UUID(),
        name: String,
        kind: ItineraryStopKind = .activity,
        time: Date? = nil,
        notes: String = "",
        cost: Double = 0,
        latitude: Double? = nil,
        longitude: Double? = nil,
        address: String? = nil,
        area: String? = nil,
        placeIdentifier: String? = nil,
        resolvedName: String? = nil,
        resolutionConfidence: Double? = nil,
        locationSource: ItineraryLocationSource? = nil,
        resolutionVersion: Int? = nil,
        aiCanonicalName: String? = nil,
        aiAreaHint: String? = nil,
        aiAddressHint: String? = nil,
        aiAliases: [String] = [],
        aiHintConfidence: Double? = nil,
        isUserPlaced: Bool = false,
        communitySource: CommunityStopSource? = nil,
        creatorNote: String = "",
        comments: [ExpenseComment] = []
    ) {
        self.id = id
        self.name = name
        self.kind = kind
        self.time = time
        self.notes = notes
        self.cost = cost
        self.latitude = latitude
        self.longitude = longitude
        self.address = address
        self.area = area
        self.placeIdentifier = placeIdentifier
        self.resolvedName = resolvedName
        self.resolutionConfidence = resolutionConfidence
        self.locationSource = locationSource
        self.resolutionVersion = resolutionVersion
        self.aiCanonicalName = aiCanonicalName
        self.aiAreaHint = aiAreaHint
        self.aiAddressHint = aiAddressHint
        self.aiAliases = aiAliases
        self.aiHintConfidence = aiHintConfidence
        self.isUserPlaced = isUserPlaced
        self.communitySource = communitySource
        self.creatorNote = creatorNote
        self.comments = comments
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, kind, time, notes, cost, latitude, longitude, address, area
        case placeIdentifier, resolvedName, resolutionConfidence, locationSource, resolutionVersion
        case aiCanonicalName, aiAreaHint, aiAddressHint, aiAliases, aiHintConfidence
        case isUserPlaced, communitySource, creatorNote, comments
    }

    // Every field decodes with a default so trips stored before a field existed keep loading.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? ""
        kind = try c.decodeIfPresent(ItineraryStopKind.self, forKey: .kind) ?? .activity
        time = try c.decodeIfPresent(Date.self, forKey: .time)
        notes = try c.decodeIfPresent(String.self, forKey: .notes) ?? ""
        cost = try c.decodeIfPresent(Double.self, forKey: .cost) ?? 0
        latitude = try c.decodeIfPresent(Double.self, forKey: .latitude)
        longitude = try c.decodeIfPresent(Double.self, forKey: .longitude)
        address = try c.decodeIfPresent(String.self, forKey: .address)
        area = try c.decodeIfPresent(String.self, forKey: .area)
        placeIdentifier = try c.decodeIfPresent(String.self, forKey: .placeIdentifier)
        resolvedName = try c.decodeIfPresent(String.self, forKey: .resolvedName)
        resolutionConfidence = try c.decodeIfPresent(Double.self, forKey: .resolutionConfidence)
        locationSource = try c.decodeIfPresent(ItineraryLocationSource.self, forKey: .locationSource)
        resolutionVersion = try c.decodeIfPresent(Int.self, forKey: .resolutionVersion)
        aiCanonicalName = try c.decodeIfPresent(String.self, forKey: .aiCanonicalName)
        aiAreaHint = try c.decodeIfPresent(String.self, forKey: .aiAreaHint)
        aiAddressHint = try c.decodeIfPresent(String.self, forKey: .aiAddressHint)
        aiAliases = try c.decodeIfPresent([String].self, forKey: .aiAliases) ?? []
        aiHintConfidence = try c.decodeIfPresent(Double.self, forKey: .aiHintConfidence)
        isUserPlaced = try c.decodeIfPresent(Bool.self, forKey: .isUserPlaced) ?? false
        communitySource = try c.decodeIfPresent(CommunityStopSource.self, forKey: .communitySource)
        creatorNote = try c.decodeIfPresent(String.self, forKey: .creatorNote) ?? ""
        comments = try c.decodeIfPresent([ExpenseComment].self, forKey: .comments) ?? []
    }

    var coordinate: CLLocationCoordinate2D? {
        guard let latitude, let longitude, latitude.isFinite, longitude.isFinite else { return nil }
        let coordinate = CLLocationCoordinate2D(latitude: latitude, longitude: longitude)
        return CLLocationCoordinate2DIsValid(coordinate) ? coordinate : nil
    }

    /// Minutes past midnight for timeline ordering; compares only the time-of-day
    /// components so stops picked on different calendar days still sort sensibly.
    var minutesOfDay: Int? {
        guard let time else { return nil }
        let c = Calendar.current.dateComponents([.hour, .minute], from: time)
        return (c.hour ?? 0) * 60 + (c.minute ?? 0)
    }
}

/// One day of the plan, holding that day's timeline of stops.
nonisolated struct ItineraryDay: Identifiable, Codable, Equatable {
    var id = UUID()
    var stops: [ItineraryStop] = []

    init(id: UUID = UUID(), stops: [ItineraryStop] = []) {
        self.id = id
        self.stops = stops
    }

    private enum CodingKeys: String, CodingKey { case id, stops }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        stops = try c.decodeIfPresent([ItineraryStop].self, forKey: .stops) ?? []
    }

    /// Timed stops first (by time of day), then untimed stops in insertion order.
    var sortedStops: [ItineraryStop] {
        let timed = stops.filter { $0.time != nil }
            .sorted { ($0.minutesOfDay ?? 0) < ($1.minutesOfDay ?? 0) }
        return timed + stops.filter { $0.time == nil }
    }
}

/// One AI-suggested stop, kept separate from `ItineraryStop` because it isn't part of
/// the plan yet: the time is the model's "HH:mm" string and nothing has an anchor in
/// the user's timeline until the suggestion is applied.
nonisolated struct ItinerarySuggestionStop: Identifiable, Codable, Equatable {
    var id = UUID()
    var kind: ItineraryStopKind = .activity
    var name: String = ""
    var area: String? = nil
    /// The planner's researched street address and map listing names. They are
    /// MapKit search evidence for placing the pin, never coordinates themselves.
    var address: String? = nil
    var mapNames: [String] = []
    /// 24-hour "HH:mm" as returned by the model; nil when untimed.
    var time: String? = nil
    var notes: String = ""
    var cost: Double = 0

    private enum CodingKeys: String, CodingKey { case id, kind, name, area, address, mapNames, time, notes, cost }

    init(id: UUID = UUID(), kind: ItineraryStopKind = .activity, name: String = "", area: String? = nil, address: String? = nil, mapNames: [String] = [], time: String? = nil, notes: String = "", cost: Double = 0) {
        self.id = id
        self.kind = kind
        self.name = name
        self.area = area
        self.address = address
        self.mapNames = mapNames
        self.time = time
        self.notes = notes
        self.cost = cost
    }

    // Tolerant decoding on purpose: this decodes both the Edge Function's wire JSON
    // (no ids, plain kind strings) and the copy persisted in the trip blob.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        let kindRaw = try c.decodeIfPresent(String.self, forKey: .kind) ?? ""
        kind = ItineraryStopKind(rawValue: kindRaw) ?? .activity
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? ""
        area = try c.decodeIfPresent(String.self, forKey: .area)
        address = try c.decodeIfPresent(String.self, forKey: .address)
        mapNames = try c.decodeIfPresent([String].self, forKey: .mapNames) ?? []
        time = try c.decodeIfPresent(String.self, forKey: .time)
        notes = try c.decodeIfPresent(String.self, forKey: .notes) ?? ""
        cost = try c.decodeIfPresent(Double.self, forKey: .cost) ?? 0
    }

    /// The plan stop this suggestion becomes, carrying the planner's research as
    /// MapKit search hints so `ItineraryPinPlacer` can pin it right away.
    func plannedStop(time: Date?) -> ItineraryStop {
        let trimmedAddress = address?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return ItineraryStop(
            name: name,
            kind: kind,
            time: time,
            notes: notes,
            cost: SplitEngine.roundToTwo(cost),
            area: area,
            aiCanonicalName: name,
            aiAddressHint: trimmedAddress.isEmpty ? nil : trimmedAddress,
            aiAliases: mapNames
        )
    }
}

/// One AI-suggested day: a short theme title plus its proposed timeline.
nonisolated struct ItinerarySuggestionDay: Identifiable, Codable, Equatable {
    var id = UUID()
    var title: String = ""
    var stops: [ItinerarySuggestionStop] = []

    private enum CodingKeys: String, CodingKey { case id, title, stops }

    init(id: UUID = UUID(), title: String = "", stops: [ItinerarySuggestionStop] = []) {
        self.id = id
        self.title = title
        self.stops = stops
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        title = try c.decodeIfPresent(String.self, forKey: .title) ?? ""
        stops = try c.decodeIfPresent([ItinerarySuggestionStop].self, forKey: .stops) ?? []
    }
}

/// A full AI-drafted day-by-day plan. Persisted inside the itinerary (and therefore the
/// trip blob) so an unused suggestion survives app restarts and syncs across devices —
/// the user can come back and apply it later.
nonisolated struct ItinerarySuggestion: Codable, Equatable {
    var generatedAt = Date()
    var days: [ItinerarySuggestionDay] = []

    private enum CodingKeys: String, CodingKey { case generatedAt, days }

    init(generatedAt: Date = Date(), days: [ItinerarySuggestionDay] = []) {
        self.generatedAt = generatedAt
        self.days = days
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        generatedAt = try c.decodeIfPresent(Date.self, forKey: .generatedAt) ?? Date()
        days = try c.decodeIfPresent([ItinerarySuggestionDay].self, forKey: .days) ?? []
    }

    var stopCount: Int { days.reduce(0) { $0 + $1.stops.count } }
}

/// A user-built day-by-day plan attached to a trip: a total budget divided evenly
/// across the days, each day holding a timeline of locations, activities, and
/// restaurants. Lives inside the trip's JSON blob so it syncs (and is shared with
/// invited members) exactly like expenses do.
nonisolated struct Itinerary: Codable, Equatable {
    /// Planning budget for the whole itinerary, in the trip's currency.
    var totalBudget: Double = 0
    var days: [ItineraryDay] = []
    /// The latest AI-drafted plan, if the user asked for one and hasn't applied or
    /// discarded it yet.
    var suggestion: ItinerarySuggestion? = nil

    init(totalBudget: Double = 0, days: [ItineraryDay] = [], suggestion: ItinerarySuggestion? = nil) {
        self.totalBudget = totalBudget
        self.days = days
        self.suggestion = suggestion
    }

    private enum CodingKeys: String, CodingKey { case totalBudget, days, suggestion }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        totalBudget = try c.decodeIfPresent(Double.self, forKey: .totalBudget) ?? 0
        days = try c.decodeIfPresent([ItineraryDay].self, forKey: .days) ?? []
        suggestion = try c.decodeIfPresent(ItinerarySuggestion.self, forKey: .suggestion)
    }

    /// Each day's slice of the total budget. Uses the same exact-cent
    /// largest-remainder split as expense shares, so the slices always sum
    /// back to the total.
    var dailyBudgets: [Double] { SplitEngine.equalShares(total: totalBudget, count: days.count) }

    func budget(forDay index: Int) -> Double {
        let shares = dailyBudgets
        guard shares.indices.contains(index) else { return 0 }
        return shares[index]
    }

    /// Sum of the estimated stop costs for one day.
    func plannedCost(forDay index: Int) -> Double {
        guard days.indices.contains(index) else { return 0 }
        return SplitEngine.roundToTwo(days[index].stops.reduce(0) { $0 + $1.cost })
    }

    /// Sum of every stop's estimated cost across the whole plan.
    var plannedCost: Double {
        SplitEngine.roundToTwo(days.reduce(0) { total, day in
            total + day.stops.reduce(0) { $0 + $1.cost }
        })
    }
}

// MARK: - Store helpers

extension TripStore {
    /// Trips carrying a user-built itinerary, surfaced in the Explore tab.
    var itineraryTrips: [Trip] { myTrips.filter { $0.itinerary != nil } }

    /// Replaces a trip's itinerary and syncs the trip like any other edit.
    func updateItinerary(_ itinerary: Itinerary, in tripID: Trip.ID) {
        guard var trip = trip(tripID) else { return }
        trip.itinerary = itinerary
        updateTrip(trip)
    }

    /// Applies `change` to the stop with `stopID`, wherever it sits in the plan.
    private func updateStop(_ stopID: ItineraryStop.ID, in tripID: Trip.ID, _ change: (inout ItineraryStop) -> Void) {
        guard var itinerary = trip(tripID)?.itinerary else { return }
        for day in itinerary.days.indices {
            if let index = itinerary.days[day].stops.firstIndex(where: { $0.id == stopID }) {
                change(&itinerary.days[day].stops[index])
                updateItinerary(itinerary, in: tripID)
                return
            }
        }
    }

    /// Sets a stop's "why this spot" note. Creator-only.
    func setCreatorNote(_ note: String, forStop stopID: ItineraryStop.ID, in tripID: Trip.ID) {
        guard let trip = trip(tripID), isCreator(of: trip) else { return }
        updateStop(stopID, in: tripID) { $0.creatorNote = note }
    }

    func addStopComment(_ text: String, toStop stopID: ItineraryStop.ID, in tripID: Trip.ID) {
        let comment = ExpenseComment(authorID: currentUser.id, authorName: currentUser.name, text: text)
        updateStop(stopID, in: tripID) { $0.comments.append(comment) }
    }

    /// Mirrors expense comments: the author or the trip creator may delete.
    func deleteStopComment(_ commentID: ExpenseComment.ID, fromStop stopID: ItineraryStop.ID, in tripID: Trip.ID) {
        guard let trip = trip(tripID) else { return }
        let canDeleteAny = isCreator(of: trip)
        let me = currentUser.id
        updateStop(stopID, in: tripID) { stop in
            stop.comments.removeAll { $0.id == commentID && (canDeleteAny || $0.authorID == me) }
        }
    }

    /// Detaches the day-by-day plan from a trip; the trip and its expenses are kept.
    func removeItinerary(from tripID: Trip.ID) {
        guard var trip = trip(tripID) else { return }
        trip.itinerary = nil
        updateTrip(trip)
    }
}

// MARK: - AI suggestions (Claude, then Gemini, via Edge Function)

/// Client for the `suggest-itinerary` Supabase Edge Function. The provider keys live
/// server-side only (hard rule: no API keys in the app bundle); the app sends the
/// trip context plus the signed-in user's JWT and gets back a structured plan. The
/// function asks Claude first and falls back to Gemini, which is invisible here — the
/// response shape is identical either way.
enum ItineraryAI {
    /// Dedicated session for plan generation: same hardening as
    /// `BackendSecurity.secureSession` (ephemeral, no cookies/cache, auth-preserving
    /// redirects) but with timeouts sized for a model that researches the web before
    /// answering — the shared session's shorter ordinary-request limits time out long
    /// drafts. The Edge Function budgets its own providers to answer inside this window.
    nonisolated static let session = BackendSecurity.makeSecureSession(
        requestTimeout: 80,
        resourceTimeout: 80
    )

    static func suggest(trip: Trip, itinerary: Itinerary, accessToken: String) async throws -> ItinerarySuggestion {
        guard let url = URL(string: "\(SupabaseConfig.url)/functions/v1/suggest-itinerary") else {
            throw AuthError(message: "AI suggestions are not configured.")
        }

        var payload: [String: Any] = [
            "location": trip.location?.isEmpty == false ? trip.location! : trip.name,
            "days": max(itinerary.days.count, 1),
            "currency": trip.currencyCode,
            "totalBudget": itinerary.totalBudget,
        ]
        if let start = trip.startDate {
            payload["startDate"] = start.formatted(.iso8601.year().month().day())
        }
        let existing = existingPlanSummary(itinerary)
        if !existing.isEmpty {
            payload["existingPlan"] = existing
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(SupabaseConfig.anonKey, forHTTPHeaderField: "apikey")
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        request.httpBody = try JSONSerialization.data(withJSONObject: payload)

        let (data, response) = try await Self.session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw AuthError(message: "The suggestion service didn't respond.")
        }
        switch http.statusCode {
        case 200:
            var suggestion = try JSONDecoder().decode(ItinerarySuggestion.self, from: data)
            suggestion.generatedAt = Date()
            guard !suggestion.days.isEmpty else {
                throw AuthError(message: "The AI couldn't draft a plan. Try again.")
            }
            return suggestion
        case 401, 403:
            throw AuthError(message: "Sign in to get AI suggestions.")
        case 429:
            throw ItineraryAIError.rateLimited(
                retryAfterSeconds: AIRateLimitResponse.retryDelay(data: data, response: http)
            )
        default:
            let detail = ReceiptStorage.messageField(from: String(data: data, encoding: .utf8) ?? "")
            throw AuthError(message: detail ?? "Suggestion service error (HTTP \(http.statusCode)).")
        }
    }

    /// Compact text summary of what's already planned, so the model schedules around
    /// it instead of repeating it.
    private static func existingPlanSummary(_ itinerary: Itinerary) -> String {
        var lines: [String] = []
        for (index, day) in itinerary.days.enumerated() where !day.stops.isEmpty {
            let stops = day.stops.map { "\($0.name) (\($0.kind.rawValue))" }.joined(separator: ", ")
            lines.append("Day \(index + 1): \(stops)")
        }
        return String(lines.joined(separator: "\n").prefix(4_000))
    }
}

enum ItineraryAIError: Error {
    case rateLimited(retryAfterSeconds: Int?)
}

// MARK: - Explore section

/// The "Your itineraries" block on the Explore tab: a create call-to-action plus a
/// horizontal rail of the user's planned itineraries.
struct ItineraryPlannerSection: View {
    @Environment(TripStore.self) private var store
    let onCreate: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline) {
                Text("Your itineraries")
                    .font(.app(.title2, .bold))
                Spacer()
                if !store.itineraryTrips.isEmpty {
                    Button(action: onCreate) {
                        Label("New", systemImage: "plus")
                            .font(Theme.Typography.rowTitle)
                            .foregroundStyle(Theme.onAccent)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 8)
                    }
                    .buttonStyle(.plain)
                    .actionFill(tint: Theme.accent)
                }
            }

            if store.itineraryTrips.isEmpty {
                Button(action: onCreate) {
                    HStack(spacing: 14) {
                        Image(systemName: "map.fill")
                            .font(.app(.title2))
                            .foregroundStyle(Theme.accent)
                            .frame(width: 52, height: 52)
                            .background(Theme.accentPastel, in: .rect(cornerRadius: 16))
                        VStack(alignment: .leading, spacing: 3) {
                            Text("Build your own itinerary")
                                .font(Theme.Typography.rowTitle)
                                .foregroundStyle(.primary)
                            Text("Places, days, and a shared budget.")
                                .font(Theme.Typography.metadata)
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.leading)
                        }
                        Spacer(minLength: 0)
                        Image(systemName: "chevron.right")
                            .font(.app(.footnote, .semibold))
                            .foregroundStyle(.tertiary)
                    }
                    .padding(14)
                    .readableSurface(cornerRadius: Theme.cardRadius)
                }
                .buttonStyle(.plain)
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(spacing: 14) {
                        ForEach(store.itineraryTrips) { trip in
                            NavigationLink(value: trip.id) {
                                ItineraryTripCard(trip: trip)
                            }
                            .buttonStyle(.plain)
                            .contextMenu {
                                Button(role: .destructive) {
                                    store.removeItinerary(from: trip.id)
                                } label: {
                                    Label("Remove Itinerary", systemImage: "trash")
                                }
                            }
                        }
                    }
                    .scrollTargetLayout()
                    .padding(.horizontal)
                }
                .scrollTargetBehavior(.viewAligned)
                .padding(.horizontal, -16)
            }
        }
        .padding(16)
        .readableSurface(cornerRadius: 24)
    }
}

/// Rail card for one planned itinerary: cover (or gradient), name, location, and the
/// day count / daily budget summary.
struct ItineraryTripCard: View {
    let trip: Trip

    private var dayCount: Int { trip.itinerary?.days.count ?? 0 }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ZStack(alignment: .topTrailing) {
                TripCoverView(trip: trip)
                    .frame(height: 150)
                    .clipShape(.rect(cornerRadius: 16))
                Text("\(dayCount) day\(dayCount == 1 ? "" : "s")")
                    .font(.app(.caption2, .bold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(.black.opacity(0.45), in: .capsule)
                    .padding(8)
            }
            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: trip.name)
                    .font(Theme.Typography.rowTitle)
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                if let location = trip.location, !location.isEmpty {
                    Text(verbatim: location)
                        .font(Theme.Typography.metadata)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                if let itinerary = trip.itinerary, itinerary.totalBudget > 0 {
                    Text(verbatim: "\(money(itinerary.totalBudget, trip.currencyCode)) · \(money(itinerary.budget(forDay: 0), trip.currencyCode))/day")
                        .font(.app(.caption, .medium))
                        .foregroundStyle(Theme.accent)
                        .lineLimit(1)
                }
            }
            .padding(.horizontal, 4)
        }
        .padding(8)
        .frame(width: 260)
        .background {
            RoundedRectangle(cornerRadius: 22, style: .continuous)
                .fill(Theme.surface.opacity(0.82))
        }
        .cardOnlyGlass(cornerRadius: 22)
        .overlay {
            RoundedRectangle(cornerRadius: 22, style: .continuous)
                .strokeBorder(Theme.separator.opacity(0.9), lineWidth: 1)
        }
    }
}

/// Trips whose planner should kick off an AI draft as soon as it first opens —
/// set by `CreateItineraryView` when the user opts in during the build flow, and
/// consumed once by `ItineraryDetailView.onAppear`. Session-scoped on purpose:
/// if the app quits before the planner opens, the user can still tap the AI card.
@MainActor
enum ItineraryAutoPlan {
    static var pending: Set<Trip.ID> = []
}

// MARK: - Create itinerary

/// Sheet that builds a new itinerary from scratch: name, destination, total budget,
/// number of days (the budget divides evenly across them), and tripmates. Creates a
/// regular trip under the hood so syncing, expenses, and email invites all work.
struct CreateItineraryView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(TripStore.self) private var store
    /// Called with the new trip's id after a successful create, before dismissing.
    var onCreated: (Trip.ID) -> Void = { _ in }

    /// Seeds the name and location fields. Explore passes the user's unmatched search
    /// query here, so "no guide for Berlin yet" can turn straight into a Berlin trip
    /// rather than dead-ending in an empty result list.
    init(prefill: String? = nil, onCreated: @escaping (Trip.ID) -> Void = { _ in }) {
        let seed = prefill?.trimmingCharacters(in: .whitespaces) ?? ""
        _name = State(initialValue: seed)
        _location = State(initialValue: seed)
        self.onCreated = onCreated
    }

    @State private var name = ""
    @State private var location = ""
    @State private var currency = "USD"
    @State private var budgetText = ""
    @State private var dayCount = 3
    @State private var hasStartDate = false
    @State private var startDate = Date()
    @State private var memberName = ""
    @State private var members: [Person] = []
    /// Whether the AI planner should draft a day-by-day plan right after creation.
    @State private var wantsAIPlan = false

    private var budget: Double { Double(budgetText) ?? 0 }

    private var canCreate: Bool {
        !name.trimmingCharacters(in: .whitespaces).isEmpty
    }

    var body: some View {
        NavigationStack {
            ZStack {
                AppBackground()

                ScrollView {
                    VStack(spacing: Theme.Space.section) {
                        header
                        whereCard
                        communityStarterLink
                        budgetCard
                        daysCard
                        aiPlanCard
                        friendsCard
                    }
                    .padding()
                    .padding(.bottom, 12)
                }
            }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
            .safeAreaInset(edge: .bottom) { createButton }
        }
    }

    private var communityStarterLink: some View {
        NavigationLink {
            CommunityGuideBrowser(title: "Community guides", search: location.split(separator: ",").first.map(String.init) ?? "") { guide in
                NavigationLink {
                    let bookmark = CommunityTripGuide.bookmarkID(guide.id)
                    DestinationDetailView(
                        destination: guide.destination,
                        isSaved: store.userProfile.savedDestinationIDs.contains(bookmark),
                        onToggleSave: { store.toggleSavedGuide(bookmark) },
                        onUseAsPlan: { plan in
                            guard store.trip(plan.id) == nil else { return }
                            let trip = plan.trip(creator: store.currentUser)
                            store.addTrip(trip)
                            onCreated(trip.id)
                            dismiss()
                        }
                    )
                } label: {
                    CommunityGuideRow(guide: guide)
                }
            }
        } label: {
            Label("Browse community guides", systemImage: "person.2")
        }
        .buttonStyle(AppActionStyle(primary: false))
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Build an itinerary")
                .font(Theme.Typography.pageTitle)
            Text("Places, activities, and meals.")
                .font(Theme.Typography.secondary)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var whereCard: some View {
        TripCard(title: "Where to?", icon: "mappin.and.ellipse") {
            HStack(spacing: 10) {
                Image(systemName: "map.fill").foregroundStyle(.secondary)
                TextField("Itinerary name (e.g. Tokyo Highlights)", text: $name)
                    .font(.app(.body, .semibold))
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .background(Theme.fieldBackground, in: .rect(cornerRadius: 12))

            LocationField(text: $location)

            HStack {
                Text("Currency").font(Theme.Typography.secondary).foregroundStyle(.secondary)
                Spacer()
                Menu {
                    Picker("Currency", selection: $currency) {
                        ForEach(supportedCurrencies, id: \.self) { Text($0).tag($0) }
                    }
                } label: {
                    HStack(spacing: 4) {
                        Text(currency).font(Theme.Typography.rowTitle)
                        Image(systemName: "chevron.down").font(.app(.caption2, .bold))
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(.secondary.opacity(0.12), in: .capsule)
                }
            }
        }
    }

    private var budgetCard: some View {
        TripCard(title: "Total budget", icon: "wallet.bifold.fill") {
            HStack(spacing: 2) {
                Text(verbatim: currencySymbol(currency)).foregroundStyle(.secondary)
                TextField("0.00", text: $budgetText)
                    .keyboardType(.decimalPad)
            }
            .font(Theme.Typography.amount)
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .background(Theme.fieldBackground, in: .rect(cornerRadius: 12))
        }
    }

    private var daysCard: some View {
        TripCard(title: "How many days?", icon: "calendar") {
            Stepper(value: $dayCount, in: 1...30) {
                Text("\(dayCount) day\(dayCount == 1 ? "" : "s")")
                    .font(Theme.Typography.rowTitle)
            }
            if budget > 0 {
                HStack(spacing: 6) {
                    Image(systemName: "chart.pie.fill")
                        .font(Theme.Typography.metadata)
                        .foregroundStyle(Theme.accent)
                    Text("About \(money(budget / Double(dayCount), currency)) per day")
                        .font(.app(.footnote, .medium))
                        .foregroundStyle(.secondary)
                }
            }
            Toggle("Add a start date", isOn: $hasStartDate.animation(.snappy))
                .font(.app(.subheadline, .medium))
                .tint(Theme.accent)
            if hasStartDate {
                DatePicker("Starts", selection: $startDate, displayedComponents: .date)
                    .font(Theme.Typography.secondary)
            }
        }
    }

    /// Asks — right after the day count is set — whether the AI planner should put
    /// together a day-to-day plan. Opting in queues an automatic draft that starts
    /// the moment the new itinerary's planner opens.
    private var aiPlanCard: some View {
        TripCard(title: "AI trip planner", icon: "sparkles") {
            ContextHelp(title: "About AI plans", detail: "Drafts places, activities, and meals for each day. Review the plan before adding it; you can edit or discard it.")
            Toggle("Draft my days with AI", isOn: $wantsAIPlan)
                .font(.app(.subheadline, .medium))
                .tint(Theme.accent)
        }
    }

    private var friendsCard: some View {
        TripCard(title: "Who's coming?", icon: "person.2.fill") {
            Text("Add names now. Invite by email after creating the itinerary.")
                .font(.app(.footnote))
                .foregroundStyle(.secondary)

            FlowLayout(spacing: 8) {
                friendChip(person: store.currentUser,
                           label: store.currentUser.name.isEmpty
                               ? Text("You")
                               : Text("\(store.currentUser.name) (You)"),
                           removable: false)
                ForEach(members) { member in
                    friendChip(person: member, label: Text(verbatim: member.name), removable: true)
                }
            }

            HStack(spacing: 10) {
                TextField("Add friend's name", text: $memberName)
                    .submitLabel(.done)
                    .onSubmit { addMember() }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .background(Theme.fieldBackground, in: .rect(cornerRadius: 12))
                Button { addMember() } label: {
                    Image(systemName: "plus")
                        .font(.app(.subheadline, .bold))
                        .foregroundStyle(Theme.onAccent)
                        .frame(width: 40, height: 40)
                }
                .buttonStyle(.plain)
                .actionFill(tint: Theme.accent, in: .circle)
                .disabled(memberName.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
    }

    private func friendChip(person: Person, label: Text, removable: Bool) -> some View {
        HStack(spacing: 6) {
            AvatarView(person: person, imageData: person.id == store.currentUser.id ? store.profileImageData : nil, size: 24)
            label
                .font(.app(.footnote, .medium))
                .lineLimit(1)
            if removable {
                Button {
                    members.removeAll { $0.id == person.id }
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.app(.footnote))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.leading, 5)
        .padding(.trailing, removable ? 8 : 11)
        .padding(.vertical, 5)
        .background(person.color.opacity(0.12), in: .capsule)
    }

    private var createButton: some View {
        Button {
            create()
        } label: {
            Label("Create itinerary", systemImage: "arrow.right")
                .labelStyle(.titleAndIcon)
                .font(Theme.Typography.sectionTitle)
                .foregroundStyle(Theme.onAccent)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 15)
        }
        .buttonStyle(.plain)
        .actionFill(tint: Theme.accent)
        .disabled(!canCreate)
        .opacity(canCreate ? 1 : 0.5)
        .padding(.horizontal)
        .padding(.top, 6)
        .padding(.bottom, 10)
    }

    private func addMember() {
        let trimmed = memberName.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return }
        let color = Color(hex: memberPalette[members.count % memberPalette.count])
        members.append(Person(name: trimmed, color: color))
        memberName = ""
    }

    private func create() {
        let me = store.currentUser
        let trimmedLocation = location.trimmingCharacters(in: .whitespaces)
        let itinerary = Itinerary(
            totalBudget: SplitEngine.roundToTwo(budget),
            days: (0..<dayCount).map { _ in ItineraryDay() }
        )
        let endDate = Calendar.current.date(byAdding: .day, value: dayCount - 1, to: startDate)
        let trip = Trip(
            name: name.trimmingCharacters(in: .whitespaces),
            currencyCode: currency,
            creatorID: me.id,
            members: [me] + members,
            budgets: [me.id: SplitEngine.roundToTwo(budget)],
            location: trimmedLocation.isEmpty ? nil : trimmedLocation,
            startDate: hasStartDate ? startDate : nil,
            endDate: hasStartDate ? endDate : nil,
            itinerary: itinerary
        )
        store.addTrip(trip)
        if wantsAIPlan { ItineraryAutoPlan.pending.insert(trip.id) }
        onCreated(trip.id)
        dismiss()
    }
}

// MARK: - Itinerary detail

/// Day-by-day planner for one itinerary: budget summary, a day selector, the selected
/// day's timeline of stops, and the tripmates card with email/link invites.
struct ItineraryDetailView: View {
    @Environment(TripStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @Environment(AuthStore.self) private var auth
    @Environment(CommunityTripsModel.self) private var communityTrips
    let tripID: Trip.ID
    /// Hidden when the planner is opened from inside the trip detail screen, where a
    /// "Trip Details" shortcut would just nest another copy of that screen.
    var showsTripLink = true

    @State private var selectedDayIndex = 0
    @State private var isAddingStop = false
    @State private var communityDayID: ItineraryDay.ID?
    @State private var showGuideStopSelection = false
    @State private var selectedGuideDraft: CommunityDraftRecord?
    @State private var tripGuideDraft: CommunityDraftRecord?
    /// The stop whose details sheet (note, comments, edit) is open.
    @State private var viewingStop: ItineraryStop?
    @State private var expenseStop: ItineraryStop?
    @State private var isEditingBudget = false
    @State private var budgetText = ""
    @State private var dayPendingDeletion: Int?
    /// The most recently swiped-away stop, kept briefly so the removal can be undone.
    @State private var removedStop: (stop: ItineraryStop, dayID: ItineraryDay.ID, index: Int)?
    @State private var showTripDetails = false
    @State private var showRemoveConfirm = false
    /// Jump to the in-progress day once per appearance, not on every re-render.
    @State private var didAutoSelectDay = false

    // Trip photo state. The itinerary shares `Trip.coverImageURL` with the trip
    // detail screen, so a photo set on either side shows on both.
    @State private var coverPick: PhotosPickerItem?
    /// Drives `.photosPicker` — a `PhotosPicker` nested in the camera `Menu` never
    /// presents, because the menu tears its items down as it dismisses.
    @State private var showCoverPicker = false
    @State private var cropCandidate: CoverCropCandidate?
    @State private var isUploadingCover = false
    @State private var isLoadingCurrentCover = false
    @State private var coverError: String?

    // AI planner state.
    @State private var isGeneratingPlan = false
    @State private var generationTask: Task<Void, Never>?
    @State private var generationID = UUID()
    @State private var generationStartedAt = Date()
    @State private var aiMessage: String?
    @State private var aiCooldownUntil: Date?
    @State private var aiCooldownNow = Date()
    @State private var showApplyConfirm = false
    @State private var showItineraryAIConsent = false
    /// Which suggested days are expanded in the AI card.
    @State private var expandedSuggestionDays: Set<ItinerarySuggestionDay.ID> = []
    /// Long drafts (7+ days) start truncated to a few days so the card stays scrollable.
    @State private var showAllSuggestionDays = false

    // Tripmates card state, mirroring TripDetailView's invite flow.
    /// Whether the invite fields under the tripmates are unfolded.
    @State private var invitations = TripInvitationState()
    @State private var showInviteFields = false

    var body: some View {
        Group {
            if let trip = store.trip(tripID), let itinerary = trip.itinerary {
                content(trip, itinerary)
            } else {
                ContentUnavailableView(
                    "Itinerary unavailable",
                    systemImage: "map",
                    description: Text("This itinerary may have been deleted.")
                )
            }
        }
        .background { AppBackground() }
    }

    private func content(_ trip: Trip, _ itinerary: Itinerary) -> some View {
        let dayIndex = min(selectedDayIndex, max(itinerary.days.count - 1, 0))
        return ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                heroBanner(trip, itinerary)
                budgetSummaryCard(trip, itinerary)
                daySelector(trip, itinerary, selected: dayIndex)
                dayTimelineCard(trip, itinerary, dayIndex: dayIndex)
                aiPlannerCard(trip, itinerary)
                tripmatesCard(trip)
            }
            .padding()
            .padding(.bottom, 80)
        }
        .navigationTitle(trip.name)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    if showsTripLink {
                        Button {
                            showTripDetails = true
                        } label: {
                            Label("Trip Details & Expenses", systemImage: "suitcase.fill")
                        }
                    }
                    Button {
                        budgetText = itinerary.totalBudget > 0 ? String(format: "%.2f", itinerary.totalBudget) : ""
                        isEditingBudget = true
                    } label: {
                        Label("Edit Budget", systemImage: "pencil")
                    }
                    if auth.communityAuthorID == trip.creatorID {
                        Button {
                            showGuideStopSelection = true
                        } label: {
                            Label("Publish a guide", systemImage: "person.2")
                        }
                    }
                   Divider()
                    Button(role: .destructive) {
                        showRemoveConfirm = true
                    } label: {
                        Label("Remove Itinerary", systemImage: "trash")
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
                .accessibilityLabel("Itinerary options")
            }
        }
        .onAppear {
            autoSelectCurrentDay(trip, itinerary)
            // Opted into an AI draft while building this itinerary: start it now, so
            // the planner opens straight into the "Planning your days…" state.
            if ItineraryAutoPlan.pending.remove(tripID) != nil,
               itinerary.suggestion == nil, !isGeneratingPlan {
                generateSuggestion(trip, itinerary)
            }
        }
        .task(id: aiCooldownUntil) {
            guard let deadline = aiCooldownUntil else { return }
            while !Task.isCancelled {
                let now = Date()
                aiCooldownNow = now
                if now >= deadline {
                    aiCooldownUntil = nil
                    return
                }
                try? await Task.sleep(for: .seconds(1))
            }
        }
        .sheet(isPresented: $showTripDetails) {
            TripDetailView(tripID: tripID)
        }
        .sheet(isPresented: $showGuideStopSelection, onDismiss: {
            tripGuideDraft = selectedGuideDraft
            selectedGuideDraft = nil
        }) {
            TripGuideSelectionView(itinerary: itinerary) { record in
                selectedGuideDraft = record
                showGuideStopSelection = false
            }
        }
        .sheet(item: $tripGuideDraft) { record in
            if let ownerID = auth.communityAuthorID, ownerID == trip.creatorID {
                CommunityTripSubmissionView(ownerID: ownerID, record: record, recordIsSaved: false) { draft, cover in
                    try await communityTrips.publish(draft, coverJPEG: cover, authorID: ownerID, using: store)
                }
            }
        }
        .sheet(isPresented: Binding(
            get: { communityDayID != nil },
            set: { if !$0 { communityDayID = nil } }
        )) {
            NavigationStack {
                CommunityGuideBrowser(
                    title: "Community places",
                    search: trip.location?.split(separator: ",").first.map(String.init) ?? ""
                ) { guide in
                    NavigationLink {
                        CommunityStopPicker(guide: guide, tripID: tripID, dayID: communityDayID,
                                            onAdded: { selectedDayIndex = $0 }, onDone: { communityDayID = nil })
                    } label: {
                        CommunityGuideRow(guide: guide)
                    }
                }
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Cancel") { communityDayID = nil }
                    }
                }
            }
        }
        .sheet(isPresented: $showItineraryAIConsent) {
            AIConsentDisclosureView(purpose: .itineraryGeneration) { granted in
                guard granted,
                      let currentTrip = store.trip(tripID),
                      let currentItinerary = currentTrip.itinerary else {
                    if !granted { aiMessage = "AI planning remains off. You can keep building the itinerary manually." }
                    return
                }
                performGenerateSuggestion(currentTrip, currentItinerary)
            }
        }
        .photosPicker(isPresented: $showCoverPicker, selection: $coverPick, matching: .images)
        .onChange(of: coverPick) { _, pick in
            guard let pick else { return }
            coverPick = nil
            prepareCoverForCropping(pick)
        }
        .fullScreenCover(item: $cropCandidate) { candidate in
            CoverCropView(image: candidate.image) { cropped in
                uploadCover(cropped)
            }
        }
        .alert(
            "Couldn't set the trip photo",
            isPresented: Binding(
                get: { coverError != nil },
                set: { if !$0 { coverError = nil } }
            )
        ) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(verbatim: coverError ?? "")
        }
        .confirmationDialog(
            "Remove this itinerary?",
            isPresented: $showRemoveConfirm,
            titleVisibility: .visible
        ) {
            Button("Remove Itinerary", role: .destructive) {
                store.removeItinerary(from: tripID)
                dismiss()
            }
        } message: {
            Text("The trip and its expenses are kept — only the day-by-day plan is removed.")
        }
        .sheet(isPresented: $isAddingStop) {
            ItineraryStopEditorView(currencyCode: trip.currencyCode, locationHint: trip.location ?? trip.name) { stop in
                appendStop(stop, toDay: dayIndex)
            }
            .presentationDetents([.medium, .large])
            .presentationDragIndicator(.visible)
        }
        .sheet(item: $viewingStop) { stop in
            ItineraryStopDetailView(tripID: tripID, stopID: stop.id) { updated in
                replaceStop(updated, inDay: dayIndex)
            }
            .presentationDetents([.medium, .large])
            .presentationDragIndicator(.visible)
        }
        .sheet(item: $expenseStop) { stop in
            AddExpenseView(
                tripID: tripID,
                prefillTitle: stop.name,
                prefillAmount: stop.cost,
                prefillLocation: stop.coordinate.map {
                    ExpenseLocation(
                        name: stop.name,
                        address: stop.address,
                        latitude: $0.latitude,
                        longitude: $0.longitude
                    )
                }
            )
        }
        .alert("Total budget", isPresented: $isEditingBudget) {
            TextField("Amount", text: $budgetText)
                .keyboardType(.decimalPad)
            Button("Save") { saveBudget() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Divided evenly across your \(itinerary.days.count) day\(itinerary.days.count == 1 ? "" : "s").")
        }
        .confirmationDialog(
            "Remove this day?",
            isPresented: Binding(
                get: { dayPendingDeletion != nil },
                set: { if !$0 { dayPendingDeletion = nil } }
            ),
            titleVisibility: .visible
        ) {
            Button("Remove Day", role: .destructive) {
                if let index = dayPendingDeletion { removeDay(at: index) }
                dayPendingDeletion = nil
            }
        } message: {
            Text("Its planned stops are removed too, and the budget re-splits across the remaining days.")
        }
    }

    // MARK: Hero banner

    /// The cover is the header: location, dates and day count as chips on the scrim
    /// under the trip name, and the photo actions folded into one camera disc.
    private func heroBanner(_ trip: Trip, _ itinerary: Itinerary) -> some View {
        ZStack(alignment: .bottomLeading) {
            TripCoverView(trip: trip)
                .frame(height: 280)

            LinearGradient(
                stops: [
                    .init(color: .black.opacity(0.25), location: 0),
                    .init(color: .clear, location: 0.3),
                    .init(color: .clear, location: 0.45),
                    .init(color: .black.opacity(0.7), location: 1)
                ],
                startPoint: .top,
                endPoint: .bottom
            )

            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 6) {
                    if let location = trip.location, !location.isEmpty {
                        heroChip(Text(verbatim: location), icon: "mappin.circle.fill")
                    }
                    if let range = trip.dateRangeText {
                        heroChip(Text(verbatim: range), icon: "calendar")
                    }
                    heroChip(
                        Text(itinerary.days.count == 1 ? "1 day" : "\(itinerary.days.count) days"),
                        icon: nil
                    )
                }
                Text(verbatim: trip.name)
                    .font(Theme.Typography.pageTitle)
                    .foregroundStyle(.white)
                    .lineLimit(2)
                    .minimumScaleFactor(0.7)
            }
            .padding(16)
        }
        .frame(height: 280)
        .clipShape(.rect(cornerRadius: 24))
        .shadow(color: Theme.elevatedShadow, radius: 10, y: 4)
        .overlay(alignment: .topTrailing) {
            Menu {
                Button { showCoverPicker = true } label: {
                    Label(hasCover(trip) ? "Replace photo" : "Add photo", systemImage: "photo")
                }
                if hasCover(trip) {
                    Button { adjustCurrentCover(trip) } label: {
                        Label("Adjust framing", systemImage: "crop")
                    }
                }
            } label: {
                Group {
                    if isUploadingCover || isLoadingCurrentCover {
                        ProgressView().controlSize(.small).tint(.white)
                    } else {
                        Image(systemName: "camera.fill")
                            .font(.app(.subheadline, .bold))
                    }
                }
                .foregroundStyle(.white)
                .frame(width: 36, height: 36)
                .background(.black.opacity(0.35), in: .circle)
                .frame(width: 44, height: 44)
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .disabled(isUploadingCover || isLoadingCurrentCover)
            .padding(8)
            .accessibilityLabel("Trip photo")
        }
    }

    private func heroChip(_ label: Text, icon: String?) -> some View {
        HStack(spacing: 5) {
            if let icon {
                Image(systemName: icon)
                    .font(.app(.caption2, .semibold))
            }
            label
                .font(.app(.caption, .semibold))
                .lineLimit(1)
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 9)
        .frame(height: 26)
        .background(.white.opacity(0.22), in: .capsule)
    }

    private func hasCover(_ trip: Trip) -> Bool {
        if let stored = trip.coverImageURL, !stored.isEmpty { return true }
        return false
    }

    /// Reopens an existing uploaded cover in the cropper, allowing a created trip
    /// to be reframed without making the user find the original in Photos again.
    private func adjustCurrentCover(_ trip: Trip) {
        guard let stored = trip.coverImageURL, !stored.isEmpty else { return }
        isLoadingCurrentCover = true
        Task {
            defer { isLoadingCurrentCover = false }
            if let image = await store.editableTripCover(from: stored) {
                cropCandidate = CoverCropCandidate(image: image)
            } else {
                coverError = "Couldn't load the current photo. Check your connection and try again."
            }
        }
    }

    /// Normalizes a selected photo, then opens the shared pinch-to-zoom and drag
    /// editor before anything is uploaded.
    private func prepareCoverForCropping(_ pick: PhotosPickerItem) {
        Task {
            guard let data = try? await pick.loadTransferable(type: Data.self) else {
                coverError = "Couldn't open that photo. Try a different one."
                return
            }
            if let prepared = await UploadImagePreparation.preparedImage(
                from: data,
                maxPixelSize: 1_600,
                compressionQuality: 0.82
            ) {
                cropCandidate = CoverCropCandidate(image: prepared.image)
            } else if let image = UIImage(data: data) {
                cropCandidate = CoverCropCandidate(image: image)
            } else {
                coverError = "Couldn't prepare that photo. Try a different one."
            }
        }
    }

    /// Uploads the user's final framing as the trip cover. This writes the same
    /// `Trip.coverImageURL` the trip detail / edit screen uses, so whichever side
    /// sets a photo first, both show it.
    private func uploadCover(_ image: UIImage) {
        isUploadingCover = true
        Task {
            defer { isUploadingCover = false }
            guard let jpeg = image.jpegData(compressionQuality: 0.72) else {
                coverError = "Couldn't prepare that photo. Try a different one."
                return
            }
            do {
                let path = try await store.uploadTripCover(jpeg, tripID: tripID)
                guard var updated = store.trip(tripID) else { return }
                updated.coverImageURL = path
                store.updateTrip(updated)
            } catch {
                coverError = (error as? AuthError)?.message ?? "Couldn't upload the photo. Check your connection and try again."
            }
        }
    }

    /// If the trip is underway (has a start date and today falls inside the plan),
    /// open on the current day instead of Day 1.
    private func autoSelectCurrentDay(_ trip: Trip, _ itinerary: Itinerary) {
        guard !didAutoSelectDay else { return }
        didAutoSelectDay = true
        guard let start = trip.startDate else { return }
        let cal = Calendar.current
        let elapsed = cal.dateComponents(
            [.day],
            from: cal.startOfDay(for: start),
            to: cal.startOfDay(for: Date())
        ).day ?? 0
        if (0..<itinerary.days.count).contains(elapsed) {
            selectedDayIndex = elapsed
        }
    }

    // MARK: Budget summary

    /// One figure — planned of budget — with a per-day chip, a status glyph, the
    /// pencil that opens the editor, and a meter. The sentence and the full-width
    /// button it replaces said the same things.
    private func budgetSummaryCard(_ trip: Trip, _ itinerary: Itinerary) -> some View {
        let budget = itinerary.totalBudget
        let planned = itinerary.plannedCost
        let over = budget > 0 && planned > budget
        return VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .top, spacing: 12) {
                VStack(alignment: .leading, spacing: 10) {
                    (Text(verbatim: money(planned, trip.currencyCode))
                        .font(.app(.title, .bold))
                     + Text(verbatim: " ")
                     + Text(budget > 0 ? "planned of \(money(budget, trip.currencyCode))" : "planned · no budget")
                        .font(Theme.Typography.rowTitle)
                        .foregroundStyle(.secondary))
                        .monospacedDigit()
                        .lineLimit(2)
                        .minimumScaleFactor(0.7)

                    if budget > 0 {
                        HStack(spacing: 5) {
                            Image(systemName: "calendar")
                                .font(.app(.caption2, .semibold))
                            Text("\(money(itinerary.budget(forDay: 0), trip.currencyCode)) / day")
                                .font(.app(.caption, .semibold))
                                .monospacedDigit()
                        }
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 9)
                        .frame(height: 26)
                        .background(Theme.fieldBackground, in: .capsule)
                    }
                }
                Spacer(minLength: 0)
                HStack(spacing: 8) {
                    if budget > 0 {
                        Image(systemName: over ? "exclamationmark" : "checkmark")
                            .font(.app(.subheadline, .bold))
                            .foregroundStyle(over ? Theme.negative : Theme.positive)
                            .frame(width: 36, height: 36)
                            .background((over ? Theme.negative : Theme.positive).opacity(0.14), in: .circle)
                            .accessibilityLabel(over ? "Over budget" : "Within budget")
                    }
                    Button {
                        budgetText = budget > 0 ? String(format: "%.2f", budget) : ""
                        isEditingBudget = true
                    } label: {
                        Image(systemName: "pencil")
                            .font(.app(.subheadline, .bold))
                            .foregroundStyle(.primary)
                            .frame(width: 36, height: 36)
                            .background(Theme.fieldBackground, in: .circle)
                            .frame(width: 44, height: 44)
                            .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Edit budget")
                }
            }

            if budget > 0 {
                MeterBar(
                    fraction: min(planned / budget, 1),
                    // Same blend as the Home trip rows: amber at the tip from 80% of the
                    // budget, amber into red once over.
                    colors: over ? [Theme.warning, Theme.negative]
                        : planned / budget >= 0.8 ? [Theme.accent, Theme.warning]
                        : [Theme.accent, Theme.accentSecondary],
                    track: Theme.fieldBackground,
                    height: 10
                )
                .accessibilityLabel("\(Int((planned / budget * 100).rounded())) percent of budget planned")
            }
        }
        .panelPadding(horizontal: Theme.Space.card, vertical: Theme.Space.card)
        .frame(maxWidth: .infinity, alignment: .leading)
        .homePanel(cornerRadius: Theme.cardRadius)
    }

    // MARK: Day selector

    /// Calendar tiles: weekday over the date (or "Day" over the number when the trip is
    /// undated), with a dot that fills once the day has stops. The dashed tile adds a day.
    private func daySelector(_ trip: Trip, _ itinerary: Itinerary, selected: Int) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(itinerary.days.indices, id: \.self) { index in
                    let isOn = index == selected
                    let hasStops = !itinerary.days[index].stops.isEmpty
                    let date = dayDate(trip, index: index)
                    Button {
                        withAnimation(.snappy) { selectedDayIndex = index }
                    } label: {
                        VStack(spacing: 2) {
                            if let date {
                                Text(verbatim: date.formatted(.dateTime.weekday(.abbreviated)))
                                    .font(.app(.caption2, .semibold))
                                    .opacity(0.85)
                                Text(verbatim: date.formatted(.dateTime.day()))
                                    .font(.app(.title3, .bold))
                            } else {
                                Text("Day")
                                    .font(.app(.caption2, .semibold))
                                    .opacity(0.85)
                                Text(verbatim: "\(index + 1)")
                                    .font(.app(.title3, .bold))
                            }
                            Circle()
                                .fill(isOn ? Theme.ink : (hasStops ? Theme.accent : Theme.separator))
                                .frame(width: 5, height: 5)
                                .padding(.top, 2)
                        }
                        .monospacedDigit()
                        .foregroundStyle(isOn ? Theme.ink : .primary)
                        .frame(width: 56, height: 68)
                        .background {
                            if isOn {
                                Theme.accentPastel
                            } else {
                                Theme.surface
                            }
                        }
                        .clipShape(.rect(cornerRadius: 18))
                        .overlay {
                            if !isOn {
                                RoundedRectangle(cornerRadius: 18, style: .continuous)
                                    .strokeBorder(Theme.separator, lineWidth: 0.5)
                            }
                        }
                        .shadow(color: isOn ? Theme.elevatedShadow : .clear, radius: 8, y: 4)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(date.map { Text(verbatim: "Day \(index + 1), \($0.formatted(date: .abbreviated, time: .omitted))") } ?? Text("Day \(index + 1)"))
                    .accessibilityValue(hasStops ? Text("\(itinerary.days[index].stops.count) stops") : Text("Nothing planned"))
                    .accessibilityAddTraits(isOn ? [.isSelected] : [])
                    .contextMenu {
                        if itinerary.days.count > 1 {
                            Button(role: .destructive) {
                                dayPendingDeletion = index
                            } label: {
                                Label("Remove Day", systemImage: "trash")
                            }
                        }
                    }
                }

                Button {
                    addDay()
                } label: {
                    Image(systemName: "plus")
                        .font(.app(.headline, .bold))
                        .foregroundStyle(.secondary)
                        .frame(width: 56, height: 68)
                        .overlay {
                            RoundedRectangle(cornerRadius: 18, style: .continuous)
                                .strokeBorder(Theme.separator, style: StrokeStyle(lineWidth: 1.5, dash: [5, 4]))
                        }
                        .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Add day")
            }
            .padding(.horizontal)
            .padding(.vertical, 6)
        }
        .padding(.horizontal, -16)
        .padding(.vertical, -6)
    }

    /// Calendar date of a day when the trip has a start date, so chips can show
    /// "Day 2 · Apr 9".
    private func dayDate(_ trip: Trip, index: Int) -> Date? {
        guard let start = trip.startDate else { return nil }
        return Calendar.current.date(byAdding: .day, value: index, to: start)
    }

    // MARK: Day timeline

    private func dayTimelineCard(_ trip: Trip, _ itinerary: Itinerary, dayIndex: Int) -> some View {
        let dayBudget = itinerary.budget(forDay: dayIndex)
        let planned = itinerary.plannedCost(forDay: dayIndex)
        let over = dayBudget > 0 && planned > dayBudget
        let date = dayDate(trip, index: dayIndex)
        return VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline) {
                (Text("Day \(dayIndex + 1)").font(.app(.headline, .bold))
                 + Text(verbatim: date.map { " · " + $0.formatted(.dateTime.weekday(.abbreviated).month(.abbreviated).day()) } ?? "")
                    .font(Theme.Typography.secondary)
                    .foregroundStyle(.secondary))
                    .lineLimit(1)
                Spacer(minLength: 8)
                if dayBudget > 0 || planned > 0 {
                    (Text(verbatim: money(planned, trip.currencyCode))
                        .font(.app(.footnote, .bold))
                        .foregroundStyle(over ? Theme.negative : Theme.accent)
                     + Text(verbatim: dayBudget > 0 ? " / \(money(dayBudget, trip.currencyCode))" : "")
                        .font(.app(.footnote))
                        .foregroundStyle(.secondary))
                        .monospacedDigit()
                        .lineLimit(1)
                        .accessibilityLabel("\(money(planned, trip.currencyCode)) planned of \(money(dayBudget, trip.currencyCode)) day budget")
                }
            }
            if dayBudget > 0 && planned > 0 {
                MeterBar(
                    fraction: min(planned / dayBudget, 1),
                    colors: over ? [Theme.negative, Theme.negative] : [Theme.accent, Theme.accent],
                    track: Theme.fieldBackground,
                    height: 4
                )
            }

            if let day = itinerary.days.indices.contains(dayIndex) ? itinerary.days[dayIndex] : nil {
                if day.stops.isEmpty {
                    VStack(spacing: 8) {
                        Image(systemName: "sparkles")
                            .font(.app(.title3))
                            .foregroundStyle(.tertiary)
                        Text("Nothing planned yet. Add a location, an activity, or a restaurant.")
                            .font(.app(.footnote))
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 14)
                } else {
                    // A vertical rail runs behind the kind nodes so the day reads as a
                    // timeline rather than a list of boxes.
                    VStack(spacing: 0) {
                        ForEach(day.sortedStops) { stop in
                            SwipeToDeleteRow {
                                removeStop(stop.id, fromDay: dayIndex)
                            } content: {
                                Button {
                                    viewingStop = stop
                                } label: {
                                    stopRow(stop, currencyCode: trip.currencyCode)
                                }
                                .buttonStyle(.plain)
                                .contextMenu {
                                    if stop.cost > 0 {
                                        Button {
                                            expenseStop = stop
                                        } label: {
                                            Label("Add as expense", systemImage: "creditcard.fill")
                                        }
                                    }
                                }
                            }
                        }
                    }
                    .background(alignment: .topLeading) {
                        Rectangle()
                            .fill(Theme.fieldBackground)
                            .frame(width: 2)
                            .padding(.vertical, 22)
                            .padding(.leading, 44 + 10 + 17)
                    }
                    .padding(.top, 4)
                }

                if let removed = removedStop, removed.dayID == day.id {
                    Button {
                        undoRemoveStop()
                    } label: {
                        Label("Undo \"\(removed.stop.name)\"", systemImage: "arrow.uturn.backward")
                            .font(.app(.caption, .semibold))
                            .foregroundStyle(Theme.accent)
                            .lineLimit(1)
                            .frame(maxWidth: .infinity, alignment: .trailing)
                    }
                    .buttonStyle(.plain)
                    .transition(.opacity)
                    // Hide the offer after a few seconds so it doesn't linger.
                    .task(id: removed.stop.id) {
                        try? await Task.sleep(for: .seconds(8))
                        guard !Task.isCancelled, removedStop?.stop.id == removed.stop.id else { return }
                        withAnimation(.snappy) { removedStop = nil }
                    }
                }
            }

            Button {
                isAddingStop = true
            } label: {
                Label("Add stop", systemImage: "plus")
                    .font(.app(.subheadline, .bold))
                    .foregroundStyle(Theme.ink)
                    .frame(maxWidth: .infinity)
                    .frame(height: 46)
                    .contentShape(.capsule)
            }
            .buttonStyle(.plain)
            .background(Theme.accentPastel, in: .capsule)
            .shadow(color: Theme.elevatedShadow, radius: 8, y: 4)
            .padding(.top, 4)

            if itinerary.days.indices.contains(dayIndex) {
                Button {
                    communityDayID = itinerary.days[dayIndex].id
                } label: {
                    Label("Browse community places", systemImage: "person.2")
                }
                .buttonStyle(AppActionStyle(primary: false))
            }
        }
        .panelPadding(horizontal: Theme.Space.card, vertical: Theme.Space.card)
        .frame(maxWidth: .infinity, alignment: .leading)
        .homePanel(cornerRadius: Theme.cardRadius)
        // Swipe the plan card left/right to flip between days without reaching up
        // to the chips.
        .gesture(
            DragGesture(minimumDistance: 25)
                .onEnded { value in
                    guard abs(value.translation.width) > abs(value.translation.height) else { return }
                    withAnimation(.snappy) {
                        if value.translation.width < 0 {
                            selectedDayIndex = min(dayIndex + 1, itinerary.days.count - 1)
                        } else {
                            selectedDayIndex = max(dayIndex - 1, 0)
                        }
                    }
                }
        )
    }

    /// One timeline entry: time, a coloured node for the kind, name + one-line note,
    /// and the cost as a pill.
    private func stopRow(_ stop: ItineraryStop, currencyCode: String) -> some View {
        HStack(spacing: 10) {
            Text(verbatim: stop.time.map { $0.formatted(date: .omitted, time: .shortened) } ?? "—")
                .font(.app(.caption, .semibold))
                .foregroundStyle(stop.time == nil ? .tertiary : .secondary)
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .frame(width: 44, alignment: .trailing)
                .accessibilityLabel(stop.time == nil ? Text("Anytime") : Text(verbatim: stop.time!.formatted(date: .omitted, time: .shortened)))

            Image(systemName: stop.kind.icon)
                .font(Theme.Typography.rowTitle)
                .foregroundStyle(.white)
                .frame(width: 36, height: 36)
                .background(stop.kind.tint, in: .circle)
                .overlay(Circle().strokeBorder(Theme.surface, lineWidth: 3))
                .accessibilityLabel(stop.kind.label)

            VStack(alignment: .leading, spacing: 1) {
                Text(verbatim: stop.name)
                    .font(.app(.subheadline, .bold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                let subtitle = stop.notes.isEmpty ? stop.creatorNote : stop.notes
                if !subtitle.isEmpty {
                    Text(verbatim: subtitle)
                        .font(Theme.Typography.metadata)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 0)
            if !stop.comments.isEmpty {
                Label {
                    Text(verbatim: "\(stop.comments.count)")
                } icon: {
                    Image(systemName: "bubble.left.fill")
                }
                .labelStyle(.titleAndIcon)
                .font(.app(.caption2, .semibold))
                .foregroundStyle(.secondary)
                .accessibilityLabel(stop.comments.count == 1 ? Text("1 comment") : Text("\(stop.comments.count) comments"))
            }
            if stop.cost > 0 {
                Text(verbatim: money(stop.cost, currencyCode))
                    .font(.app(.caption, .bold))
                    .foregroundStyle(.primary)
                    .monospacedDigit()
                    .padding(.horizontal, 8)
                    .frame(height: 22)
                    .background(Theme.fieldBackground, in: .capsule)
            }
        }
        .padding(.vertical, 7)
        .frame(minHeight: 50)
        .contentShape(.rect)
        .accessibilityElement(children: .combine)
        .accessibilityHint("Shows notes and comments for this stop")
    }

    // MARK: AI planner

    /// The Gemini-backed planner: drafts a full day-by-day plan (places to go, things
    /// to do, restaurants, times, and costs). The draft is saved on the itinerary until
    /// the user applies it to their plan or discards it, so it can be revisited later.
    private func aiPlannerCard(_ trip: Trip, _ itinerary: Itinerary) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            aiPlannerHeader(itinerary, currencyCode: trip.currencyCode)

            if let suggestion = itinerary.suggestion {

                let previewLimit = 4
                let isTruncatable = suggestion.days.count > previewLimit + 2
                let visibleDays = (showAllSuggestionDays || !isTruncatable)
                    ? Array(suggestion.days.enumerated())
                    : Array(suggestion.days.enumerated().prefix(previewLimit))
                VStack(spacing: 8) {
                    ForEach(visibleDays, id: \.element.id) { index, day in
                        suggestionDaySection(day, number: index + 1, currencyCode: trip.currencyCode)
                    }
                }
                if isTruncatable {
                    Button {
                        withAnimation(.snappy) { showAllSuggestionDays.toggle() }
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: showAllSuggestionDays ? "chevron.up" : "chevron.down")
                                .font(.app(.caption2, .bold))
                            Text(showAllSuggestionDays
                                ? "Show fewer days"
                                : "Show all \(suggestion.days.count) days")
                        }
                        .font(.app(.footnote, .semibold))
                        .foregroundStyle(Theme.accent)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 9)
                    }
                    .buttonStyle(.plain)
                    .controlSurface(in: .capsule)
                }

                HStack(spacing: 10) {
                    Button {
                        showApplyConfirm = true
                    } label: {
                        Label("Use this plan", systemImage: "checkmark")
                            .font(.app(.subheadline, .bold))
                            .foregroundStyle(Theme.ink)
                            .frame(maxWidth: .infinity)
                            .frame(height: 46)
                            .contentShape(.capsule)
                    }
                    .buttonStyle(.plain)
                    .background(Theme.accentPastel, in: .capsule)

                    Button {
                        generateSuggestion(trip, itinerary)
                    } label: {
                        Group {
                            if isGeneratingPlan {
                                ProgressView().controlSize(.small)
                            } else {
                                Image(systemName: "arrow.clockwise")
                                    .font(.app(.headline, .bold))
                            }
                        }
                        .foregroundStyle(.primary)
                        .frame(width: 46, height: 46)
                        .background(Theme.fieldBackground, in: .circle)
                        .contentShape(.circle)
                    }
                    .buttonStyle(.plain)
                    .disabled(isGeneratingPlan || isAICoolingDown)
                    .accessibilityLabel("Suggest a different plan")
                }
                .padding(.top, 4)
                .confirmationDialog(
                    "Add this suggestion to your plan?",
                    isPresented: $showApplyConfirm,
                    titleVisibility: .visible
                ) {
                    Button("Replace my plan with \(suggestion.stopCount) stops", role: .destructive) {
                        applySuggestion()
                    }
                } message: {
                    Text("The suggested stops replace whatever is currently in your day-by-day plan. You can edit or remove any of them afterwards.")
                }
            } else if isGeneratingPlan {
                HStack(spacing: 10) {
                    ProgressView()
                    Text("Planning your days — places to go, things to do, where to eat…")
                        .font(.app(.footnote))
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, 6)
            } else {
                Button {
                    generateSuggestion(trip, itinerary)
                } label: {
                    Label("Draft a plan", systemImage: "sparkles")
                        .font(.app(.subheadline, .bold))
                        .foregroundStyle(Theme.ink)
                        .frame(maxWidth: .infinity)
                        .frame(height: 46)
                        .contentShape(.capsule)
                }
                .buttonStyle(.plain)
                .background(Theme.accentPastel, in: .capsule)
                .disabled(isGeneratingPlan || isAICoolingDown)
            }

            if isGeneratingPlan {
                TimelineView(.periodic(from: generationStartedAt, by: 1)) { context in
                    let seconds = max(0, Int(context.date.timeIntervalSince(generationStartedAt)))
                    Text(seconds < 25 ? "Drafting your plan… \(seconds)s" : "Still waiting for the planner… \(seconds)s")
                        .font(Theme.Typography.metadata)
                        .foregroundStyle(.secondary)
                }
                Button("Cancel planning") {
                    generationID = UUID()
                    generationTask?.cancel()
                    generationTask = nil
                    isGeneratingPlan = false
                }
                .buttonStyle(.plain)
            }

            if let aiMessage {
                Text(verbatim: aiMessage)
                    .font(Theme.Typography.metadata)
                    .foregroundStyle(Theme.negative)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            if let pins = ItineraryPinPlacer.shared.progress[tripID], pins.total > 0 {
                HStack(spacing: 6) {
                    if ItineraryPinPlacer.shared.isPlacing(tripID) {
                        ProgressView().controlSize(.small)
                        Text("Pinning places on the map… \(pins.done) of \(pins.total)")
                    } else {
                        Image(systemName: "mappin.and.ellipse")
                        Text("\(pins.placed) of \(pins.total) places pinned on the map")
                    }
                }
                .font(Theme.Typography.metadata)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityIdentifier("itinerary-pin-progress")
            }
            if aiCooldownSecondsRemaining > 0 {
                Text("Planner available in \(aiCooldownSecondsRemaining) seconds")
                    .font(.app(.caption2).monospacedDigit())
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityIdentifier("itinerary-ai-cooldown")
            }
        }
        .panelPadding(horizontal: Theme.Space.card, vertical: Theme.Space.card)
        .frame(maxWidth: .infinity, alignment: .leading)
        .homePanel(cornerRadius: Theme.cardRadius)
    }

    /// Sparkles disc, title, and one caption line: what the draft is (when, how many
    /// days, what it costs) or what the planner does when there is no draft yet.
    private func aiPlannerHeader(_ itinerary: Itinerary, currencyCode: String) -> some View {
        HStack(spacing: 12) {
            Image(systemName: "sparkles")
                .font(.app(.headline, .bold))
                .foregroundStyle(Theme.accent)
                .frame(width: 44, height: 44)
                .background(Theme.accent.opacity(0.12), in: .circle)

            VStack(alignment: .leading, spacing: 2) {
                Text("AI plan")
                    .font(.app(.headline, .bold))
                if let suggestion = itinerary.suggestion {
                    let total = SplitEngine.roundToTwo(
                        suggestion.days.flatMap(\.stops).reduce(0) { $0 + $1.cost }
                    )
                    Text(verbatim: [
                        String(localized: "Drafted \(suggestion.generatedAt.formatted(.relative(presentation: .named)))"),
                        String(localized: suggestion.days.count == 1 ? "1 day" : "\(suggestion.days.count) days"),
                        total > 0 ? money(total, currencyCode) : nil
                    ].compactMap { $0 }.joined(separator: " · "))
                        .font(Theme.Typography.metadata)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                } else {
                    Text("An editable draft for your trip.")
                        .font(Theme.Typography.metadata)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 0)
            if itinerary.suggestion != nil {
                Button(role: .destructive) {
                    discardSuggestion()
                } label: {
                    Image(systemName: "trash")
                        .font(.app(.subheadline, .bold))
                        .foregroundStyle(Theme.negative)
                        .frame(width: 36, height: 36)
                        .background(Theme.fieldBackground, in: .circle)
                        .frame(width: 44, height: 44)
                        .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Discard draft")
            }
        }
    }

    /// One suggested day, collapsible so long drafts stay scannable.
    private func suggestionDaySection(_ day: ItinerarySuggestionDay, number: Int, currencyCode: String) -> some View {
        let isExpanded = Binding(
            get: { expandedSuggestionDays.contains(day.id) },
            set: { expanded in
                if expanded {
                    expandedSuggestionDays.insert(day.id)
                } else {
                    expandedSuggestionDays.remove(day.id)
                }
            }
        )
        let dayCost = SplitEngine.roundToTwo(day.stops.reduce(0) { $0 + $1.cost })
        return DisclosureGroup(isExpanded: isExpanded) {
            VStack(spacing: 8) {
                ForEach(day.stops) { stop in
                    suggestionStopRow(stop, currencyCode: currencyCode)
                }
            }
            .padding(.top, 8)
        } label: {
            // Skimmable while collapsed: the theme, one dot per stop in its kind's
            // colour, and the day's estimated cost — no expanding needed.
            HStack(spacing: 10) {
                Text("Day \(number)")
                    .font(.app(.subheadline, .bold))
                    .lineLimit(1)
                Text(verbatim: day.title)
                    .font(Theme.Typography.secondary)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer(minLength: 4)
                HStack(spacing: 4) {
                    ForEach(Array(day.stops.prefix(6).enumerated()), id: \.offset) { _, stop in
                        Circle().fill(stop.kind.tint).frame(width: 8, height: 8)
                    }
                }
                .accessibilityLabel("\(day.stops.count) stops")
                if dayCost > 0 {
                    Text(verbatim: money(dayCost, currencyCode))
                        .font(.app(.caption, .bold))
                        .monospacedDigit()
                        .lineLimit(1)
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(Theme.fieldBackground, in: .rect(cornerRadius: 14))
    }

    private func suggestionStopRow(_ stop: ItinerarySuggestionStop, currencyCode: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Text(verbatim: displayTime(stop.time) ?? "—")
                .font(.app(.caption2, .semibold))
                .foregroundStyle(.secondary)
                .monospacedDigit()
                .frame(width: 52, alignment: .leading)
                .padding(.top, 3)
            Image(systemName: stop.kind.icon)
                .font(Theme.Typography.metadata)
                .foregroundStyle(stop.kind.tint)
                .frame(width: 20)
                .padding(.top, 2)
            VStack(alignment: .leading, spacing: 1) {
                Text(verbatim: stop.name)
                    .font(.app(.footnote, .semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(2)
                if !stop.notes.isEmpty {
                    Text(verbatim: stop.notes)
                        .font(.app(.caption2))
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
            }
            Spacer(minLength: 0)
            if stop.cost > 0 {
                Text(verbatim: money(stop.cost, currencyCode))
                    .font(.app(.caption2, .bold))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                    .padding(.top, 3)
            }
        }
    }

    /// Localized display for the model's "HH:mm" time string.
    private func displayTime(_ hhmm: String?) -> String? {
        guard let date = Self.timeDate(hhmm) else { return nil }
        return date.formatted(date: .omitted, time: .shortened)
    }

    /// Converts the model's "HH:mm" into a time-of-day `Date` for `ItineraryStop.time`.
    static func timeDate(_ hhmm: String?) -> Date? {
        guard let hhmm else { return nil }
        let parts = hhmm.split(separator: ":")
        guard parts.count == 2, let hour = Int(parts[0]), let minute = Int(parts[1]),
              (0...23).contains(hour), (0...59).contains(minute) else { return nil }
        return Calendar.current.date(bySettingHour: hour, minute: minute, second: 0, of: Date())
    }

    private func generateSuggestion(_ trip: Trip, _ itinerary: Itinerary) {
        guard AIConsentPreferences.isGranted(.itineraryGeneration, userID: store.currentUser.id) else {
            showItineraryAIConsent = true
            return
        }
        performGenerateSuggestion(trip, itinerary)
    }

    private func performGenerateSuggestion(_ trip: Trip, _ itinerary: Itinerary) {
        guard !isGeneratingPlan, !isAICoolingDown else { return }
        aiMessage = nil
        isGeneratingPlan = true
        generationStartedAt = Date()
        let requestID = UUID()
        generationID = requestID
        generationTask = Task {
            defer {
                if generationID == requestID {
                    isGeneratingPlan = false
                    generationTask = nil
                }
            }
            do {
                guard let token = try await store.authorizedAccessToken() else {
                    throw AuthError(message: "Sign in to get AI suggestions.")
                }
                let suggestion = try await ItineraryAI.suggest(trip: trip, itinerary: itinerary, accessToken: token)
                try Task.checkCancellation()
                guard generationID == requestID else { return }
                if var current = store.trip(tripID)?.itinerary {
                    current.suggestion = suggestion
                    store.updateItinerary(current, in: tripID)
                    expandedSuggestionDays = suggestion.days.first.map { [$0.id] } ?? []
                    showAllSuggestionDays = false
                }
            } catch is CancellationError {
                return
            } catch ItineraryAIError.rateLimited(let retryAfterSeconds) {
                guard generationID == requestID, !Task.isCancelled else { return }
                let wait = max(retryAfterSeconds ?? 120, 1)
                aiCooldownNow = Date()
                aiCooldownUntil = aiCooldownNow.addingTimeInterval(TimeInterval(wait))
                let waitText: String
                if wait >= 60 {
                    waitText = String(localized: "\(Int(ceil(Double(wait) / 60))) min")
                } else {
                    waitText = String(localized: "\(wait) sec")
                }
                aiMessage = String(localized: "AI planning is cooling down. Try again in \(waitText).")
            } catch {
                guard generationID == requestID, !Task.isCancelled else { return }
                if (error as? URLError)?.code == .timedOut {
                    aiMessage = "The planner took too long to respond. Your existing plan is unchanged. Please try again."
                } else {
                    aiMessage = (error as? AuthError)?.message ?? error.localizedDescription
                }
            }
        }
    }

    private var aiCooldownSecondsRemaining: Int {
        guard let deadline = aiCooldownUntil else { return 0 }
        return max(Int(ceil(deadline.timeIntervalSince(aiCooldownNow))), 0)
    }

    private var isAICoolingDown: Bool {
        aiCooldownSecondsRemaining > 0
    }

    /// Fills the suggestion into the user's plan: the suggested stops replace whatever
    /// is currently in each day (extra suggested days are added at the end, extra
    /// existing days are cleared), then the draft is cleared and every stop is pinned
    /// on the map from the planner's researched address and map names.
    private func applySuggestion() {
        guard var itinerary = store.trip(tripID)?.itinerary,
              let suggestion = itinerary.suggestion else { return }
        for index in itinerary.days.indices {
            itinerary.days[index].stops.removeAll()
        }
        for (index, day) in suggestion.days.enumerated() {
            while itinerary.days.count <= index && itinerary.days.count < 30 {
                itinerary.days.append(ItineraryDay())
            }
            guard itinerary.days.indices.contains(index) else { break }
            itinerary.days[index].stops = day.stops.map { $0.plannedStop(time: Self.timeDate($0.time)) }
        }
        itinerary.suggestion = nil
        store.updateItinerary(itinerary, in: tripID)
        ItineraryPinPlacer.shared.placePins(in: tripID, store: store)
    }

    private func discardSuggestion() {
        guard var itinerary = store.trip(tripID)?.itinerary else { return }
        itinerary.suggestion = nil
        store.updateItinerary(itinerary, in: tripID)
    }

    // MARK: Tripmates

    private func tripmatesCard(_ trip: Trip) -> some View {
        let isCreator = store.isCreator(of: trip)
        return TripCard(title: "Tripmates", icon: "person.2.fill") {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(alignment: .top, spacing: 14) {
                    ForEach(trip.members) { member in
                        VStack(spacing: 6) {
                            AvatarView(
                                person: member,
                                imageData: member.id == store.currentUser.id ? store.profileImageData : nil,
                                size: 48
                            )
                            .overlay(alignment: .bottomTrailing) {
                                if member.id == trip.creatorID {
                                    Image(systemName: "star.fill")
                                        .font(.app(size: 9, weight: .bold))
                                        .foregroundStyle(Color(hex: 0xF59E0B))
                                        .frame(width: 18, height: 18)
                                        .background(Theme.surface, in: .circle)
                                        .offset(x: 2, y: 2)
                                        .accessibilityLabel("Organizer")
                                }
                            }
                            Text(LocalizedStringKey(member.id == store.currentUser.id ? "You" : member.name))
                                .font(.app(.caption, .semibold))
                                .lineLimit(1)
                        }
                        .frame(width: 60)
                    }

                    if isCreator {
                        Button {
                            withAnimation(.snappy) { showInviteFields.toggle() }
                        } label: {
                            VStack(spacing: 6) {
                                Image(systemName: showInviteFields ? "xmark" : "plus")
                                    .font(.app(.headline, .bold))
                                    .foregroundStyle(Theme.accent)
                                    .frame(width: 48, height: 48)
                                    .overlay {
                                        Circle().strokeBorder(Theme.separator, style: StrokeStyle(lineWidth: 1.5, dash: [5, 4]))
                                    }
                                Text(showInviteFields ? "Done" : "Invite")
                                    .font(.app(.caption, .semibold))
                                    .foregroundStyle(Theme.accent)
                            }
                            .frame(width: 60)
                            .contentShape(.rect)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(showInviteFields ? "Hide invite options" : "Invite a tripmate")
                    }
                }
                .padding(.horizontal, Theme.Space.card)
            }
            // Span the card's full width so avatars scroll out at its edges and are
            // clipped there, rather than drawing over the page outside the card.
            .padding(.horizontal, -Theme.Space.card)

            if isCreator, showInviteFields || invitations.link != nil {
               Divider()
                TripInvitationControls(tripID: trip.id, state: invitations)
            }
        }
    }

    // MARK: Mutations

    private func appendStop(_ stop: ItineraryStop, toDay dayIndex: Int) {
        guard var itinerary = store.trip(tripID)?.itinerary,
              itinerary.days.indices.contains(dayIndex) else { return }
        itinerary.days[dayIndex].stops.append(stop)
        store.updateItinerary(itinerary, in: tripID)
    }

    private func replaceStop(_ stop: ItineraryStop, inDay dayIndex: Int) {
        guard var itinerary = store.trip(tripID)?.itinerary,
              itinerary.days.indices.contains(dayIndex),
              let stopIndex = itinerary.days[dayIndex].stops.firstIndex(where: { $0.id == stop.id }) else { return }
        // Keep the live note and thread: comments may have synced in while the editor was open.
        var stop = stop
        stop.creatorNote = itinerary.days[dayIndex].stops[stopIndex].creatorNote
        stop.comments = itinerary.days[dayIndex].stops[stopIndex].comments
        itinerary.days[dayIndex].stops[stopIndex] = stop
        store.updateItinerary(itinerary, in: tripID)
    }

    private func removeStop(_ stopID: ItineraryStop.ID, fromDay dayIndex: Int) {
        guard var itinerary = store.trip(tripID)?.itinerary,
              itinerary.days.indices.contains(dayIndex),
              let index = itinerary.days[dayIndex].stops.firstIndex(where: { $0.id == stopID }) else { return }
        let stop = itinerary.days[dayIndex].stops.remove(at: index)
        store.updateItinerary(itinerary, in: tripID)
        withAnimation(.snappy) {
            removedStop = (stop, itinerary.days[dayIndex].id, index)
        }
    }

    /// Puts the last swiped-away stop back in its day at its original position.
    private func undoRemoveStop() {
        guard let removed = removedStop,
              var itinerary = store.trip(tripID)?.itinerary,
              let dayIndex = itinerary.days.firstIndex(where: { $0.id == removed.dayID }) else {
            removedStop = nil
            return
        }
        let stops = itinerary.days[dayIndex].stops
        if !stops.contains(where: { $0.id == removed.stop.id }) {
            itinerary.days[dayIndex].stops.insert(removed.stop, at: min(removed.index, stops.count))
            store.updateItinerary(itinerary, in: tripID)
        }
        withAnimation(.snappy) { removedStop = nil }
    }

    private func addDay() {
        guard var itinerary = store.trip(tripID)?.itinerary else { return }
        itinerary.days.append(ItineraryDay())
        store.updateItinerary(itinerary, in: tripID)
        selectedDayIndex = itinerary.days.count - 1
    }

    private func removeDay(at index: Int) {
        guard var itinerary = store.trip(tripID)?.itinerary,
              itinerary.days.count > 1,
              itinerary.days.indices.contains(index) else { return }
        itinerary.days.remove(at: index)
        store.updateItinerary(itinerary, in: tripID)
        selectedDayIndex = min(selectedDayIndex, itinerary.days.count - 1)
    }

    private func saveBudget() {
        guard var itinerary = store.trip(tripID)?.itinerary,
              let amount = Double(budgetText.trimmingCharacters(in: .whitespaces)) else { return }
        itinerary.totalBudget = SplitEngine.roundToTwo(max(amount, 0))
        store.updateItinerary(itinerary, in: tripID)
    }
}

// MARK: - Stop details

/// One stop's details: the trip creator's "why this spot" note (editable by the
/// creator only) and a comment thread where tripmates can suggest changes. Reads
/// the stop live from the store so new comments appear as they sync.
struct ItineraryStopDetailView: View {
    @Environment(TripStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    let tripID: Trip.ID
    let stopID: ItineraryStop.ID
    let onSave: (ItineraryStop) -> Void

    @State private var noteDraft = ""
    @State private var commentText = ""
    @State private var isEditing = false
    @FocusState private var commentFieldFocused: Bool

    private var trip: Trip? { store.trip(tripID) }

    private var stop: ItineraryStop? {
        trip?.itinerary?.days.lazy.flatMap(\.stops).first { $0.id == stopID }
    }

    private var isCreator: Bool { trip.map { store.isCreator(of: $0) } ?? false }

    var body: some View {
        NavigationStack {
            ZStack {
                AppBackground()
                if let trip, let stop {
                    ScrollView {
                        VStack(spacing: Theme.Space.section) {
                            summaryCard(stop, currencyCode: trip.currencyCode)
                            noteCard(stop, trip: trip)
                            commentsCard(stop, trip: trip)
                        }
                        .padding()
                        .padding(.bottom, 24)
                    }
                    .sheet(isPresented: $isEditing) {
                        ItineraryStopEditorView(stop: stop, currencyCode: trip.currencyCode, locationHint: trip.location ?? trip.name) { updated in
                            onSave(updated)
                        }
                        .presentationDetents([.medium, .large])
                        .presentationDragIndicator(.visible)
                    }
                } else {
                    ContentUnavailableView("Stop removed", systemImage: "mappin.slash")
                }
            }
            .navigationTitle(stop?.name ?? "")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                }
                if stop != nil {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Edit") { isEditing = true }
                    }
                }
            }
            .onAppear { noteDraft = stop?.creatorNote ?? "" }
        }
    }

    private func summaryCard(_ stop: ItineraryStop, currencyCode: String) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: stop.kind.icon)
                .font(Theme.Typography.rowTitle)
                .foregroundStyle(.white)
                .frame(width: 40, height: 40)
                .background(stop.kind.tint, in: .circle)
                .accessibilityLabel(stop.kind.label)
            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: stop.name)
                    .font(.app(.headline, .bold))
                if let address = stop.address, !address.isEmpty {
                    Text(verbatim: address)
                        .font(Theme.Typography.metadata)
                        .foregroundStyle(.secondary)
                }
                HStack(spacing: 8) {
                    if let time = stop.time {
                        Label {
                            Text(verbatim: time.formatted(date: .omitted, time: .shortened))
                        } icon: {
                            Image(systemName: "clock")
                        }
                    }
                    if stop.cost > 0 {
                        Text(verbatim: money(stop.cost, currencyCode))
                            .monospacedDigit()
                    }
                }
                .font(.app(.caption, .semibold))
                .foregroundStyle(.secondary)
                if !stop.notes.isEmpty {
                    Text(verbatim: stop.notes)
                        .font(Theme.Typography.secondary)
                        .padding(.top, 4)
                }
                if let source = stop.communitySource {
                    Label("From \(source.guideTitle)", systemImage: "person.2")
                        .font(Theme.Typography.metadata)
                        .foregroundStyle(Theme.textSecondary)
                        .padding(.top, 4)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(Theme.Space.card)
        .frame(maxWidth: .infinity, alignment: .leading)
        .homePanel(cornerRadius: Theme.cardRadius)
    }

    @ViewBuilder
    private func noteCard(_ stop: ItineraryStop, trip: Trip) -> some View {
        TripCard(title: "Why this spot", icon: "text.bubble.fill") {
            if isCreator {
                TextField("Tell your tripmates why you picked this place…", text: $noteDraft, axis: .vertical)
                    .lineLimit(3...8)
                    .font(Theme.Typography.secondary)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 12)
                    .background(Theme.fieldBackground, in: .rect(cornerRadius: 12))
                let trimmed = noteDraft.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmed != stop.creatorNote {
                    Button {
                        store.setCreatorNote(trimmed, forStop: stop.id, in: tripID)
                        noteDraft = trimmed
                    } label: {
                        Text("Save note")
                            .font(Theme.Typography.rowTitle)
                            .foregroundStyle(Theme.onAccent)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 11)
                    }
                    .buttonStyle(.plain)
                    .actionFill(tint: Theme.accent)
                }
            } else if stop.creatorNote.isEmpty {
                Text("The trip creator hasn't added a note for this stop yet.")
                    .font(Theme.Typography.secondary)
                    .foregroundStyle(.secondary)
            } else {
                VStack(alignment: .leading, spacing: 6) {
                    if let creator = trip.members.first(where: { $0.id == trip.creatorID }) {
                        HStack(spacing: 8) {
                            avatar(creator, size: 24)
                            Text(verbatim: creator.name)
                                .font(.app(.caption, .semibold))
                        }
                    }
                    Text(verbatim: stop.creatorNote)
                        .font(Theme.Typography.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
    }

    private func commentsCard(_ stop: ItineraryStop, trip: Trip) -> some View {
        let comments = stop.comments
        let canSend = !commentText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        return TripCard(title: "Comments (\(comments.count))", icon: "bubble.left.and.bubble.right.fill") {
            if comments.isEmpty {
                Text("Suggest a change or share your thoughts on this stop.")
                    .font(Theme.Typography.secondary)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .multilineTextAlignment(.center)
                    .padding(.vertical, 8)
            } else {
                ForEach(comments) { comment in
                    commentRow(comment, stopID: stop.id, trip: trip)
                    if comment.id != comments.last?.id {
                        Divider()
                    }
                }
            }

            Divider()

            HStack(spacing: 10) {
                TextField("Add a comment…", text: $commentText, axis: .vertical)
                    .lineLimit(1...4)
                    .font(Theme.Typography.secondary)
                    .focused($commentFieldFocused)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .background(Theme.fieldBackground, in: .rect(cornerRadius: 12))

                Button {
                    addComment(to: stop.id)
                } label: {
                    Image(systemName: "arrow.up.circle.fill")
                        .font(.app(size: 32))
                        .foregroundStyle(Theme.accent)
                }
                .buttonStyle(.plain)
                .disabled(!canSend)
                .opacity(canSend ? 1 : 0.4)
                .accessibilityLabel("Send comment")
            }
        }
    }

    private func commentRow(_ comment: ExpenseComment, stopID: ItineraryStop.ID, trip: Trip) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                if let member = trip.members.first(where: { $0.id == comment.authorID }) {
                    avatar(member, size: 24)
                }
                Text(LocalizedStringKey(comment.authorID == store.currentUser.id ? "You" : comment.authorName))
                    .font(.app(.caption, .semibold))
                Spacer()
                Text(comment.date.formatted(date: .abbreviated, time: .shortened))
                    .font(.app(.caption2))
                    .foregroundStyle(.tertiary)

                if comment.authorID == store.currentUser.id || isCreator {
                    Button {
                        store.deleteStopComment(comment.id, fromStop: stopID, in: tripID)
                    } label: {
                        Image(systemName: "trash")
                            .font(.app(.caption2))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Delete comment")
                }
            }

            Text(verbatim: comment.text)
                .font(Theme.Typography.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.vertical, 4)
    }

    private func addComment(to stopID: ItineraryStop.ID) {
        let text = commentText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        store.addStopComment(text, toStop: stopID, in: tripID)
        commentText = ""
        commentFieldFocused = false
    }
}

// MARK: - Stop editor

/// Apple Maps autocomplete for planned stops, filtered to the kind of place being
/// added (any point of interest, attractions, or food) and biased toward the
/// itinerary's destination so results are local to the trip.
@MainActor
final class StopPlaceCompleter: NSObject, ObservableObject {
    @Published var suggestions: [MKLocalSearchCompletion] = []
    private let completer = MKLocalSearchCompleter()

    override init() {
        super.init()
        completer.delegate = self
        completer.resultTypes = .pointOfInterest
    }

    func setKind(_ kind: ItineraryStopKind) {
        switch kind {
        case .location:
            completer.pointOfInterestFilter = nil
        case .activity:
            completer.pointOfInterestFilter = MKPointOfInterestFilter(including: [
                .amusementPark, .aquarium, .beach, .campground, .fitnessCenter,
                .marina, .movieTheater, .museum, .nationalPark, .nightlife,
                .park, .stadium, .theater, .winery, .zoo,
            ])
        case .restaurant:
            completer.pointOfInterestFilter = MKPointOfInterestFilter(including: [
                .restaurant, .cafe, .bakery, .brewery, .winery, .foodMarket,
            ])
        }
        suggestions = []
    }

    /// Centers results around the trip's destination instead of the device location.
    func bias(to region: MKCoordinateRegion) { completer.region = region }

    func update(query: String) {
        let trimmed = query.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else {
            suggestions = []
            return
        }
        completer.queryFragment = trimmed
    }

    func clear() { suggestions = [] }
}

extension StopPlaceCompleter: MKLocalSearchCompleterDelegate {
    // Completer callbacks are delivered on the main thread, so it's safe to read results
    // and update published state directly via `assumeIsolated`.
    nonisolated func completerDidUpdateResults(_ completer: MKLocalSearchCompleter) {
        MainActor.assumeIsolated { suggestions = completer.results }
    }

    nonisolated func completer(_ completer: MKLocalSearchCompleter, didFailWithError error: Error) {
        MainActor.assumeIsolated { suggestions = [] }
    }
}

/// Add/edit form for one timeline stop: what kind it is, its name (with Apple Maps
/// place suggestions), an optional time of day, an estimated cost, and notes.
struct ItineraryStopEditorView: View {
    /// The stop being edited; `nil` when adding a new one.
    var stop: ItineraryStop? = nil
    let currencyCode: String
    /// The trip's destination, used to bias place suggestions to the area.
    var locationHint: String? = nil
    let onSave: (ItineraryStop) -> Void

    @Environment(\.dismiss) private var dismiss
    /// Draft name per kind, so typing a location doesn't leak into the
    /// thing-to-do or restaurant tabs — each keeps its own text.
    @State private var names: [ItineraryStopKind: String] = [:]
    @State private var kind: ItineraryStopKind = .location
    @State private var hasTime = false
    @State private var time = Calendar.current.date(bySettingHour: 9, minute: 0, second: 0, of: Date()) ?? Date()
    @State private var costText = ""
    @State private var notes = ""
    @State private var latitude: Double?
    @State private var longitude: Double?
    @State private var resolvedAddress: String?
    @State private var placeIdentifier: String?
    @State private var resolvedName: String?
    @State private var resolutionConfidence: Double?
    @State private var locationSource: ItineraryLocationSource?
    /// Whether the coordinate about to be saved was chosen by the traveler. Seeded from
    /// the stop being edited so re-saving it without touching the name keeps its
    /// provenance, and set when a suggestion is tapped here.
    @State private var isUserPlaced = false

    @StateObject private var placeCompleter = StopPlaceCompleter()
    @FocusState private var nameFocused: Bool
    @State private var isInitializing = true
    /// True while filling the field from a tapped suggestion, so `onChange` doesn't
    /// immediately re-query and reopen the list.
    @State private var isSelectingPlace = false

    private var name: String { names[kind] ?? "" }

    private var nameBinding: Binding<String> {
        Binding(
            get: { names[kind] ?? "" },
            set: { names[kind] = $0 }
        )
    }

    private var visibleSuggestions: [MKLocalSearchCompletion] {
        Array(placeCompleter.suggestions.prefix(5))
    }

    private var canSave: Bool {
        !name.trimmingCharacters(in: .whitespaces).isEmpty
    }

    private var namePlaceholder: LocalizedStringKey {
        switch kind {
        case .location: "Place to visit (e.g. Senso-ji Temple)"
        case .activity: "Thing to do (e.g. TeamLab Planets)"
        case .restaurant: "Where to eat (e.g. Ichiran Ramen)"
        }
    }

    var body: some View {
        NavigationStack {
            ZStack {
                AppBackground()

                ScrollView {
                    VStack(spacing: Theme.Space.section) {
                        TripCard(title: "What is it?", icon: "square.grid.2x2.fill") {
                            Picker("Kind", selection: $kind) {
                                ForEach(ItineraryStopKind.allCases) { kind in
                                    Text(kind.label).tag(kind)
                                }
                            }
                            .pickerStyle(.segmented)

                            HStack(spacing: 10) {
                                Image(systemName: kind.icon)
                                    .foregroundStyle(kind.tint)
                                TextField(namePlaceholder, text: nameBinding)
                                    .font(.app(.body, .semibold))
                                    .focused($nameFocused)
                                    .autocorrectionDisabled()
                                if !name.isEmpty {
                                    Button {
                                        names[kind] = ""
                                        placeCompleter.clear()
                                    } label: {
                                        Image(systemName: "xmark.circle.fill")
                                            .foregroundStyle(.secondary)
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                            .padding(.horizontal, 14)
                            .padding(.vertical, 12)
                            .background(Theme.fieldBackground, in: .rect(cornerRadius: 12))

                            if nameFocused && !visibleSuggestions.isEmpty {
                                VStack(spacing: 0) {
                                    ForEach(Array(visibleSuggestions.enumerated()), id: \.offset) { index, suggestion in
                                        Button { select(suggestion) } label: {
                                            HStack(spacing: 10) {
                                                Image(systemName: kind.icon)
                                                    .font(.app(.footnote))
                                                    .foregroundStyle(kind.tint)
                                                    .frame(width: 22)
                                                VStack(alignment: .leading, spacing: 1) {
                                                    Text(verbatim: suggestion.title)
                                                        .font(Theme.Typography.secondary)
                                                        .foregroundStyle(.primary)
                                                    if !suggestion.subtitle.isEmpty {
                                                        Text(verbatim: suggestion.subtitle)
                                                            .font(Theme.Typography.metadata)
                                                            .foregroundStyle(.secondary)
                                                            .lineLimit(1)
                                                    }
                                                }
                                                Spacer(minLength: 0)
                                            }
                                            .frame(maxWidth: .infinity, alignment: .leading)
                                            .padding(.horizontal, 12)
                                            .padding(.vertical, 10)
                                            .contentShape(.rect)
                                        }
                                        .buttonStyle(.plain)
                                        if index < visibleSuggestions.count - 1 { Divider() }
                                    }
                                }
                                .background(Theme.fieldBackground, in: .rect(cornerRadius: 12))
                            }
                        }

                        TripCard(title: "When?", icon: "clock.fill") {
                            Toggle("Set a time", isOn: $hasTime.animation(.snappy))
                                .font(.app(.subheadline, .medium))
                                .tint(Theme.accent)
                            if hasTime {
                                DatePicker("Time", selection: $time, displayedComponents: .hourAndMinute)
                                    .font(Theme.Typography.secondary)
                            }
                        }

                        TripCard(title: "Estimated cost", icon: "wallet.bifold.fill") {
                            HStack(spacing: 2) {
                                Text(verbatim: currencySymbol(currencyCode)).foregroundStyle(.secondary)
                                TextField("0.00", text: $costText)
                                    .keyboardType(.decimalPad)
                            }
                            .font(Theme.Typography.amount)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 12)
                            .background(Theme.fieldBackground, in: .rect(cornerRadius: 12))
                        }

                        TripCard(title: "Notes", icon: "note.text") {
                            TextField("Anything to remember (tickets, reservations…)", text: $notes, axis: .vertical)
                                .lineLimit(2...5)
                                .font(Theme.Typography.secondary)
                                .padding(.horizontal, 14)
                                .padding(.vertical, 12)
                                .background(Theme.fieldBackground, in: .rect(cornerRadius: 12))
                        }
                    }
                    .padding()
                }
            }
            .navigationTitle(stop == nil ? "Add to plan" : "Edit stop")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") { save() }
                        .fontWeight(.semibold)
                        .disabled(!canSave)
                }
            }
            .onAppear {
                if let stop {
                    kind = stop.kind
                    names[stop.kind] = stop.name
                    if let stopTime = stop.time {
                        hasTime = true
                        time = stopTime
                    }
                    costText = stop.cost > 0 ? String(format: "%.2f", stop.cost) : ""
                    notes = stop.notes
                    latitude = stop.latitude
                    longitude = stop.longitude
                    resolvedAddress = stop.address
                    placeIdentifier = stop.placeIdentifier
                    resolvedName = stop.resolvedName
                    resolutionConfidence = stop.resolutionConfidence
                    locationSource = stop.locationSource
                    isUserPlaced = stop.isUserPlaced
                }
                Task { @MainActor in
                    await Task.yield()
                    isInitializing = false
                }
            }
            .task {
                placeCompleter.setKind(kind)
                await biasToDestination()
            }
            .onChange(of: kind) { _, newKind in
                placeCompleter.setKind(newKind)
                guard !isInitializing else { return }
                clearResolvedLocation()
                placeCompleter.update(query: names[newKind] ?? "")
            }
            .onChange(of: names) {
                guard !isInitializing else { return }
                if isSelectingPlace {
                    isSelectingPlace = false
                    return
                }
                clearResolvedLocation()
                placeCompleter.update(query: name)
            }
        }
    }

    private func select(_ suggestion: MKLocalSearchCompletion) {
        isSelectingPlace = true
        names[kind] = suggestion.title
        placeCompleter.clear()
        nameFocused = false
        Task { await resolve(suggestion) }
    }

    private func clearResolvedLocation() {
        latitude = nil
        longitude = nil
        resolvedAddress = nil
        placeIdentifier = nil
        resolvedName = nil
        resolutionConfidence = nil
        locationSource = nil
        isUserPlaced = false
    }

    private func resolve(_ suggestion: MKLocalSearchCompletion) async {
        let request = MKLocalSearch.Request(completion: suggestion)
        let result = await MapLookupPacer.shared.perform {
            try await MKLocalSearch(request: request).start().mapItems.first
        }
        guard let result, case .success(let item) = result, let item,
              names[kind] == suggestion.title else { return }
        latitude = item.location.coordinate.latitude
        longitude = item.location.coordinate.longitude
        resolvedAddress = item.address?.fullAddress
        placeIdentifier = item.identifier?.rawValue
        resolvedName = item.name
        resolutionConfidence = 1
        locationSource = .userSelected
        isUserPlaced = true
    }

    /// Geocodes the trip's destination once so suggestions rank places there rather
    /// than around the device's current location.
    private func biasToDestination() async {
        guard let locationHint, !locationHint.trimmingCharacters(in: .whitespaces).isEmpty else { return }
        guard let destination = await DestinationResolver.shared.resolve(locationHint) else { return }
        placeCompleter.bias(to: MKCoordinateRegion(
            center: destination.coordinate,
            span: MKCoordinateSpan(latitudeDelta: 1, longitudeDelta: 1)
        ))
    }

    private func save() {
        let savedName = name.trimmingCharacters(in: .whitespaces)
        let keepsAIHints = !isUserPlaced && savedName == stop?.name && kind == stop?.kind
        let saved = ItineraryStop(
            id: stop?.id ?? UUID(),
            name: savedName,
            kind: kind,
            time: hasTime ? time : nil,
            notes: notes.trimmingCharacters(in: .whitespacesAndNewlines),
            cost: SplitEngine.roundToTwo(max(Double(costText) ?? 0, 0)),
            latitude: latitude,
            longitude: longitude,
            address: resolvedAddress,
            area: stop?.area,
            placeIdentifier: placeIdentifier,
            resolvedName: resolvedName,
            resolutionConfidence: resolutionConfidence,
            locationSource: locationSource,
            resolutionVersion: locationSource == nil ? stop?.resolutionVersion : 3,
            aiCanonicalName: keepsAIHints ? stop?.aiCanonicalName : nil,
            aiAreaHint: keepsAIHints ? stop?.aiAreaHint : nil,
            aiAddressHint: keepsAIHints ? stop?.aiAddressHint : nil,
            aiAliases: keepsAIHints ? stop?.aiAliases ?? [] : [],
            aiHintConfidence: keepsAIHints ? stop?.aiHintConfidence : nil,
            isUserPlaced: isUserPlaced && latitude != nil,
            communitySource: stop?.communitySource,
            creatorNote: stop?.creatorNote ?? "",
            comments: stop?.comments ?? []
        )
        onSave(saved)
        dismiss()
    }
}
