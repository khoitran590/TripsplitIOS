import SwiftUI

/// A snapshot of where a copied stop came from. It stays readable even if the
/// author renames or removes the original guide.
nonisolated struct CommunityStopSource: Codable, Equatable {
    let guideID: UUID
    let stopID: UUID
    let guideTitle: String
}

struct CommunityStopCandidate: Identifiable {
    let item: TravelPlanItem
    let kind: ItineraryStopKind
    let source: CommunityStopSource
    let area: String

    var id: UUID { item.id }

    func makeStop() -> ItineraryStop {
        item.itineraryStop(kind: kind, area: area, communitySource: source)
    }

    func matches(_ stop: ItineraryStop, tripLocation: String?) -> Bool {
        if stop.communitySource?.guideID == source.guideID && stop.communitySource?.stopID == source.stopID {
            return true
        }
        if let incomingID = item.placeIdentifier, !incomingID.isEmpty,
           let existingID = stop.placeIdentifier, !existingID.isEmpty {
            return incomingID == existingID
        }
        guard item.name.compare(stop.name, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame else {
            return false
        }
        if let address = item.address, !address.isEmpty, let existingAddress = stop.address, !existingAddress.isEmpty {
            return address.compare(existingAddress, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame
        }
        guard let existingArea = stop.area ?? tripLocation else { return false }
        let city = area.split(separator: ",").first.map(String.init) ?? area
        return existingArea.localizedCaseInsensitiveCompare(area) == .orderedSame
            || existingArea.localizedCaseInsensitiveCompare(city) == .orderedSame
    }
}

extension CommunityTripGuide {
    var stopCandidates: [CommunityStopCandidate] {
        let destination = destination
        let area = "\(city), \(country)"
        func candidates(_ items: [TravelPlanItem], kind: ItineraryStopKind) -> [CommunityStopCandidate] {
            items.map { item in
                CommunityStopCandidate(
                    item: item,
                    kind: kind,
                    source: CommunityStopSource(guideID: id, stopID: item.id, guideTitle: title),
                    area: area
                )
            }
        }
        return candidates(destination.places, kind: .location) + candidates(destination.restaurants, kind: .restaurant)
    }
}

extension TripStore {
    func toggleSavedGuide(_ id: String) {
        var ids = userProfile.savedDestinationIDs
        if let index = ids.firstIndex(of: id) {
            ids.remove(at: index)
        } else {
            ids.append(id)
        }
        updateSavedPlaces(destinationIDs: ids)
    }

    struct CommunityImport {
        let added: [ItineraryStop]
        let duplicates: Int
        let missingEstimates: Int
        let dayNumber: Int
    }

    /// Re-read the live itinerary by day ID so edits made while the picker was
    /// open are included and a removed day can never redirect the import.
    func importCommunityStops(
        _ candidates: [CommunityStopCandidate], into tripID: Trip.ID, dayID: ItineraryDay.ID
    ) -> CommunityImport? {
        guard let trip = trip(tripID), var itinerary = trip.itinerary,
              let index = itinerary.days.firstIndex(where: { $0.id == dayID }) else { return nil }
        var added: [ItineraryStop] = []
        var duplicates = 0
        var missingEstimates = 0
        for candidate in candidates {
            if itinerary.days[index].stops.contains(where: { candidate.matches($0, tripLocation: trip.location) }) {
                duplicates += 1
                continue
            }
            var stop = candidate.makeStop()
            if let converted = cachedConversion(stop.cost, from: "USD", to: trip.currencyCode) {
                stop.cost = SplitEngine.roundToTwo(converted)
            } else {
                if stop.cost > 0 { missingEstimates += 1 }
                stop.cost = 0
            }
            itinerary.days[index].stops.append(stop)
            added.append(stop)
        }
        if !added.isEmpty { updateItinerary(itinerary, in: tripID) }
        return CommunityImport(added: added, duplicates: duplicates, missingEstimates: missingEstimates, dayNumber: index + 1)
    }
}

@Observable
final class CommunityGuideCatalog {
    struct Request: Equatable {
        let text: String
        let accessToken: String?
        var filters = CommunityTripsRepository.Filters()
        var authorID: UUID?
    }

    private(set) var request: Request?
    private(set) var guides: [CommunityTripGuide] = []
    private(set) var isLoading = false
    private(set) var failed = false
    private var cursor: CommunityTripsRepository.Cursor?
    private var generation = UUID()

    var hasMore: Bool { cursor != nil }

    func load(_ request: Request, using store: TripStore, more: Bool = false, debounce: Bool = false) async {
        if more {
            guard self.request == request, !isLoading, hasMore else { return }
        } else {
            self.request = request
            guides = []
            cursor = nil
        }
        let generation = UUID()
        self.generation = generation
        isLoading = true
        failed = false
        defer { if self.generation == generation { isLoading = false } }
        do {
            if debounce { try await Task.sleep(for: .milliseconds(250)) }
            let page: CommunityTripsRepository.Page
            if AppStoreDemoData.isEnabled {
                let guide = CommunityTripGuide.preview
                let matchesAuthor = request.authorID == nil || guide.authorID == request.authorID
                page = .init(guides: matchesAuthor && guide.matchesSearch(request.text) && request.filters.matches(guide) ? [guide] : [], next: nil)
            } else if let token = request.accessToken {
                let before = cursor
                page = try await store.withFreshTokenIfNeeded(initialToken: token) { token in
                    try await CommunityTripsRepository.shared.fetchPage(search: request.text, filters: request.filters,
                                                                         authorID: request.authorID,
                                                                         before: before, accessToken: token)
                }
            } else {
                page = try await CommunityTripsRepository.shared.fetchPage(search: request.text, filters: request.filters,
                                                                           authorID: request.authorID,
                                                                           before: cursor, accessToken: nil)
            }
            guard self.generation == generation, !Task.isCancelled else { return }
            let existing = Set(guides.map(\.id))
            guides += page.guides.filter { !existing.contains($0.id) }
            cursor = page.next
        } catch {
            guard self.generation == generation, !Task.isCancelled else { return }
            failed = true
        }
    }
}

struct CommunityGuideRow: View {
    let guide: CommunityTripGuide

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(verbatim: guide.title)
                .font(Theme.Typography.rowTitle)
                .foregroundStyle(.primary)
            Text(verbatim: "\(guide.city), \(guide.country)")
                .font(Theme.Typography.secondary)
                .foregroundStyle(Theme.textSecondary)
            if guide.days == 1 {
                Text("Community guide · 1 day")
                    .font(Theme.Typography.metadata)
                    .foregroundStyle(Theme.textSecondary)
            } else {
                Text("Community guide · \(guide.days) days")
                    .font(Theme.Typography.metadata)
                    .foregroundStyle(Theme.textSecondary)
            }
        }
        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
        .contentShape(.rect)
        .accessibilityElement(children: .combine)
    }
}

