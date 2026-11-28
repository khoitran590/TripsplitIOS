import SwiftUI
import Combine
import MapKit
import UIKit
import CoreLocation

private enum TripMapStyle: String, CaseIterable, Identifiable {
    case standard, muted, satellite
    var id: Self { self }
    var title: String { rawValue.capitalized }
    var icon: String {
        switch self {
        case .standard: "map"
        case .muted: "map.fill"
        case .satellite: "globe.americas.fill"
        }
    }
}

private enum SpendingDateFilter: String, CaseIterable, Identifiable {
    case all, today, week, month
    var id: Self { self }
    var title: String {
        switch self {
        case .all: "All dates"
        case .today: "Today"
        case .week: "Last 7 days"
        case .month: "Last 30 days"
        }
    }
    var cutoff: Date? {
        let calendar = Calendar.current
        switch self {
        case .all: return nil
        case .today: return calendar.startOfDay(for: Date())
        case .week: return calendar.date(byAdding: .day, value: -7, to: Date())
        case .month: return calendar.date(byAdding: .day, value: -30, to: Date())
        }
    }
}

private struct MapSearchCache: Codable {
    var query: String
    var places: [SavedMapPlace]
}

/// Memoizes decoded `@AppStorage` JSON blobs by raw `Data` equality so render passes
/// don't repeatedly run `JSONDecoder` + `Set` construction on every stop check.
@MainActor
private final class MapDecodedMemos {
    struct Entry<Value> {
        var data: Data?
        var value: Value
    }

    var recentSearches = Entry<[String]>(data: nil, value: [])
    var validatedStops = Entry<Set<String>>(data: nil, value: [])
    var confirmedStops = Entry<Set<String>>(data: nil, value: [])
    var correctedStops = Entry<Set<String>>(data: nil, value: [])
    var resolvedCache = Entry<[String: ResolvedItineraryLocation]>(data: nil, value: [:])

    func stringArray(for data: Data, entry: ReferenceWritableKeyPath<MapDecodedMemos, Entry<[String]>>) -> [String] {
        if self[keyPath: entry].data == data { return self[keyPath: entry].value }
        let decoded = (try? JSONDecoder().decode([String].self, from: data)) ?? []
        self[keyPath: entry] = Entry(data: data, value: decoded)
        return decoded
    }

    func stringSet(for data: Data, entry: ReferenceWritableKeyPath<MapDecodedMemos, Entry<Set<String>>>) -> Set<String> {
        if self[keyPath: entry].data == data { return self[keyPath: entry].value }
        let decoded = Set((try? JSONDecoder().decode([String].self, from: data)) ?? [])
        self[keyPath: entry] = Entry(data: data, value: decoded)
        return decoded
    }

    func resolvedLocations(for data: Data) -> [String: ResolvedItineraryLocation] {
        if resolvedCache.data == data { return resolvedCache.value }
        let decoded = (try? JSONDecoder().decode([String: ResolvedItineraryLocation].self, from: data)) ?? [:]
        resolvedCache = Entry(data: data, value: decoded)
        return decoded
    }
}

@MainActor
private final class MapSearchCompleter: NSObject, ObservableObject, MKLocalSearchCompleterDelegate {
    @Published private(set) var suggestions: [MKLocalSearchCompletion] = []
    private let completer = MKLocalSearchCompleter()

    override init() {
        super.init()
        completer.delegate = self
        completer.resultTypes = [.pointOfInterest, .address]
    }

    func update(query: String, region: MKCoordinateRegion?) {
        if let region {
            completer.region = region
            completer.regionPriority = .default
        }
        let value = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.isEmpty {
            completer.cancel()
            suggestions = []
        } else {
            completer.queryFragment = value
        }
    }

    func clear() {
        completer.cancel()
        suggestions = []
    }

    nonisolated func completerDidUpdateResults(_ completer: MKLocalSearchCompleter) {
        MainActor.assumeIsolated { suggestions = Array(completer.results.prefix(5)) }
    }

    nonisolated func completer(_ completer: MKLocalSearchCompleter, didFailWithError error: Error) {
        MainActor.assumeIsolated { suggestions = [] }
    }
}


/// The map screen, Wanderlog-style: a full-bleed map with floating category chips,
/// an "Exploring:" pill + "Search this area" button while a category is active, and
/// a compact place card at the bottom for the selected pin. Also renders places the
/// user tapped inside a curated Explore trip via `ExploreMapModel`.
struct MapScreen: View {
    @Environment(ExploreMapModel.self) private var mapModel
    @Binding var selectedTab: DockTab
    let isActive: Bool

    @State private var position: MapCameraPosition = .region(
        MKCoordinateRegion(
            center: CLLocationCoordinate2D(latitude: 37.7749, longitude: -122.4194),
            span: MKCoordinateSpan(latitudeDelta: 0.1, longitudeDelta: 0.1)
        )
    )
    /// The most recent visible region, captured as the camera settles, so category
    /// searches and "Search this area" cover what the user is actually looking at.
    @State private var visibleRegion: MKCoordinateRegion?
    @State private var userHasMovedMap = false
    @State private var isApplyingCameraUpdate = false
    @State private var hasObservedInitialCamera = false
    @State private var cameraUpdateRevision = 0

    @State private var activeCategory: MapCategory?
    @State private var places: [MapPlace] = []
    @State private var selectedPlaceID: String?
    @State private var isSearching = false
    /// Shown after the camera moves away from the last searched region.
    @State private var showsSearchThisArea = false
    @State private var detailPlace: MapPlace?
    /// Presents the full-detail sheet for the curated focus place.
    @State private var showsFocusDetail = false
    @State private var lastCenteredCoordinateKey: String?
    @State private var searchQuery = ""
    @FocusState private var isSearchFocused: Bool
    @State private var searchFeedback: String?
    @State private var showsSavedPlaces = false
    @State private var showsSavedList = false
    @State private var showsMapFilters = false
    /// Set from the filter sheet so the saved list opens once that sheet has dismissed.
    @State private var opensSavedListAfterFilters = false
    @State private var itineraryPlace: MapPlace?
    @State private var correctingStop: ItineraryStop?
    /// `nil` represents All trips.
    @State private var selectedTripID: Trip.ID?
    @State private var mapRefreshRevision = 0
    @State private var tripDestinations: [TripDestinationPin] = []
    @State private var resolvedStopPreviews: [ItineraryStop.ID: ItineraryStop] = [:]
    @State private var showsSpending = false
    @State private var spendingPayerID: Person.ID?
    @State private var selectedItineraryDay = 0
    @State private var showsItineraryPath = true
    @State private var expenseDetail: ExpenseMapPin?
    @State private var hasInitializedTripSelection = false
    @State private var isResolvingItineraryLocations = false
    @State private var itineraryResolutionGeneration = UUID()
    /// Validation keys MapKit found no confident match for in this session. Every
    /// resolved pin changes the resolution key and restarts the task; without this,
    /// each restart re-searched every unmatched stop and exhausted MapKit's quota.
    /// "Retry missing locations" clears it; an edited stop gets a new key.
    @State private var unmatchedItineraryStopKeys: Set<String> = []
    @State private var showsTripPlaces = true
    @State private var showsFeedPlaces = false
    @State private var feedPins: [FeedMapPin] = []
    @State private var isLoadingFeedPlaces = false
    @State private var optimizedStopIDs: [ItineraryStop.ID] = []
    @State private var routeFeedback: LocalizedStringKey?
    @State private var openNowOnly = false
    @State private var mapStyle: TripMapStyle = .standard
    @State private var locationManager = MapLocationManager()
    @State private var expenseDraft: MapExpenseDraft?
    @State private var spendingDateFilter: SpendingDateFilter = .all
    @State private var curatedCompanionPlaces: [MapPlace] = []
    @State private var activePlaceSearchTask: Task<Void, Never>?
    @StateObject private var searchCompleter = MapSearchCompleter()
    @State private var detailedRouteCoordinates: [CLLocationCoordinate2D] = []
    @State private var detailedRouteCache: [String: [CLLocationCoordinate2D]] = [:]
    @State private var isLoadingDetailedRoute = false
    @State private var isTripDrawerExpanded = false
    @State private var decodedMemos = MapDecodedMemos()
    @AppStorage("mapRecentSearches") private var recentSearchesData = Data()
    @AppStorage("mapLastSearchCache") private var lastSearchCacheData = Data()
    @AppStorage("mapValidatedItineraryStops") private var validatedItineraryStopsData = Data()
    @AppStorage("mapResolvedItineraryCacheV5") private var resolvedItineraryCacheData = Data()
    // Local-only, opaque review keys measure the confirmation/correction ratio without
    // uploading itinerary names, addresses, or coordinates as analytics.
    @AppStorage("mapConfirmedAutomaticStopsV1") private var confirmedAutomaticStopsData = Data()
    @AppStorage("mapCorrectedAutomaticStopsV1") private var correctedAutomaticStopsData = Data()

    /// `MapPlace.saveKey`s the user bookmarked from the place card, cloud-backed on
    /// the profile so they survive reinstalls.
    @Environment(TripStore.self) private var store

    private var selectedPlace: MapPlace? {
        (visiblePlaces + sharedTripPlaces + curatedCompanionPlaces).first { $0.id == selectedPlaceID }
    }

    private var savedLayerPlaces: [MapPlace] {
        var snapshots = store.userProfile.savedMapPlaces
        let richKeys = Set(snapshots.map(\.key))
        snapshots += store.userProfile.savedPlaceKeys.compactMap { key in
            richKeys.contains(key) ? nil : SavedMapPlace(legacyKey: key)
        }
        return snapshots.map { saved in
            MapPlace(saved: saved)
        }
    }

    private var visiblePlaces: [MapPlace] {
        guard showsSavedPlaces else { return places }
        let saved = savedLayerPlaces
        let savedKeys = Set(saved.map(\.saveKey))
        return saved + places.filter { !savedKeys.contains($0.saveKey) }
    }

    private var scopedTrips: [Trip] {
        selectedTripID.map { id in store.myTrips.filter { $0.id == id } } ?? store.myTrips
    }

    private var scopedMembers: [Person] {
        var seen: Set<Person.ID> = []
        return scopedTrips.flatMap(\.members).filter { seen.insert($0.id).inserted }
    }

    private var expensePins: [ExpenseMapPin] {
        guard showsSpending else { return [] }
        return scopedTrips.flatMap { trip in
            trip.expenses.compactMap { expense in
                guard let location = expense.location,
                      spendingPayerID == nil || expense.payerID == spendingPayerID,
                      spendingDateFilter.cutoff.map({ expense.date >= $0 }) ?? true else { return nil }
                return ExpenseMapPin(trip: trip, expense: expense, location: location)
            }
        }
    }

    private var selectedExpensePin: ExpenseMapPin? {
        expensePins.first { $0.id == selectedPlaceID }
    }

    private var selectedFeedPin: FeedMapPin? {
        feedPins.first { $0.id == selectedPlaceID }
    }

    private var sharedTripPlaces: [MapPlace] {
        guard showsTripPlaces else { return [] }
        return scopedTrips.flatMap(\.sharedMapPlaces).map { MapPlace(saved: $0) }
    }

    private var userLocationKey: String? {
        guard let coordinate = locationManager.coordinate else { return nil }
        return "\(coordinate.latitude),\(coordinate.longitude)"
    }

    private var selectedItinerary: Itinerary? {
        guard let selectedTripID else { return nil }
        return store.myTrips.first { $0.id == selectedTripID }?.itinerary
    }

    private var itineraryMapStops: [ItineraryDayMapStop] {
        return selectedDayStops.enumerated().compactMap { index, displayed in
            guard let coordinate = displayed.coordinate else { return nil }
            return ItineraryDayMapStop(stop: displayed, number: index + 1, coordinate: coordinate)
        }
    }

    private var clusteredVisiblePlaces: [MapPlaceCluster] {
        MapPlaceClusterer.clusters(for: visiblePlaces, in: visibleRegion)
    }

    private var selectedDayStops: [ItineraryStop] {
        guard let itinerary = selectedItinerary,
              itinerary.days.indices.contains(selectedItineraryDay) else { return [] }
        let stops = itinerary.days[selectedItineraryDay].sortedStops.map {
            ItineraryPinPreview.displayedStop($0, previews: resolvedStopPreviews)
        }
        return ItineraryRouteOptimizer.applying(optimizedStopIDs, to: stops)
    }

    private var routeInputKey: String {
        guard let itinerary = selectedItinerary,
              itinerary.days.indices.contains(selectedItineraryDay) else { return "none" }
        let stops = itinerary.days[selectedItineraryDay].sortedStops
        return "\(selectedTripID?.uuidString ?? "none")|\(selectedItineraryDay)|" + stops.map {
            "\($0.id)|\($0.latitude ?? 999)|\($0.longitude ?? 999)|\($0.time?.timeIntervalSince1970 ?? -1)"
        }.joined(separator: "|")
    }

    private var locatedStopCount: Int { selectedDayStops.filter { $0.coordinate != nil }.count }

    private var unreviewedAutomaticStop: ItineraryStop? {
        let confirmed = confirmedAutomaticStopKeys
        let corrected = correctedAutomaticStopKeys
        return selectedDayStops.first { stop in
            guard stop.locationSource == .automatic else { return false }
            let key = automaticReviewKey(for: stop)
            return !confirmed.contains(key) && !corrected.contains(key)
        }
    }

    private var automaticAccuracySummary: (reviewed: Int, percent: Int)? {
        let confirmed = confirmedAutomaticStopKeys.count
        let corrected = correctedAutomaticStopKeys.count
        let reviewed = confirmed + corrected
        guard reviewed >= 5 else { return nil }
        return (reviewed, Int((Double(confirmed) / Double(reviewed) * 100).rounded()))
    }

    private var itineraryResolutionKey: String {
        guard let selectedTripID,
              let trip = store.myTrips.first(where: { $0.id == selectedTripID }),
              let itinerary = trip.itinerary else { return "none" }
        let stops = itinerary.days.flatMap(\.stops).map { stop in
            "\(stop.id.uuidString):\(stop.name):\(stop.area ?? ""):\(stop.kind.rawValue):\(stop.isUserPlaced):\(stop.address ?? ""):\(stop.placeIdentifier ?? ""):\(stop.latitude ?? 999),\(stop.longitude ?? 999):\(stop.aiCanonicalName ?? ""):\(stop.aiAreaHint ?? ""):\(stop.aiAddressHint ?? ""):\(stop.aiAliases.joined(separator: ","))"
        }
        return "\(selectedTripID.uuidString)|\(trip.location ?? "")|\(trip.startDate?.timeIntervalSince1970 ?? 0)|\(trip.endDate?.timeIntervalSince1970 ?? 0)|\(itinerary.days.count)|\(stops.joined(separator: "|"))"
    }

    /// Includes visibility so leaving Map cancels geocoding/search work, while coming
    /// back re-runs it with the latest trip state.
    private var tripRefreshKey: String {
        "\(isActive)|\(mapRefreshRevision)|\(selectedTripID?.uuidString ?? "all")|\(store.myTrips.map { "\($0.id.uuidString):\($0.name):\($0.location ?? "")" }.joined(separator: "|"))"
    }

    private var activeItineraryResolutionKey: String {
        isActive ? "\(mapRefreshRevision)|\(itineraryResolutionKey)|day:\(selectedItineraryDay)" : "inactive"
    }

    /// A string that changes whenever the focus coordinate does, so `onChange` can
    /// recenter once the async POI search refines the city-center fallback.
    private var coordinateKey: String? {
        guard let c = mapModel.focus?.coordinate else { return nil }
        return "\(c.latitude),\(c.longitude)"
    }

    var body: some View {
        // Keep the expensive Map surface and its tile/rendering state alive after the
        // first visit. The parent tab container already hides and disables inactive tabs;
        // `isActive` below only controls network work.
        mapSurface
        .sheet(item: $detailPlace) { place in
            PlaceDetailSheet(
                place: place,
                isSaved: savedBinding(for: place),
                onAddToItinerary: { itineraryPlace = place }
            )
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
        }
        .sheet(isPresented: $showsMapFilters, onDismiss: {
            if opensSavedListAfterFilters {
                opensSavedListAfterFilters = false
                showsSavedList = true
            }
        }) {
            mapFiltersSheet
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
        }
        .sheet(isPresented: $showsSavedList) {
            SavedPlacesSheet(
                places: savedLayerPlaces,
                onSelect: showSavedPlace,
                onRemove: removeSavedPlace
            )
            .presentationDetents([.medium, .large])
            .presentationDragIndicator(.visible)
        }
        .sheet(item: $itineraryPlace) { place in
            AddPlaceToItinerarySheet(place: place)
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
        }
        .sheet(item: $correctingStop) { stop in
            ItineraryStopEditorView(
                stop: stop,
                currencyCode: selectedTripID.flatMap { store.trip($0) }?.currencyCode ?? "USD",
                locationHint: selectedTripID.flatMap { store.trip($0) }?.location
            ) { updated in
                replaceSelectedDayStop(updated)
            }
        }
        .sheet(item: $expenseDetail) { pin in
            NavigationStack {
                ExpenseDetailView(tripID: pin.trip.id, expense: pin.expense)
            }
        }
        .sheet(item: $expenseDraft) { draft in
            AddExpenseView(
                tripID: draft.tripID,
                prefillTitle: draft.place.name,
                prefillLocation: ExpenseLocation(
                    name: draft.place.name,
                    address: draft.place.addressText,
                    latitude: draft.place.coordinate.latitude,
                    longitude: draft.place.coordinate.longitude
                )
            )
        }
        .sheet(isPresented: $showsFocusDetail) {
            FocusDetailSheet { item, destination in
                mapModel.showOnMap(item, in: destination)
            }
            .presentationDetents([.medium, .large])
            .presentationDragIndicator(.visible)
        }
        .onChange(of: mapModel.navigateRequest) {
            if let saved = mapModel.takeRequestedSavedPlace() {
                showSavedPlace(MapPlace(saved: saved))
            } else {
                recenterOnFocus(force: true)
            }
        }
        .onChange(of: coordinateKey) { recenterOnFocus() }
        // A curated or saved-place tap can occur before the Map tab has been mounted for
        // the first time. `onChange` alone then has no prior value to compare; this task
        // runs once the active Map view exists, guaranteeing that the pin is centered.
        .task(id: mapModel.navigateRequest) {
            guard isActive else { return }
            if let saved = mapModel.takeRequestedSavedPlace() {
                await Task.yield()
                showSavedPlace(MapPlace(saved: saved))
                return
            }
            guard mapModel.focus != nil else { return }
            await Task.yield()
            recenterOnFocus(force: true)
            await resolveCuratedCompanionPlaces()
        }
        .task(id: tripRefreshKey) {
            guard isActive else { return }
            initializeTripSelectionIfNeeded()
            fitTripCamera()
            await refreshTripDestinations()
        }
        .task(id: "\(tripRefreshKey)|feed:\(showsFeedPlaces)") {
            guard isActive else { return }
            await refreshFeedPins()
        }
        .task(id: activeItineraryResolutionKey) {
            guard isActive else { return }
            resolvedStopPreviews = [:]
            fitTripCamera()
            await resolveMissingItineraryCoordinates()
        }
        .onChange(of: routeInputKey) {
            optimizedStopIDs = []
            detailedRouteCoordinates = []
            routeFeedback = nil
        }
        .task(id: isActive) {
            if isActive { restoreCachedSearchIfNeeded() }
        }
        .onChange(of: searchQuery) { _, query in
            guard isSearchFocused else { return }
            searchCompleter.update(query: query, region: visibleRegion)
        }
        .onChange(of: isSearchFocused) { _, focused in
            if focused { searchCompleter.update(query: searchQuery, region: visibleRegion) }
            else { searchCompleter.clear() }
        }
        .onChange(of: userLocationKey) {
            guard let coordinate = locationManager.coordinate else { return }
            userHasMovedMap = false
            applyCamera(MKCoordinateRegion(
                center: coordinate,
                span: MKCoordinateSpan(latitudeDelta: 0.025, longitudeDelta: 0.025)
            ))
        }
    }