struct CommunityGuideBrowser<Row: View>: View {
    @Environment(TripStore.self) private var store
    @Environment(AuthStore.self) private var auth
    @State private var catalog = CommunityGuideCatalog()
    @State private var search: String
    let title: LocalizedStringKey
    @ViewBuilder var row: (CommunityTripGuide) -> Row

    init(title: LocalizedStringKey, search: String = "", @ViewBuilder row: @escaping (CommunityTripGuide) -> Row) {
        self.title = title
        _search = State(initialValue: search)
        self.row = row
    }

    private var request: CommunityGuideCatalog.Request {
        .init(text: search.trimmingCharacters(in: .whitespacesAndNewlines), accessToken: auth.session?.accessToken)
    }

    var body: some View {
        List {
            if catalog.request == request {
                ForEach(catalog.guides) { guide in row(guide) }
                if catalog.failed {
                    Button("Retry loading guides") { load(more: catalog.hasMore) }
                } else if catalog.isLoading {
                    ProgressView("Loading community guides…")
                } else if catalog.hasMore {
                    Button("Load more guides") { load(more: true) }
                } else if catalog.guides.isEmpty {
                    ContentUnavailableView(
                        "No community guides found",
                        systemImage: "magnifyingglass",
                        description: Text("Try a city, country, or guide title.")
                    )
                }
            } else {
                ProgressView("Loading community guides…")
            }
        }
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text: $search, placement: .navigationBarDrawer(displayMode: .always), prompt: "City, country, or guide title")
        .task(id: request) { await catalog.load(request, using: store, debounce: !request.text.isEmpty) }
    }

    private func load(more: Bool) {
        let request = request
        Task { await catalog.load(request, using: store, more: more) }
    }
}

struct CommunityStopPicker: View {
    @Environment(TripStore.self) private var store
    let guide: CommunityTripGuide
    let fixedTripID: Trip.ID?
    var onAdded: (Int) -> Void = { _ in }
    let onDone: () -> Void
    @State private var tripID: Trip.ID?
    @State private var dayID: ItineraryDay.ID?
    @State private var selected = Set<UUID>()
    @State private var result: TripStore.CommunityImport?
    @State private var showUnavailable = false

    init(guide: CommunityTripGuide, tripID: Trip.ID? = nil, dayID: ItineraryDay.ID? = nil,
         onAdded: @escaping (Int) -> Void = { _ in }, onDone: @escaping () -> Void) {
        self.guide = guide
        fixedTripID = tripID
        _tripID = State(initialValue: tripID)
        _dayID = State(initialValue: dayID)
        self.onAdded = onAdded
        self.onDone = onDone
    }

    private var trips: [Trip] { store.itineraryTrips.filter { $0.itinerary?.days.isEmpty == false } }
    private var trip: Trip? { tripID.flatMap(store.trip) }
    private var days: [ItineraryDay] { trip?.itinerary?.days ?? [] }
    private var chosenDay: ItineraryDay? { days.first { $0.id == dayID } }