    private var mapSurface: some View {
        Map(position: $position, selection: $selectedPlaceID) {
            ForEach(clusteredVisiblePlaces) { cluster in
                if cluster.places.count == 1, let place = cluster.places.first {
                    Annotation(place.name, coordinate: place.coordinate) {
                        CategoryPin(
                            icon: place.category.icon,
                            isSelected: place.id == selectedPlaceID
                        )
                    }
                    .tag(place.id)
                } else {
                    Annotation("\(cluster.places.count) places", coordinate: cluster.coordinate) {
                        Button {
                            userHasMovedMap = false
                            fitCamera(to: cluster.places.map(\.coordinate), force: true)
                        } label: {
                            Text(verbatim: "\(cluster.places.count)")
                                .font(.app(.caption, .bold))
                                .foregroundStyle(.white)
                                .frame(width: 38, height: 38)
                                .background(.indigo, in: .circle)
                                .overlay(Circle().strokeBorder(.white, lineWidth: 2.5))
                                .shadow(color: .black.opacity(0.2), radius: 3, y: 2)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(Text("Zoom into \(cluster.places.count) places"))
                    }
                }
            }
            ForEach(sharedTripPlaces) { place in
                Annotation(place.name, coordinate: place.coordinate) {
                    CategoryPin(icon: "person.2.fill", isSelected: place.id == selectedPlaceID)
                }
                .tag(place.id)
            }
            ForEach(curatedCompanionPlaces) { place in
                Annotation(place.name, coordinate: place.coordinate) {
                    CategoryPin(icon: place.category.icon, isSelected: place.id == selectedPlaceID)
                }
                .tag(place.id)
            }
            ForEach(tripDestinations) { destination in
                Marker(destination.tripName, systemImage: "suitcase.rolling.fill", coordinate: destination.coordinate)
                    .tint(.indigo)
            }
            ForEach(expensePins) { pin in
                Annotation(pin.expense.title, coordinate: pin.coordinate) {
                    ExpenseMapMarker(
                        amount: pin.expense.amount,
                        currencyCode: pin.trip.currencyCode,
                        isSelected: pin.id == selectedPlaceID
                    )
                }
                .tag(pin.id)
            }
            ForEach(feedPins) { pin in
                Annotation(pin.post.locationName ?? "Trip post", coordinate: pin.coordinate) {
                    Image(systemName: "photo.on.rectangle.angled")
                        .font(.app(size: 14, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 34, height: 34)
                        .background(.teal, in: .circle)
                        .overlay(Circle().strokeBorder(.white, lineWidth: 2.5))
                        .shadow(color: .black.opacity(0.25), radius: 3, y: 2)
                }
                .tag(pin.id)
            }
            UserAnnotation()
            if showsItineraryPath, detailedRouteCoordinates.count > 1 {
                MapPolyline(coordinates: detailedRouteCoordinates)
                    .stroke(.indigo, style: StrokeStyle(lineWidth: 5, lineCap: .round, lineJoin: .round))
            } else if showsItineraryPath, itineraryMapStops.count > 1 {
                MapPolyline(coordinates: itineraryMapStops.map(\.coordinate))
                    .stroke(.indigo.opacity(0.8), style: StrokeStyle(
                        lineWidth: 3,
                        lineCap: .round,
                        lineJoin: .round,
                        dash: [7, 6]
                    ))
            }
            ForEach(itineraryMapStops) { item in
                Annotation(item.stop.name, coordinate: item.coordinate) {
                    NumberedItineraryPin(
                        number: item.number,
                        kind: item.stop.kind,
                        quality: item.stop.mapLocationQuality
                    )
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(Text("Stop \(item.number): \(item.stop.name)"))
                    .accessibilityIdentifier("map-itinerary-pin-\(item.stop.id.uuidString)")
                }
            }
            if let focus = mapModel.focus {
                Marker(focus.title, coordinate: focus.coordinate)
                    .tint(Color.accentColor)
            }
        }
        .mapStyle(mapStyle == .satellite ? .imagery : .standard(elevation: .flat, emphasis: mapStyle == .muted ? .muted : .automatic))
        .ignoresSafeArea(edges: .bottom)
        .onMapCameraChange(frequency: .onEnd) { context in
            visibleRegion = context.region
            let wasProgrammatic = isApplyingCameraUpdate
            isApplyingCameraUpdate = false
            if hasObservedInitialCamera, !wasProgrammatic {
                userHasMovedMap = true
            }
            hasObservedInitialCamera = true
            if activeCategory != nil, !isSearching, !places.isEmpty, !showsSearchThisArea {
                showsSearchThisArea = true
            }
        }
        .safeAreaInset(edge: .top, spacing: 0) {
            VStack(spacing: 8) {
                topControls
                    .animation(.spring(response: 0.35, dampingFraction: 0.85), value: activeCategory)
                    .animation(.easeInOut(duration: 0.2), value: showsSearchThisArea)
                if !isSearchFocused && mapModel.focus == nil && searchQuery.isEmpty && activeCategory == nil {
                    OneTimeTipBanner(
                        key: "tripsplit.mapTip.v1",
                        icon: "map.fill",
                        message: "See saved places, trip itinerary stops, and where your group spent money on the map."
                    )
                    .padding(.horizontal, 14)
                }
            }
        }
        .overlay(alignment: .trailing) {
            VStack(spacing: 10) {
                if userHasMovedMap, selectedTripID != nil, mapModel.focus == nil {
                    Button {
                        userHasMovedMap = false
                        fitTripCamera(force: true)
                    } label: {
                        Image(systemName: "scope")
                            .font(.app(.body, .semibold))
                            .frame(width: 44, height: 44)
                    }
                    .buttonStyle(.plain)
                    .mapControlSurface(in: .circle)
                    .accessibilityLabel("Recenter trip")
                }
                Button {
                    locationManager.locate()
                } label: {
                    Image(systemName: "location")
                        .font(.app(.body, .semibold))
                        .foregroundStyle(Theme.accent)
                        .frame(width: 44, height: 44)
                }
                .buttonStyle(.plain)
                .mapControlSurface(in: .circle)
                .accessibilityLabel("Near me")
            }
            .padding(.trailing, 14)
            .offset(y: 55)
        }
        .overlay(alignment: .bottom) {
            bottomCard
                .animation(.spring(response: 0.35, dampingFraction: 0.85), value: selectedPlaceID)
                .animation(.spring(response: 0.35, dampingFraction: 0.85), value: mapModel.focus != nil)
        }
        .overlay {
            if selectedTripID == nil, places.isEmpty, tripDestinations.isEmpty, sharedTripPlaces.isEmpty,
               mapModel.focus == nil, activeCategory == nil {
                coldStartCard
            }
        }
        .onAppear { recenterOnFocus(force: true, animated: false) }
    }

    // MARK: Floating top controls

    private var coldStartCard: some View {
        VStack(spacing: 10) {
            Image(systemName: "map.fill")
                .font(.app(.title2))
                .foregroundStyle(.tint)
            Text("Where should we explore?")
                .font(.app(.headline, .semibold))
            Text("Jump to a trip, search a city, or find places around you.")
                .font(.app(.caption))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            HStack(spacing: 8) {
                if let trip = store.myTrips.first {
                    Button("Jump to \(trip.name)") { selectTrip(trip.id) }
                        .buttonStyle(.borderedProminent)
                }
                Button("Near me") { locationManager.locate() }
                    .buttonStyle(.bordered)
            }
            .controlSize(.small)
        }
        .padding(18)
        .frame(maxWidth: 310)
        .glassEffect(.regular, in: .rect(cornerRadius: 22))
        .padding()
    }

    /// Back pill (when arriving from Explore), the "Exploring:" pill, the category
    /// chip rail, and the "Search this area" button — all floating over the map.
    private var topControls: some View {
        VStack(spacing: 10) {
            if mapModel.focus != nil || (selectedTripID != nil && selectedItinerary != nil) {
            HStack {
                if mapModel.focus != nil {
                    Button {
                        let destinationTab = mapModel.originTab
                        mapModel.clearFocus()
                        var transaction = SwiftUI.Transaction()
                        transaction.disablesAnimations = true
                        withTransaction(transaction) {
                            selectedTab = destinationTab
                        }
                    } label: {
                        Image(systemName: "chevron.left")
                            .font(.app(size: 15, weight: .semibold))
                            .frame(width: 38, height: 38)
                    }
                    .buttonStyle(.plain)
                    .mapControlSurface(in: .circle)
                }
                Spacer()

                if let selectedTripID, selectedItinerary != nil {
                    Button {
                        mapModel.openItineraryInExplore(selectedTripID)
                        var transaction = SwiftUI.Transaction()
                        transaction.disablesAnimations = true
                        withTransaction(transaction) {
                            selectedTab = .explore
                        }
                    } label: {
                        Label("Explore", systemImage: "arrow.up.forward.app")
                            .font(.app(.caption, .semibold))
                            .padding(.horizontal, 12)
                            .frame(height: 38)
                    }
                    .buttonStyle(.plain)
                    .mapControlSurface(in: .capsule)
                    .accessibilityLabel(Text("Open \(selectedTripName) in Explore"))
                }
            }
            .overlay {
                if let focus = mapModel.focus {
                    Text("Exploring: \(focus.destination.city)")
                        .font(.app(.subheadline, .semibold))
                        .padding(.horizontal, 14)
                        .padding(.vertical, 9)
                        .mapControlSurface(in: .capsule, interactive: false)
                }
            }
            }

            searchBar

            if isSearchFocused, !searchCompleter.suggestions.isEmpty {
                mapSearchSuggestions
            } else if isSearchFocused, searchQuery.isEmpty, !recentSearches.isEmpty {
                recentSearchChips
            }

            if activeCategory != nil {
                HStack {
                    Button {
                        openNowOnly.toggle()
                        startCategorySearch()
                    } label: {
                        Label("Open now", systemImage: "clock")
                            .mapChipLabel()
                    }
                    .buttonStyle(.plain)
                    .mapChipSurface(isSelected: openNowOnly)
                    .accessibilityAddTraits(openNowOnly ? .isSelected : [])
                    Spacer(minLength: 0)
                }
            } else {
                categoryChips
            }

            if showsSearchThisArea, activeCategory != nil {
                Button {
                    startCategorySearch()
                } label: {
                    // Inverted ink so it reads as the one call to action in both modes.
                    Label("Search this area", systemImage: "arrow.clockwise")
                        .font(.app(.subheadline, .semibold))
                        .foregroundStyle(Color(uiColor: .systemBackground))
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                        .background(Color.primary.opacity(0.9), in: .capsule)
                }
                .buttonStyle(.plain)
                .transition(.scale.combined(with: .opacity))
            }

            if isSearching {
                HStack(spacing: 8) {
                    ProgressView()
                    Text("Searching…")
                        .font(.app(.caption, .medium))
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .mapControlSurface(in: .capsule, interactive: false)
            }

            if let searchFeedback {
                Label(searchFeedback, systemImage: "wifi.exclamationmark")
                    .font(.app(.caption, .medium))
                    .foregroundStyle(Theme.negative)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 9)
                    .readableSurface(cornerRadius: 14)
                    .accessibilityElement(children: .combine)
            }
        }
        .padding(.horizontal)
        .padding(.top, 8)
        .padding(.bottom, 12)
    }

    private var categoryChips: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(MapCategory.discoveryCases) { category in
                    Button {
                        activeCategory = category
                        startCategorySearch()
                    } label: {
                        Text(LocalizedStringKey(category.title))
                            .mapChipLabel()
                    }
                    .buttonStyle(.plain)
                    .mapChipSurface(isSelected: false)
                }
            }
            .padding(.horizontal)
            // Room for the chip shadows, which a ScrollView would otherwise clip.
            .padding(.vertical, 6)
        }
        .padding(.horizontal, -16)
        .padding(.vertical, -6)
    }

    /// Trip scope, map layers and style in one sheet, replacing the trip menu and the
    /// "Layers & Filters" chip that used to crowd the top of the map.
    private var mapFiltersSheet: some View {
        NavigationStack {
            Form {
                if !store.myTrips.isEmpty {
                    Section("Trip") {
                        Picker("Trip", selection: Binding(get: { selectedTripID }, set: { selectTrip($0) })) {
                            Text("All trips").tag(Trip.ID?.none)
                            ForEach(store.myTrips) { trip in
                                Text(verbatim: trip.name).tag(Optional(trip.id))
                            }
                        }
                        .pickerStyle(.inline)
                        .labelsHidden()
                    }
                }

                Section {
                    Toggle("Saved places", isOn: Binding(get: { showsSavedPlaces }, set: { isOn in
                        showsSavedPlaces = isOn
                        if isOn { fitSavedPlaces() }
                    }))
                    Toggle("Spending", isOn: Binding(get: { showsSpending }, set: { isOn in
                        showsSpending = isOn
                        selectedPlaceID = nil
                        if isOn {
                            userHasMovedMap = false
                            fitCamera(to: expensePins.map(\.coordinate), force: true)
                        }
                    }))
                    if selectedTripID != nil {
                        Toggle("Shared trip places", isOn: Binding(get: { showsTripPlaces }, set: { isOn in
                            showsTripPlaces = isOn
                            selectedPlaceID = nil
                            if isOn {
                                userHasMovedMap = false
                                fitTripCamera(force: true)
                            }
                        }))
                        Toggle("Trip feed places", isOn: Binding(get: { showsFeedPlaces }, set: { isOn in
                            showsFeedPlaces = isOn
                            selectedPlaceID = nil
                        }))
                    }
                    if !store.userProfile.savedMapPlaces.isEmpty {
                        Button("View saved list", systemImage: "list.bullet") {
                            opensSavedListAfterFilters = true
                            showsMapFilters = false
                        }
                    }
                }
                .tint(Theme.accent)

                Section("Map style") {
                    Picker("Map style", selection: $mapStyle) {
                        ForEach(TripMapStyle.allCases) { style in
                            Text(LocalizedStringKey(style.title)).tag(style)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                }
            }
            .navigationTitle("Layers & Filters")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { showsMapFilters = false }
                }
            }
        }
    }

    private var itineraryControls: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Button {
                    optimizeRouteOrder()
                } label: {
                    Label(LocalizedStringKey(optimizedStopIDs.isEmpty ? "Optimize order" : "Restore order"),
                          systemImage: "arrow.triangle.swap")
                        .font(.app(.caption, .semibold))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(locatedStopCount < 3 || isResolvingItineraryLocations)
                .accessibilityIdentifier("map-optimize-route")

                Menu {
                    Button("Retry missing locations", systemImage: "arrow.clockwise") {
                        unmatchedItineraryStopKeys = []
                        mapRefreshRevision += 1
                    }
                    .disabled(isResolvingItineraryLocations)

                    Button {
                        showsItineraryPath.toggle()
                        if showsItineraryPath { fitTripCamera(force: true) }
                    } label: {
                        Label(showsItineraryPath ? "Hide route" : "Show route", systemImage: "point.topleft.down.to.point.bottomright.curvepath")
                    }

                    if itineraryMapStops.count > 1 {
                        Button {
                            Task { await loadDetailedRoute() }
                        } label: {
                            Label(detailedRouteCoordinates.isEmpty ? "Load walking route" : "Walking route ready", systemImage: "figure.walk")
                        }
                        .disabled(isLoadingDetailedRoute)
                    }
                } label: {
                    Label("Route & pins", systemImage: "ellipsis.circle")
                        .font(.app(.caption, .semibold))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .accessibilityIdentifier("map-route-menu")
                Spacer(minLength: 0)
            }

            if isResolvingItineraryLocations {
                Label("Finding pins for your stops…", systemImage: "mappin.and.ellipse")
                    .font(.app(.caption2))
                    .foregroundStyle(.secondary)
            } else if locatedStopCount < 3 {
                Text("At least 3 pinned stops are needed to optimize this day.")
                    .font(.app(.caption2))
                    .foregroundStyle(.secondary)
            } else if isTripDrawerExpanded {
                Text(LocalizedStringKey(optimizedStopIDs.isEmpty
                     ? "Optimize reorders flexible stops; timed stops stay put."
                     : "Suggested order shown. Tap Restore order to undo."))
                    .font(.app(.caption2))
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var spendingControls: some View {
        HStack(spacing: 8) {
            Menu {
                Button("Everyone") {
                    spendingPayerID = nil
                    selectedPlaceID = nil
                }
                ForEach(scopedMembers) { member in
                    Button(member.id == store.currentUser.id ? "You" : member.name) {
                        spendingPayerID = member.id
                        selectedPlaceID = nil
                    }
                }
            } label: {
                Label(spendingPayerName, systemImage: "person.crop.circle")
                    .font(.app(.caption, .semibold))
                    .padding(.horizontal, 12).padding(.vertical, 8)
            }
            .buttonStyle(.plain)
            .glassEffect(.regular.interactive(), in: .capsule)

            Menu {
                ForEach(SpendingDateFilter.allCases) { filter in
                    Button {
                        spendingDateFilter = filter
                        selectedPlaceID = nil
                    } label: {
                        if spendingDateFilter == filter { Label(filter.title, systemImage: "checkmark") }
                        else { Text(filter.title) }
                    }
                }
            } label: {
                Label(spendingDateFilter.title, systemImage: "calendar")
                    .font(.app(.caption, .semibold))
                    .padding(.horizontal, 12).padding(.vertical, 8)
            }
            .buttonStyle(.plain)
            .glassEffect(.regular.interactive(), in: .capsule)
        }
    }

    private var recentSearches: [String] {
        decodedMemos.stringArray(for: recentSearchesData, entry: \.recentSearches)
    }

    private var recentSearchChips: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 7) {
                ForEach(recentSearches, id: \.self) { query in
                    Button {
                        searchQuery = query
                        startTextSearch()
                    } label: {
                        Label(query, systemImage: "clock.arrow.circlepath")
                            .mapChipLabel()
                    }
                    .buttonStyle(.plain)
                    .mapChipSurface(isSelected: false)
                }
            }
        }
    }

    private var mapSearchSuggestions: some View {
        VStack(spacing: 0) {
            ForEach(Array(searchCompleter.suggestions.enumerated()), id: \.offset) { index, suggestion in
                Button {
                    selectSearchSuggestion(suggestion)
                } label: {
                    HStack(spacing: 10) {
                        Image(systemName: "mappin.and.ellipse")
                            .foregroundStyle(.indigo)
                            .frame(width: 22)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(verbatim: suggestion.title)
                                .font(.app(.subheadline, .semibold))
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
                    .padding(.horizontal, 12)
                    .padding(.vertical, 9)
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
                if index < searchCompleter.suggestions.count - 1 { Divider() }
            }
        }
        .readableSurface(cornerRadius: 16)
    }

    private var spendingPayerName: String {
        guard let spendingPayerID else { return "Everyone" }
        if spendingPayerID == store.currentUser.id { return "You" }
        return scopedTrips.flatMap(\.members).first { $0.id == spendingPayerID }?.name ?? "Payer"
    }

    private var searchBar: some View {
        HStack(spacing: 10) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)
            if let category = activeCategory {
                Text(LocalizedStringKey(category.title))
                    .font(.app(.body, .semibold))
                    .frame(maxWidth: .infinity, alignment: .leading)
                Button(action: clearCategory) {
                    Image(systemName: "xmark")
                        .font(.app(.subheadline, .semibold))
                        .frame(width: 40, height: 40)
                        .contentShape(.circle)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text("Stop exploring \(category.title)"))
            } else {
                TextField("Search places or addresses", text: $searchQuery)
                    .font(.app(.body))
                    .focused($isSearchFocused)
                    .submitLabel(.search)
                    .onSubmit { isSearchFocused = false; startTextSearch() }
                if !searchQuery.isEmpty {
                    Button {
                        searchQuery = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                            .frame(width: 40, height: 40)
                            .contentShape(.circle)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Clear search")
                }
            }
            Button {
                isSearchFocused = false
                showsMapFilters = true
            } label: {
                Image(systemName: "line.3.horizontal.decrease")
                    .font(.app(.body, .medium))
                    .frame(width: 40, height: 40)
                    // The trip menu no longer sits on the map, so mark a scoped trip here.
                    .overlay(alignment: .topTrailing) {
                        if selectedTripID != nil {
                            Circle()
                                .fill(Theme.accent)
                                .frame(width: 7, height: 7)
                                .offset(x: -7, y: 8)
                        }
                    }
                    .contentShape(.circle)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Layers & Filters")
            .accessibilityValue(Text(verbatim: selectedTripName))
        }
        .padding(.leading, 16)
        .padding(.trailing, 4)
        .frame(height: 48)
        .mapControlSurface(in: .capsule, interactive: false)
    }

    // MARK: Bottom card

    @ViewBuilder
    private var bottomCard: some View {
        if let pin = selectedExpensePin {
            ExpenseMapCard(
                pin: pin,
                payerName: pin.trip.members.first { $0.id == pin.expense.payerID }?.name ?? "Unknown",
                onDetails: { expenseDetail = pin },
                onClose: { selectedPlaceID = nil }
            )
            .padding(.horizontal)
            .padding(.bottom, 4)
            .transition(.move(edge: .bottom).combined(with: .opacity))
        } else if let pin = selectedFeedPin {
            FeedMapCard(pin: pin, onClose: { selectedPlaceID = nil })
                .padding(.horizontal)
                .padding(.bottom, 4)
                .transition(.move(edge: .bottom).combined(with: .opacity))
        } else if let place = selectedPlace {
            PlaceCard(
                place: place,
                isSaved: savedBinding(for: place),
                onAddToItinerary: { itineraryPlace = place },
                onCreateExpense: { startExpense(at: place) },
                onSaveToTrip: { savePlaceToSelectedTrip(place) },
                canSaveToTrip: selectedTripID != nil,
                onDirections: { place.mapItem.openInMaps() },
                onDetails: { detailPlace = place },
                onClose: { selectedPlaceID = nil }
            )
            .padding(.horizontal)
            .padding(.bottom, 4) // The overlay already respects the dock's safe-area inset.
            .transition(.move(edge: .bottom).combined(with: .opacity))
        } else if let focus = mapModel.focus {
            FocusPlaceCard(
                focus: focus,
                onAddToItinerary: {
                    itineraryPlace = mapPlace(for: focus)
                },
                onCreateExpense: { startExpense(at: mapPlace(for: focus)) },
                onSaveToTrip: { savePlaceToSelectedTrip(mapPlace(for: focus)) },
                canSaveToTrip: selectedTripID != nil,
                onDirections: { focus.routableMapItem.openInMaps() },
                onDetails: { showsFocusDetail = true },
                onClose: {
                    withAnimation(.spring(response: 0.4, dampingFraction: 0.85)) {
                        mapModel.clearFocus()
                    }
                }
            )
            .padding(.horizontal)
            .padding(.bottom, 4)
            .transition(.move(edge: .bottom).combined(with: .opacity))
        } else if selectedTripID != nil, selectedItinerary != nil {
            tripMapDrawer
                .padding(.horizontal)
                .padding(.bottom, 4)
                .transition(.move(edge: .bottom).combined(with: .opacity))
        }
    }

    private var tripMapDrawer: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                Image(systemName: "map.fill")
                    .font(.app(.subheadline, .semibold))
                    .foregroundStyle(.indigo)
                    .frame(width: 38, height: 38)
                    .background(Color.indigo.opacity(0.1), in: .circle)

                VStack(alignment: .leading, spacing: 2) {
                    Text("Trip places")
                        .font(.app(.caption, .semibold))
                        .foregroundStyle(.secondary)
                    Text(verbatim: selectedTripName)
                        .font(.app(.headline, .semibold))
                        .lineLimit(1)
                    Text("Day \(selectedItineraryDay + 1) · \(selectedDayStops.count) stops · \(locatedStopCount) pinned")
                        .font(.app(.caption))
                        .foregroundStyle(.secondary)
                }
                Spacer()

                Button {
                    withAnimation(.spring(response: 0.3, dampingFraction: 0.86)) {
                        isTripDrawerExpanded.toggle()
                    }
                } label: {
                    Label(LocalizedStringKey(isTripDrawerExpanded ? "Hide stops" : "Show stops"),
                          systemImage: isTripDrawerExpanded ? "chevron.down" : "chevron.up")
                        .font(.app(.caption, .semibold))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }

            if let itinerary = selectedItinerary, itinerary.days.count > 1 {
                HStack(spacing: 8) {
                    Text("Choose day")
                        .font(.app(.caption, .semibold))
                    Spacer(minLength: 0)
                    Button {
                        selectItineraryDay(selectedItineraryDay - 1)
                    } label: {
                        Image(systemName: "chevron.left")
                            .frame(width: 30, height: 30)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(selectedItineraryDay == 0)
                    .accessibilityLabel("Previous day")
                    .accessibilityIdentifier("map-previous-day")

                    Menu {
                        ForEach(itinerary.days.indices, id: \.self) { index in
                            Button {
                                selectItineraryDay(index)
                            } label: {
                                if index == selectedItineraryDay {
                                    Label("Day \(index + 1)", systemImage: "checkmark")
                                } else {
                                    Text("Day \(index + 1)")
                                }
                            }
                        }
                    } label: {
                        HStack(spacing: 4) {
                            Text("Day \(selectedItineraryDay + 1) of \(itinerary.days.count)")
                            Image(systemName: "chevron.down").font(.app(.caption2, .semibold))
                        }
                        .font(.app(.caption, .semibold))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .accessibilityIdentifier("map-day-picker")

                    Button {
                        selectItineraryDay(selectedItineraryDay + 1)
                    } label: {
                        Image(systemName: "chevron.right")
                            .frame(width: 30, height: 30)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(selectedItineraryDay == itinerary.days.count - 1)
                    .accessibilityLabel("Next day")
                    .accessibilityIdentifier("map-next-day")
                }
            }

            itineraryControls
            if let routeFeedback {
                Text(routeFeedback)
                    .font(.app(.caption2))
                    .foregroundStyle(.secondary)
            }
            if let tripID = selectedTripID, ItineraryPinPlacer.shared.isPlacing(tripID),
               let pins = ItineraryPinPlacer.shared.progress[tripID] {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text("Pinning places from your plan… \(pins.done) of \(pins.total)")
                }
                .font(.app(.caption2))
                .foregroundStyle(.secondary)
            }

            if isTripDrawerExpanded {
                if let summary = automaticAccuracySummary {
                    Label("\(summary.percent)% verified", systemImage: "checkmark.seal")
                        .font(.app(.caption2))
                        .foregroundStyle(.secondary)
                }

                if let stop = unreviewedAutomaticStop {
                    HStack(spacing: 7) {
                        Image(systemName: "sparkles")
                            .font(.app(.caption2))
                            .foregroundStyle(.indigo)
                        Text("Is \(stop.name) correct?")
                            .font(.app(.caption2, .medium))
                            .lineLimit(1)
                        Spacer(minLength: 2)
                        Button("Yes") { confirmAutomaticStop(stop) }
                            .buttonStyle(.borderedProminent)
                            .tint(.indigo)
                        Button("Fix") { correctingStop = stop }
                            .buttonStyle(.bordered)
                    }
                    .controlSize(.mini)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 6)
                    .background(Color.indigo.opacity(0.07), in: .rect(cornerRadius: 10))
                }

                if !selectedDayStops.isEmpty {
                    Text("Tap a stop to review or correct its map pin")
                        .font(.app(.caption))
                        .foregroundStyle(.secondary)
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(Array(selectedDayStops.enumerated()), id: \.element.id) { index, stop in
                                Button { correctingStop = stop } label: {
                                    HStack(spacing: 8) {
                                        Text(verbatim: "\(index + 1)")
                                            .font(.app(.caption, .bold))
                                            .frame(width: 26, height: 26)
                                            .background(stop.mapLocationQuality.tint.opacity(0.18), in: .circle)
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(verbatim: stop.name)
                                                .font(.app(.subheadline, .medium))
                                                .lineLimit(1)
                                            Text(stop.mapLocationQuality.title)
                                                .font(.app(.caption2))
                                                .foregroundStyle(.secondary)
                                        }
                                        Image(systemName: stop.mapLocationQuality.icon)
                                            .font(.app(.caption))
                                            .foregroundStyle(stop.mapLocationQuality.tint)
                                    }
                                    .padding(.horizontal, 12)
                                    .frame(minHeight: 52)
                                    .background(Theme.fieldBackground, in: .rect(cornerRadius: 12))
                                }
                                .buttonStyle(.plain)
                                .accessibilityElement(children: .combine)
                            }
                        }
                    }
                }

                if showsSpending { spendingControls }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
        .readableSurface(cornerRadius: 20)
    }

    // MARK: Search + saved state

    /// MapKit enforces a fairly small burst allowance. Keep only one foreground
    /// place search alive so quick category taps or repeated submits cannot stack
    /// requests that are obsolete before their responses arrive.
    private func startTextSearch() {
        activePlaceSearchTask?.cancel()
        activePlaceSearchTask = Task { await runTextSearch() }
    }

    private func startCategorySearch() {
        activePlaceSearchTask?.cancel()
        activePlaceSearchTask = Task { await runCategorySearch() }
    }

    private var selectedTripName: String {
        guard let selectedTripID,
              let trip = store.myTrips.first(where: { $0.id == selectedTripID }) else {
            return "All trips"
        }
        return trip.name
    }

    /// Free-text MapKit search biased to the visible map (or selected trip). Unlike
    /// category search this accepts venues, cities, and full addresses.
    private func runTextSearch() async {
        let query = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return }
        isSearching = true
        searchFeedback = nil
        selectedPlaceID = nil
        activeCategory = nil
        showsSearchThisArea = false

        let request = MKLocalSearch.Request()
        request.naturalLanguageQuery = query
        if let visibleRegion { request.region = visibleRegion }
        let result = await MapLookupPacer.shared.perform {
            try await MKLocalSearch(request: request).start().mapItems
        }
        guard let result else { return }
        guard case .success(let items) = result else {
            guard !Task.isCancelled else { return }
            isSearching = false
            searchFeedback = "Couldn't search right now. Check your connection and try again."
            return
        }
        guard !Task.isCancelled,
              query == searchQuery.trimmingCharacters(in: .whitespacesAndNewlines) else { return }
        applyPlaceSearchResults(items, query: query)
    }

    private func selectSearchSuggestion(_ suggestion: MKLocalSearchCompletion) {
        searchQuery = suggestion.title
        isSearchFocused = false
        searchCompleter.clear()
        activePlaceSearchTask?.cancel()
        activePlaceSearchTask = Task { await runCompletionSearch(suggestion) }
    }

    private func runCompletionSearch(_ suggestion: MKLocalSearchCompletion) async {
        let query = suggestion.title
        isSearching = true
        searchFeedback = nil
        selectedPlaceID = nil
        activeCategory = nil
        let request = MKLocalSearch.Request(completion: suggestion)
        let result = await MapLookupPacer.shared.perform {
            try await MKLocalSearch(request: request).start().mapItems
        }
        guard !Task.isCancelled, searchQuery == query else { return }
        guard let result, case .success(let items) = result else {
            isSearching = false
            searchFeedback = "Couldn't search right now. Check your connection and try again."
            return
        }
        applyPlaceSearchResults(items, query: query)
    }

    private func applyPlaceSearchResults(_ items: [MKMapItem], query: String) {
        places = items.prefix(30).map { MapPlace(mapItem: $0, category: .search) }
        if places.isEmpty,
           let cache = try? JSONDecoder().decode(MapSearchCache.self, from: lastSearchCacheData),
           cache.query.normalizedForSearch == query.normalizedForSearch {
            places = cache.places.map { MapPlace(saved: $0) }
        } else if !places.isEmpty {
            rememberSearch(query)
            cacheSearch(query, places: places)
        }
        isSearching = false
        if let first = places.first {
            selectedPlaceID = first.id
            applyCamera(MKCoordinateRegion(
                center: first.coordinate,
                span: MKCoordinateSpan(latitudeDelta: 0.035, longitudeDelta: 0.035)
            ))
        } else {
            searchFeedback = "No places matched “\(query)”. Try a broader name or move the map."
        }
    }

    /// Search the visible region for the active category and pin the results.
    private func runCategorySearch() async {
        guard let category = activeCategory else { return }
        let region = visibleRegion ?? MKCoordinateRegion(
            center: CLLocationCoordinate2D(latitude: 37.7749, longitude: -122.4194),
            span: MKCoordinateSpan(latitudeDelta: 0.1, longitudeDelta: 0.1)
        )
        if !isSearching { isSearching = true }
        if showsSearchThisArea { showsSearchThisArea = false }
        if selectedPlaceID != nil { selectedPlaceID = nil }

        let request = MKLocalSearch.Request()
        request.naturalLanguageQuery = openNowOnly ? "\(category.searchQuery) open now" : category.searchQuery
        request.region = region
        request.resultTypes = .pointOfInterest
        let result = await MapLookupPacer.shared.perform {
            try await MKLocalSearch(request: request).start().mapItems
        }
        guard let result else { return }
        guard case .success(let items) = result else {
            guard !Task.isCancelled else { return }
            isSearching = false
            searchFeedback = "Couldn't load nearby places. Check your connection and try again."
            return
        }

        guard !Task.isCancelled, category == activeCategory else { return }
        places = items.prefix(20).map { MapPlace(mapItem: $0, category: category) }
        isSearching = false
        searchFeedback = places.isEmpty ? "No nearby \(category.title.lowercased()) matched this area." : nil
    }

    private func clearCategory() {
        activePlaceSearchTask?.cancel()
        activePlaceSearchTask = nil
        isSearching = false
        if activeCategory != nil { activeCategory = nil }
        if !places.isEmpty { places = [] }
        if selectedPlaceID != nil { selectedPlaceID = nil }
        if showsSearchThisArea { showsSearchThisArea = false }
        openNowOnly = false
        searchFeedback = nil
    }

    private func rememberSearch(_ query: String) {
        var searches = recentSearches.filter { $0.localizedCaseInsensitiveCompare(query) != .orderedSame }
        searches.insert(query, at: 0)
        recentSearchesData = (try? JSONEncoder().encode(Array(searches.prefix(6)))) ?? Data()
    }

    private func cacheSearch(_ query: String, places: [MapPlace]) {
        let cache = MapSearchCache(query: query, places: places.prefix(30).map(\.snapshot))
        lastSearchCacheData = (try? JSONEncoder().encode(cache)) ?? Data()
    }

    private func restoreCachedSearchIfNeeded() {
        guard places.isEmpty, mapModel.focus == nil,
              let cache = try? JSONDecoder().decode(MapSearchCache.self, from: lastSearchCacheData) else { return }
        places = cache.places.map { MapPlace(saved: $0) }
    }

    /// When Explore opens one curated stop, quietly resolve the rest of that trip's
    /// recommendations into map pins as well. Weak name matches are omitted.
    private func resolveCuratedCompanionPlaces() async {
        guard let focus = mapModel.focus else {
            curatedCompanionPlaces = []
            return
        }
        let allItems = focus.destination.places + focus.destination.restaurants
        var resolved: [MapPlace] = []
        // Companion pins are a convenience layer, not a reason to consume MapKit's
        // entire per-minute search allowance for a large curated collection.
        for item in allItems.filter({ $0.id != focus.item.id }).prefix(10) {
            guard !Task.isCancelled, mapModel.focus?.destination.id == focus.destination.id else { return }
            let request = MKLocalSearch.Request()
            request.naturalLanguageQuery = "\(item.name), \(focus.destination.city), \(focus.destination.country)"
            request.region = MKCoordinateRegion(
                center: focus.destination.coordinate,
                latitudinalMeters: 120_000,
                longitudinalMeters: 120_000
            )
            request.resultTypes = .pointOfInterest
            let result = await MapLookupPacer.shared.perform {
                try await MKLocalSearch(request: request).start().mapItems
            }
            guard let result, case .success(let candidates) = result,
                  let match = candidates.max(by: {
                      itineraryNameScore($0.name ?? "", expected: item.name)
                          < itineraryNameScore($1.name ?? "", expected: item.name)
                  }),
                  itineraryNameScore(match.name ?? "", expected: item.name) >= 60 else { continue }
            let category: MapCategory = focus.destination.restaurants.contains(where: { $0.id == item.id })
                ? .restaurants : .attractions
            resolved.append(MapPlace(mapItem: match, category: category))
        }
        guard !Task.isCancelled, mapModel.focus?.destination.id == focus.destination.id else { return }
        curatedCompanionPlaces = resolved
    }

    private func savedBinding(for place: MapPlace) -> Binding<Bool> {
        Binding(
            get: {
                store.userProfile.savedPlaceKeys.contains(place.saveKey)
                    || store.userProfile.savedMapPlaces.contains { $0.key == place.saveKey }
            },
            set: { isSaved in
                var keys = Set(store.userProfile.savedPlaceKeys)
                var snapshots = store.userProfile.savedMapPlaces
                if isSaved {
                    keys.insert(place.saveKey)
                    if let index = snapshots.firstIndex(where: { $0.key == place.saveKey }) {
                        snapshots[index] = place.snapshot
                    } else {
                        snapshots.append(place.snapshot)
                    }
                } else {
                    keys.remove(place.saveKey)
                    snapshots.removeAll { $0.key == place.saveKey }
                    if selectedPlaceID == place.id, showsSavedPlaces { selectedPlaceID = nil }
                }
                store.updateSavedPlaces(mapKeys: keys.sorted(), mapPlaces: snapshots)
            }
        )
    }

    private func removeSavedPlace(_ place: MapPlace) {
        var keys = Set(store.userProfile.savedPlaceKeys)
        keys.remove(place.saveKey)
        let snapshots = store.userProfile.savedMapPlaces.filter { $0.key != place.saveKey }
        store.updateSavedPlaces(mapKeys: keys.sorted(), mapPlaces: snapshots)
        if selectedPlaceID == place.id { selectedPlaceID = nil }
    }

    private func showSavedPlace(_ place: MapPlace) {
        showsSavedList = false
        showsSavedPlaces = true
        selectedPlaceID = place.id
        userHasMovedMap = false
        applyCamera(MKCoordinateRegion(
            center: place.coordinate,
            span: MKCoordinateSpan(latitudeDelta: 0.025, longitudeDelta: 0.025)
        ))
    }

    private func mapPlace(for focus: MapFocus) -> MapPlace {
        MapPlace(mapItem: focus.routableMapItem, category: .search, savedAddress: focus.addressText)
    }

    private func fitSavedPlaces() {
        userHasMovedMap = false
        fitCamera(to: savedLayerPlaces.map(\.coordinate), force: true)
    }

    private func startExpense(at place: MapPlace) {
        guard let tripID = selectedTripID ?? store.myTrips.first?.id else { return }
        expenseDraft = MapExpenseDraft(tripID: tripID, place: place)
    }

    private func savePlaceToSelectedTrip(_ place: MapPlace) {
        guard let tripID = selectedTripID, var trip = store.trip(tripID) else { return }
        if trip.sharedMapPlaces.contains(where: { $0.key == place.saveKey }) {
            trip.sharedMapPlaces.removeAll { $0.key == place.saveKey }
        } else {
            trip.sharedMapPlaces.append(place.snapshot)
        }
        store.updateTrip(trip)
        showsTripPlaces = true
    }

    private func optimizeRouteOrder() {
        detailedRouteCoordinates = []
        guard optimizedStopIDs.isEmpty else {
            optimizedStopIDs = []
            routeFeedback = nil
            return
        }
        let stops = selectedDayStops
        let result = ItineraryRouteOptimizer.optimize(stops)
        optimizedStopIDs = result.map(\.id)
        showsItineraryPath = true
        routeFeedback = "Stop order uses estimated distance. First, last, timed, and unlocated stops stay in place."
        fitTripCamera(force: true)
    }

    private var detailedRouteKey: String {
        let stops = itineraryMapStops.map {
            "\($0.stop.id.uuidString)@\(String(format: "%.5f,%.5f", $0.coordinate.latitude, $0.coordinate.longitude))"
        }.joined(separator: "|")
        return "\(selectedTripID?.uuidString ?? "none")|\(selectedItineraryDay)|\(stops)"
    }

    private func loadDetailedRoute() async {
        guard !isLoadingDetailedRoute else { return }
        guard locatedStopCount == selectedDayStops.count else {
            routeFeedback = "Locate every stop before loading walking directions."
            return
        }
        showsItineraryPath = true
        let key = detailedRouteKey
        if let cached = detailedRouteCache[key] {
            detailedRouteCoordinates = cached
            return
        }
        let stops = itineraryMapStops
        guard stops.count > 1 else { return }
        isLoadingDetailedRoute = true
        defer { isLoadingDetailedRoute = false }
        var coordinates: [CLLocationCoordinate2D] = []
        for pair in zip(stops, stops.dropFirst()) {
            guard !Task.isCancelled, key == detailedRouteKey else { return }
            let request = MKDirections.Request()
            request.source = MKMapItem(
                location: CLLocation(latitude: pair.0.coordinate.latitude, longitude: pair.0.coordinate.longitude),
                address: nil
            )
            request.destination = MKMapItem(
                location: CLLocation(latitude: pair.1.coordinate.latitude, longitude: pair.1.coordinate.longitude),
                address: nil
            )
            request.transportType = .walking
            let response = await MapLookupPacer.shared.perform {
                try await MKDirections(request: request).calculate().routes.first
            }
            guard !Task.isCancelled, key == detailedRouteKey else { return }
            if let response, case .success(let route) = response, let route, route.polyline.pointCount > 1 {
                var segment = [CLLocationCoordinate2D](
                    repeating: kCLLocationCoordinate2DInvalid,
                    count: route.polyline.pointCount
                )
                route.polyline.getCoordinates(
                    &segment,
                    range: NSRange(location: 0, length: route.polyline.pointCount)
                )
                if !coordinates.isEmpty, !segment.isEmpty { segment.removeFirst() }
                coordinates += segment
            } else {
                detailedRouteCoordinates = []
                routeFeedback = "Walking directions are unavailable for part of this day. The dashed line shows estimated connections; try again later."
                return
            }
        }
        guard !Task.isCancelled, key == detailedRouteKey else { return }
        routeFeedback = nil
        if detailedRouteCache.count >= 20 { detailedRouteCache.removeAll() }
        detailedRouteCache[key] = coordinates
        detailedRouteCoordinates = coordinates
    }

    private func directDistance(
        from source: CLLocationCoordinate2D,
        to destination: CLLocationCoordinate2D
    ) -> CLLocationDistance {
        CLLocation(latitude: source.latitude, longitude: source.longitude).distance(
            from: CLLocation(latitude: destination.latitude, longitude: destination.longitude)
        )
    }

    private func refreshFeedPins() async {
        guard showsFeedPlaces,
              let tripID = selectedTripID,
              let trip = store.trip(tripID) else {
            feedPins = []
            return
        }
        isLoadingFeedPlaces = true
        defer { isLoadingFeedPlaces = false }
        guard let posts = try? await store.feedPlaces(for: tripID) else { return }
        let destination = await itineraryDestination(for: trip)
        var resolved: [FeedMapPin] = []
        for post in posts {
            guard !Task.isCancelled, selectedTripID == tripID, showsFeedPlaces else { return }
            if let location = post.location {
                resolved.append(FeedMapPin(
                    trip: trip,
                    post: post,
                    coordinate: CLLocationCoordinate2D(latitude: location.latitude, longitude: location.longitude)
                ))
            } else if let name = post.locationName {
                let stop = ItineraryStop(name: name, kind: .location)
                if let match = await bestItineraryLocation(for: stop, trip: trip, destination: destination) {
                    resolved.append(FeedMapPin(trip: trip, post: post, coordinate: match.coordinate))
                }
            }
        }
        guard !Task.isCancelled, selectedTripID == tripID, showsFeedPlaces else { return }
        feedPins = resolved
        fitTripCamera()
    }

    private func selectTrip(_ tripID: Trip.ID?) {
        guard tripID != selectedTripID else {
            mapRefreshRevision += 1
            mapModel.clearFocus()
            userHasMovedMap = false
            fitTripCamera(force: true)
            return
        }
        resolvedStopPreviews = [:]
        userHasMovedMap = false
        mapModel.clearFocus()
        curatedCompanionPlaces = []
        selectedTripID = tripID
        selectedItineraryDay = 0
        spendingPayerID = nil
        selectedPlaceID = nil
        optimizedStopIDs = []
        detailedRouteCoordinates = []
        feedPins = []
        tripDestinations = []
    }

    private func selectItineraryDay(_ index: Int) {
        guard selectedItinerary?.days.indices.contains(index) == true else { return }
        selectedItineraryDay = index
        selectedPlaceID = nil
        optimizedStopIDs = []
        detailedRouteCoordinates = []
        userHasMovedMap = false
        Task { @MainActor in
            await Task.yield()
            fitTripCamera(force: true)
        }
    }

    private func replaceSelectedDayStop(_ updated: ItineraryStop) {
        guard let tripID = selectedTripID,
              var itinerary = store.trip(tripID)?.itinerary,
              itinerary.days.indices.contains(selectedItineraryDay),
              let stopIndex = itinerary.days[selectedItineraryDay].stops.firstIndex(where: { $0.id == updated.id })
        else { return }
        let original = itinerary.days[selectedItineraryDay].stops[stopIndex]
        if original.locationSource == .automatic, updated.locationSource == .userSelected {
            let originalKey = automaticReviewKey(for: original)
            removeReviewKey(originalKey, from: &confirmedAutomaticStopsData)
            removeReviewKey(originalKey, from: &correctedAutomaticStopsData)
            if let oldCoordinate = original.coordinate, let newCoordinate = updated.coordinate,
               directDistance(from: oldCoordinate, to: newCoordinate) <= 50 {
                insertReviewKey(originalKey, into: &confirmedAutomaticStopsData)
            } else {
                insertReviewKey(originalKey, into: &correctedAutomaticStopsData)
            }
        }
        itinerary.days[selectedItineraryDay].stops[stopIndex] = updated
        resolvedStopPreviews[updated.id] = nil
        detailedRouteCoordinates = []
        store.updateItinerary(itinerary, in: tripID)
    }

    private var confirmedAutomaticStopKeys: Set<String> {
        decodedMemos.stringSet(for: confirmedAutomaticStopsData, entry: \.confirmedStops)
    }

    private var correctedAutomaticStopKeys: Set<String> {
        decodedMemos.stringSet(for: correctedAutomaticStopsData, entry: \.correctedStops)
    }

    private func automaticReviewKey(for stop: ItineraryStop) -> String {
        guard let tripID = selectedTripID, let coordinate = stop.coordinate else { return stop.id.uuidString }
        return "\(tripID.uuidString)|\(stop.id.uuidString)|\(String(format: "%.5f,%.5f", coordinate.latitude, coordinate.longitude))"
    }

    private func confirmAutomaticStop(_ stop: ItineraryStop) {
        let key = automaticReviewKey(for: stop)
        removeReviewKey(key, from: &correctedAutomaticStopsData)
        insertReviewKey(key, into: &confirmedAutomaticStopsData)
    }

    private func insertReviewKey(_ key: String, into data: inout Data) {
        var keys = Set((try? JSONDecoder().decode([String].self, from: data)) ?? [])
        keys.insert(key)
        data = (try? JSONEncoder().encode(Array(keys.suffix(1_000)))) ?? Data()
    }

    private func removeReviewKey(_ key: String, from data: inout Data) {
        var keys = Set((try? JSONDecoder().decode([String].self, from: data)) ?? [])
        guard keys.remove(key) != nil else { return }
        data = (try? JSONEncoder().encode(Array(keys))) ?? Data()
    }

    /// Treat the first itinerary-bearing trip as the initial "current trip" so the
    /// map opens with a day route instead of requiring a hidden extra selection. Once
    /// the user chooses All trips, their choice is left alone for the rest of the view.
    private func initializeTripSelectionIfNeeded() {
        guard !hasInitializedTripSelection, !store.myTrips.isEmpty else { return }
        hasInitializedTripSelection = true
        guard selectedTripID == nil else { return }

        let now = Date()
        let itineraryTrips = store.myTrips.filter { $0.itinerary?.days.isEmpty == false }
        let current = itineraryTrips.first { trip in
            guard let start = trip.startDate, let end = trip.endDate else { return false }
            return start <= now && now <= end
        }
        selectedTripID = (current ?? itineraryTrips.first)?.id
    }

    /// Backfills and revalidates planner coordinates. Ranking is deliberately stricter
    /// than taking MapKit's first result: a weak same-region match is worse than no pin.
    /// Revalidation also repairs coordinates persisted by the original loose resolver.
    private func resolveMissingItineraryCoordinates() async {
        // The planner is already pinning this trip; its store writes re-run this task.
        if let tripID = selectedTripID, ItineraryPinPlacer.shared.isPlacing(tripID) {
            isResolvingItineraryLocations = false
            return
        }
        guard let tripID = selectedTripID,
              let trip = store.myTrips.first(where: { $0.id == tripID }),
              var itinerary = trip.itinerary else {
            isResolvingItineraryLocations = false
            return
        }

        // Older trips and trips whose dates were edited can have fewer planner days
        // than their inclusive date range. Preserve every existing day and append only
        // the missing ones so the Map day picker always covers the full trip.
        let requiredDayCount = itineraryDayCount(for: trip)
        if itinerary.days.count < requiredDayCount {
            itinerary.days.append(contentsOf: (itinerary.days.count..<requiredDayCount).map { _ in ItineraryDay() })
            store.updateItinerary(itinerary, in: tripID)
        }

        let dayIndex = min(selectedItineraryDay, max(itinerary.days.count - 1, 0))
        guard itinerary.days.indices.contains(dayIndex) else { return }
        let dayID = itinerary.days[dayIndex].id
        let requestKey = activeItineraryResolutionKey
        let generation = UUID()
        itineraryResolutionGeneration = generation
        let validatedKeys = validatedItineraryStopKeys
        let jobs = itinerary.days[dayIndex].stops.filter { stop in
            guard !stop.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  !((stop.isUserPlaced || stop.locationSource == .userSelected) && stop.coordinate != nil) else {
                return false
            }
            let validationKey = itineraryValidationKey(for: stop, trip: trip)
            return (stop.coordinate == nil || !validatedKeys.contains(validationKey))
                && !unmatchedItineraryStopKeys.contains(validationKey)
        }
        isResolvingItineraryLocations = !jobs.isEmpty
        defer {
            if itineraryResolutionGeneration == generation { isResolvingItineraryLocations = false }
        }
        guard !jobs.isEmpty else { fitTripCamera(); return }
        let destination = await itineraryDestination(for: trip)
        // A pin the current resolver already verified (the AI planner's, or one placed
        // on another device) is trusted while it stays inside the trip's destination.
        let pending = jobs.filter { stop in
            guard let coordinate = stop.coordinate, (stop.resolutionVersion ?? 0) >= 4,
                  let destination else { return true }
            return !ItineraryPinScope.isInScope(candidate: coordinate, candidateRegion: stop.address, destination: destination)
        }
        var stagedResolutions: [(original: ItineraryStop, match: ResolvedItineraryLocation)] = []
        var stagedOutOfScopeClears: [ItineraryStop] = []
        var didFitFirstPreview = false

        func flushStagedChanges() {
            guard !stagedResolutions.isEmpty || !stagedOutOfScopeClears.isEmpty,
                  let latestTrip = store.trip(tripID),
                  var latest = latestTrip.itinerary,
                  let currentDay = latest.days.firstIndex(where: { $0.id == dayID }) else { return }

            var updatedValidatedKeys = validatedItineraryStopKeys
            var didMutateItinerary = false
            var didUpdateValidatedKeys = false

            for cleared in stagedOutOfScopeClears {
                guard let index = latest.days[currentDay].stops.firstIndex(where: { $0.id == cleared.id }) else { continue }
                let current = latest.days[currentDay].stops[index]
                guard ItineraryPinPreview.canApplyResolution(from: cleared, to: current),
                      current.locationSource != .placeIdentifier else { continue }
                var unresolved = current
                unresolved.latitude = nil
                unresolved.longitude = nil
                unresolved.address = nil
                unresolved.placeIdentifier = nil
                unresolved.resolvedName = nil
                unresolved.resolutionConfidence = nil
                unresolved.locationSource = nil
                unresolved.resolutionVersion = nil
                latest.days[currentDay].stops[index] = unresolved
                unmatchedItineraryStopKeys.insert(itineraryValidationKey(for: unresolved, trip: latestTrip))
                resolvedStopPreviews[cleared.id] = nil
                didMutateItinerary = true
            }

            for (original, match) in stagedResolutions {
                guard let index = latest.days[currentDay].stops.firstIndex(where: { $0.id == original.id }) else { continue }
                let current = latest.days[currentDay].stops[index]
                guard ItineraryPinPreview.canApplyResolution(from: original, to: current) else { continue }
                var resolved = current
                resolved.applyResolvedLocation(match)
                latest.days[currentDay].stops[index] = resolved
                if updatedValidatedKeys.insert(itineraryValidationKey(for: resolved, trip: latestTrip)).inserted {
                    didUpdateValidatedKeys = true
                }
                resolvedStopPreviews[original.id] = nil
                didMutateItinerary = true
            }

            stagedResolutions.removeAll()
            stagedOutOfScopeClears.removeAll()

            if didUpdateValidatedKeys {
                validatedItineraryStopsData = (try? JSONEncoder().encode(Array(updatedValidatedKeys))) ?? Data()
            }
            if didMutateItinerary {
                store.updateItinerary(latest, in: tripID)
            }
        }

        for original in pending {
            guard !Task.isCancelled, requestKey == activeItineraryResolutionKey else {
                flushStagedChanges()
                return
            }
            let match = await bestItineraryLocation(for: original, trip: trip, destination: destination)
            guard !Task.isCancelled, requestKey == activeItineraryResolutionKey,
                  let latest = store.trip(tripID)?.itinerary,
                  let currentDay = latest.days.firstIndex(where: { $0.id == dayID }),
                  let index = latest.days[currentDay].stops.firstIndex(where: { $0.id == original.id }) else {
                flushStagedChanges()
                return
            }
            let current = latest.days[currentDay].stops[index]
            guard ItineraryPinPreview.canApplyResolution(from: original, to: current) else { continue }
            guard let match else {
                unmatchedItineraryStopKeys.insert(itineraryValidationKey(for: current, trip: trip))
                if current.locationSource != .placeIdentifier,
                   let coordinate = current.coordinate, let destination,
                   !ItineraryPinScope.isInScope(candidate: coordinate, candidateRegion: current.address, destination: destination) {
                    var unresolved = current
                    unresolved.latitude = nil
                    unresolved.longitude = nil
                    unresolved.address = nil
                    unresolved.placeIdentifier = nil
                    unresolved.resolvedName = nil
                    unresolved.resolutionConfidence = nil
                    unresolved.locationSource = nil
                    unresolved.resolutionVersion = nil
                    resolvedStopPreviews[original.id] = unresolved
                    stagedOutOfScopeClears.append(original)
                }
                continue
            }
            var resolvedPreview = current
            resolvedPreview.applyResolvedLocation(match)
            // Show the resolved pin immediately via preview state, then persist all
            // resolved stops in one batch so TripStore doesn't cascade N saves.
            resolvedStopPreviews[original.id] = resolvedPreview
            stagedResolutions.append((original, match))
            if !didFitFirstPreview {
                didFitFirstPreview = true
                fitTripCamera()
            }
        }
        flushStagedChanges()
        fitTripCamera()
    }

    private func itineraryDayCount(for trip: Trip) -> Int {
        guard let start = trip.startDate, let end = trip.endDate else {
            return max(trip.itinerary?.days.count ?? 0, 1)
        }
        let calendar = Calendar.current
        let span = calendar.dateComponents(
            [.day],
            from: calendar.startOfDay(for: start),
            to: calendar.startOfDay(for: end)
        ).day ?? 0
        return min(max(span + 1, 1), 30)
    }

    private func bestItineraryLocation(
        for stop: ItineraryStop, trip: Trip, destination: ResolvedDestination?
    ) async -> ResolvedItineraryLocation? {
        let key = itineraryLocationCacheKey(for: stop, trip: trip)
        if let cached = resolvedItineraryCache[key],
           Date().timeIntervalSince(cached.resolvedAt) < 30 * 86_400,
           cached.confidence >= ItineraryMatchScoring.acceptanceThreshold {
            return cached
        }
        let result = await ItineraryLocationResolver.shared.resolve(
            for: stop, tripLocation: trip.location, destination: destination
        )
        if let result, !Task.isCancelled { cacheResolvedItineraryLocation(result, for: key) }
        return result
    }

    private var resolvedItineraryCache: [String: ResolvedItineraryLocation] {
        decodedMemos.resolvedLocations(for: resolvedItineraryCacheData)
    }

    private func itineraryLocationCacheKey(for stop: ItineraryStop, trip: Trip) -> String {
        "v5|\(stop.name.normalizedForSearch)|\((stop.area ?? "").normalizedForSearch)|\((trip.location ?? "").normalizedForSearch)|\(stop.kind.rawValue)|\((stop.address ?? "").normalizedForSearch)|\(stop.placeIdentifier ?? "")|\((stop.aiCanonicalName ?? "").normalizedForSearch)|\((stop.aiAreaHint ?? "").normalizedForSearch)|\((stop.aiAddressHint ?? "").normalizedForSearch)|\(stop.aiAliases.joined(separator: ",").normalizedForSearch)"
    }

    private func cacheResolvedItineraryLocation(_ location: ResolvedItineraryLocation, for key: String) {
        var cache = resolvedItineraryCache
        cache[key] = location
        if cache.count > 300 {
            for oldKey in cache.sorted(by: { $0.value.resolvedAt < $1.value.resolvedAt }).prefix(cache.count - 300).map(\.key) {
                cache[oldKey] = nil
            }
        }
        resolvedItineraryCacheData = (try? JSONEncoder().encode(cache)) ?? Data()
    }

    private var validatedItineraryStopKeys: Set<String> {
        decodedMemos.stringSet(for: validatedItineraryStopsData, entry: \.validatedStops)
    }

    /// The version prefix retires every key written by the ungated resolver, so stops
    /// it "validated" onto the wrong continent are checked once more against the scope
    /// gate instead of being trusted forever.
    private func itineraryValidationKey(for stop: ItineraryStop, trip: Trip) -> String {
        let location = (trip.location ?? "").normalizedForSearch
        return "v5|\(trip.id.uuidString)|\(stop.id.uuidString)|\(stop.name.normalizedForSearch)|\((stop.area ?? "").normalizedForSearch)|\(stop.kind.rawValue)|\(location)|\((stop.address ?? "").normalizedForSearch)|\(stop.placeIdentifier ?? "")|\(stop.latitude ?? 999),\(stop.longitude ?? 999)|\((stop.aiCanonicalName ?? "").normalizedForSearch)|\((stop.aiAreaHint ?? "").normalizedForSearch)|\((stop.aiAddressHint ?? "").normalizedForSearch)|\(stop.aiAliases.joined(separator: ",").normalizedForSearch)"
    }

    private func itineraryNameScore(_ candidateName: String, expected: String) -> Double {
        ItineraryLocationResolver.nameScore(candidateName, expected: expected)
    }

    /// The trip's destination as a map location plus the country MapKit puts it in —
    /// the anchor every planner pin is judged against.
    private func itineraryDestination(for trip: Trip) async -> ResolvedDestination? {
        guard let location = trip.location?.trimmingCharacters(in: .whitespacesAndNewlines),
              !location.isEmpty else { return nil }
        return await DestinationResolver.shared.resolve(location)
    }

    /// Resolves each selected trip's string destination with MapKit and fits all
    /// resulting pins. A missing/ambiguous destination simply omits that trip.
    private func refreshTripDestinations() async {
        let requestedTripID = selectedTripID
        let trips = requestedTripID.map { id in store.myTrips.filter { $0.id == id } } ?? store.myTrips
        let inputs = trips.compactMap { trip -> (Trip, String)? in
            guard let location = trip.location?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !location.isEmpty else { return nil }
            return (trip, location)
        }

        var resolved: [TripDestinationPin] = []
        for offset in stride(from: 0, to: inputs.count, by: 2) {
            guard !Task.isCancelled else { return }
            let firstInput = inputs[offset]
            let firstTask = Task { await DestinationResolver.shared.coordinate(for: firstInput.1) }
            let secondTask: Task<CLLocationCoordinate2D?, Never>? = inputs.indices.contains(offset + 1)
                ? Task { await DestinationResolver.shared.coordinate(for: inputs[offset + 1].1) }
                : nil
            let firstCoordinate = await firstTask.value
            let secondCoordinate = await secondTask?.value
            var batch: [((Trip, String), CLLocationCoordinate2D?)] = [
                (firstInput, firstCoordinate)
            ]
            if inputs.indices.contains(offset + 1) {
                batch.append((inputs[offset + 1], secondCoordinate))
            }
            for ((trip, location), coordinate) in batch {
                guard let coordinate else { continue }
                resolved.append(TripDestinationPin(
                    tripID: trip.id,
                    tripName: trip.name,
                    location: location,
                    coordinate: coordinate
                ))
            }
            guard !Task.isCancelled, requestedTripID == selectedTripID else { return }
        }
        guard !Task.isCancelled, requestedTripID == selectedTripID else { return }
        tripDestinations = resolved
        fitTripCamera()
    }

    /// Every async layer uses the same bounds, so the last lookup to finish cannot
    /// hide pins from another enabled trip layer. An explicit Explore focus wins.
    private func fitTripCamera(force: Bool = false) {
        guard mapModel.focus == nil, force || !userHasMovedMap else { return }
        fitCamera(to: tripDestinations.map(\.coordinate)
            + sharedTripPlaces.map(\.coordinate)
            + itineraryMapStops.map(\.coordinate)
            + feedPins.map(\.coordinate)
            + expensePins.map(\.coordinate), force: force)
    }

    private func fitCamera(to coordinates: [CLLocationCoordinate2D], force: Bool = false) {
        guard force || !userHasMovedMap, let first = coordinates.first else { return }
        var minLatitude = first.latitude
        var maxLatitude = first.latitude
        var minLongitude = first.longitude
        var maxLongitude = first.longitude
        for coordinate in coordinates.dropFirst() {
            minLatitude = min(minLatitude, coordinate.latitude)
            maxLatitude = max(maxLatitude, coordinate.latitude)
            minLongitude = min(minLongitude, coordinate.longitude)
            maxLongitude = max(maxLongitude, coordinate.longitude)
        }
        let region = MKCoordinateRegion(
            center: CLLocationCoordinate2D(
                latitude: (minLatitude + maxLatitude) / 2,
                longitude: (minLongitude + maxLongitude) / 2
            ),
            span: MKCoordinateSpan(
                latitudeDelta: max((maxLatitude - minLatitude) * 1.45, 0.08),
                longitudeDelta: max((maxLongitude - minLongitude) * 1.45, 0.08)
            )
        )
        applyCamera(region)
    }

    private func applyCamera(_ region: MKCoordinateRegion, animated: Bool = true) {
        cameraUpdateRevision += 1
        let revision = cameraUpdateRevision
        isApplyingCameraUpdate = true
        let update = { position = .region(region) }
        if animated { withAnimation(.easeInOut) { update() } }
        else { update() }
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(900))
            if revision == cameraUpdateRevision { isApplyingCameraUpdate = false }
        }
    }

    /// Move the camera to the current curated focus, zoomed to a neighborhood span.
    private func recenterOnFocus(force: Bool = false, animated: Bool = true) {
        guard let focus = mapModel.focus, let key = coordinateKey else { return }
        guard force || key != lastCenteredCoordinateKey else { return }
        lastCenteredCoordinateKey = key

        userHasMovedMap = false
        applyCamera(
            MKCoordinateRegion(
                center: focus.coordinate,
                span: MKCoordinateSpan(latitudeDelta: 0.03, longitudeDelta: 0.03)
            ),
            animated: animated
        )
    }
}

/// A Wanderlog-style teardrop pin: dark circle with the category icon, white ring,
/// and a pointer tail. Grows and tints when selected.

// MARK: - Map control surfaces

private extension View {
    /// Floating map controls: Wabi-Sabi keeps the Liquid Glass it has always used;
    /// other themes get the minimal opaque surface from the redesign.
    func mapControlSurface<S: InsettableShape>(in shape: S, interactive: Bool = true) -> some View {
        modifier(MapControlSurface(shape: shape, interactive: interactive))
    }

    func mapChipLabel() -> some View {
        font(.app(.subheadline, .medium))
            .padding(.horizontal, 14)
            .frame(minHeight: 36)
    }

    /// Selected chips invert to the primary ink so state reads without an accent fill.
    @ViewBuilder
    func mapChipSurface(isSelected: Bool) -> some View {
        if isSelected {
            foregroundStyle(Color(uiColor: .systemBackground))
                .background(Color.primary, in: .capsule)
        } else {
            mapControlSurface(in: .capsule)
        }
    }
}

private struct MapControlSurface<S: InsettableShape>: ViewModifier {
    let shape: S
    let interactive: Bool
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast

    func body(content: Content) -> some View {
        if ThemeManager.shared.selection.usesSoftElevation {
            content.glassEffect(interactive ? .regular.interactive() : .regular, in: shape)
        } else {
            content
                .background(Theme.surface.opacity(0.95), in: shape)
                .overlay {
                    // Dark map tiles swallow a dark surface's shadow; a faint rim keeps
                    // the edge. Increased contrast gets the full separator in both modes.
                    shape.strokeBorder(rimColor, lineWidth: 1)
                }
                .shadow(color: .black.opacity(colorScheme == .dark ? 0.35 : 0.08), radius: 14, y: 5)
        }
    }

    private var rimColor: Color {
        if colorSchemeContrast == .increased { return Theme.separator }
        return colorScheme == .dark ? .white.opacity(0.08) : .clear
    }
}