    var body: some View {
        let candidates = guide.stopCandidates
        let duplicates = Set(candidates.filter(isOnChosenDay).map(\.id))
        let toAdd = candidates.filter { selected.contains($0.id) && !duplicates.contains($0.id) }
        List {
            if (fixedTripID != nil && trip == nil) || (fixedTripID == nil && trips.isEmpty) {
                ContentUnavailableView("No itinerary available", systemImage: "calendar",
                                       description: Text("Create an itinerary before adding community places."))
            } else {
                Section {
                    if fixedTripID == nil {
                        Picker("Trip", selection: $tripID) {
                            if tripID == nil { Text("Choose a trip").tag(nil as Trip.ID?) }
                            ForEach(trips) { trip in
                                Text(verbatim: trip.name).tag(Optional(trip.id))
                            }
                        }
                    }
                    Picker("Day", selection: $dayID) {
                        if chosenDay == nil { Text("Choose a day").tag(nil as ItineraryDay.ID?) }
                        ForEach(Array(days.enumerated()), id: \.element.id) { index, day in
                            dayLabel(index).tag(Optional(day.id))
                        }
                    }
                    .accessibilityIdentifier("community-import-day")
                    .disabled(days.isEmpty)
                }
                stopSection("Things to do", candidates: candidates.filter { $0.kind != .restaurant }, duplicates: duplicates)
                stopSection("Restaurants", candidates: candidates.filter { $0.kind == .restaurant }, duplicates: duplicates)
            }
        }
        .navigationTitle(guide.title)
        .navigationBarTitleDisplayMode(.inline)
        .safeAreaInset(edge: .bottom) {
            if chosenDay != nil {
                Button(toAdd.count == 1 ? "Add 1 stop" : "Add \(toAdd.count) stops") {
                    add(toAdd)
                }
                .buttonStyle(AppActionStyle())
                .accessibilityIdentifier("import-community-stops")
                .disabled(toAdd.isEmpty || result != nil)
                .padding(.horizontal, 20)
                .padding(.vertical, 10)
                .background(.regularMaterial)
            }
        }
        .onAppear {
            if tripID == nil { tripID = trips.first?.id }
            if dayID == nil { dayID = days.first?.id }
        }
        .onChange(of: tripID) { _, _ in
            dayID = days.first?.id
        }
        .alert("Places added", isPresented: Binding(
            get: { result != nil },
            set: { if !$0 { result = nil } }
        ), presenting: result) { _ in
            Button("Done", action: onDone)
        } message: { result in
            let names = result.added.map(\.name).formatted(.list(type: .and))
            Text("\(names) added to Day \(result.dayNumber).")
            if result.duplicates > 0 { Text("Places already on this day were skipped.") }
            if result.missingEstimates > 0 { Text("Some estimates were omitted because a currency rate was unavailable.") }
        }
        .alert("Couldn’t add places", isPresented: $showUnavailable) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("Choose an available itinerary day and select places that aren’t already on it.")
        }
    }

    private func dayLabel(_ index: Int) -> Text {
        if let start = trip?.startDate,
           let date = Calendar.current.date(byAdding: .day, value: index, to: start) {
            Text("Day \(index + 1) · \(date.formatted(.dateTime.month(.abbreviated).day()))")
        } else {
            Text("Day \(index + 1)")
        }
    }

    private func isOnChosenDay(_ candidate: CommunityStopCandidate) -> Bool {
        chosenDay?.stops.contains { candidate.matches($0, tripLocation: trip?.location) } == true
    }

    private func stopSection(_ title: LocalizedStringKey, candidates: [CommunityStopCandidate], duplicates: Set<UUID>) -> some View {
        Section(title) {
            ForEach(candidates) { candidate in
                let duplicate = duplicates.contains(candidate.id)
                let isSelected = selected.contains(candidate.id) && !duplicate
                Button {
                    if selected.contains(candidate.id) { selected.remove(candidate.id) }
                    else { selected.insert(candidate.id) }
                } label: {
                    HStack(alignment: .top, spacing: 12) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(verbatim: candidate.item.name)
                                .font(Theme.Typography.rowTitle)
                                .foregroundStyle(.primary)
                            if duplicate {
                                Text("Already on this day")
                                    .font(Theme.Typography.metadata)
                                    .foregroundStyle(Theme.textSecondary)
                            } else if !candidate.item.detail.isEmpty {
                                Text(verbatim: candidate.item.detail)
                                    .font(Theme.Typography.secondary)
                                    .foregroundStyle(Theme.textSecondary)
                            }
                        }
                        Spacer(minLength: 0)
                        Image(systemName: duplicate || isSelected ? "checkmark.circle.fill" : "circle")
                            .foregroundStyle(duplicate ? Theme.textSecondary : Theme.accent)
                            .accessibilityHidden(true)
                    }
                    .frame(minHeight: 44, alignment: .leading)
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .disabled(duplicate || chosenDay == nil)
                .accessibilityAddTraits(isSelected ? .isSelected : [])
            }
        }
    }

    private func add(_ candidates: [CommunityStopCandidate]) {
        guard result == nil, let tripID, let dayID,
              let imported = store.importCommunityStops(candidates, into: tripID, dayID: dayID),
              !imported.added.isEmpty else {
            showUnavailable = true
            return
        }
        selected = []
        result = imported
        onAdded(imported.dayNumber - 1)
    }
}
