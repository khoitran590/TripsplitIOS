import SwiftUI

extension AuthStore {
    var communityAuthorID: UUID? {
        session.flatMap { TripStore.userID(fromJWT: $0.accessToken) }
    }
}

nonisolated struct CommunityDraftRecord: Identifiable, Codable, Equatable {
    var draft: CommunityTripDraft
    var step = 0
    var coverJPEG: Data?
    var modifiedAt = Date()

    var id: UUID { draft.guideID }
}

/// Drafts are protected local files, scoped to the account that authored them.
/// A record contains just the publication draft, with no reference to a private trip.
struct CommunityDraftLibrary {
    let accountID: UUID
    var root = URL.applicationSupportDirectory.appendingPathComponent("CommunityGuideDrafts", isDirectory: true)

    private var directory: URL {
        root.appendingPathComponent(accountID.uuidString.lowercased(), isDirectory: true)
    }

    private func url(for id: UUID) -> URL {
        directory.appendingPathComponent(id.uuidString.lowercased()).appendingPathExtension("json")
    }

    private func recordFiles() throws -> [URL] {
        guard FileManager.default.fileExists(atPath: directory.path) else { return [] }
        return try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "json" }
    }

    func hasDrafts() throws -> Bool { try !recordFiles().isEmpty }

    func records() throws -> [CommunityDraftRecord] {
        try recordFiles().map { file in
            try JSONDecoder().decode(CommunityDraftRecord.self, from: Data(contentsOf: file))
        }.sorted { $0.modifiedAt > $1.modifiedAt }
    }

    func save(_ record: CommunityDraftRecord) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var directory = directory
        var attributes = URLResourceValues()
        attributes.isExcludedFromBackup = true
        try directory.setResourceValues(attributes)
        let data = try JSONEncoder().encode(record)
        try data.write(to: url(for: record.id), options: [.atomic, .completeFileProtection])
    }

    func delete(_ id: UUID) throws {
        let file = url(for: id)
        if FileManager.default.fileExists(atPath: file.path) {
            try FileManager.default.removeItem(at: file)
        }
    }

    func purge() throws {
        if FileManager.default.fileExists(atPath: directory.path) {
            try FileManager.default.removeItem(at: directory)
        }
    }
}

extension CommunityTripDraft {
    /// Copy only explicitly selected recommendations. Notes, costs, the title,
    /// and all other private trip fields stay outside the publication draft.
    init(itinerary: Itinerary, selected: Set<ItineraryStop.ID>, includeLocation: Set<ItineraryStop.ID>) {
        self.init()
        days = min(max(itinerary.days.count, 1), 30)
        places = []
        restaurants = []
        for stop in itinerary.days.flatMap(\.sortedStops) where selected.contains(stop.id) {
            var entry = CommunityGuideEntry()
            entry.name = stop.name
            if includeLocation.contains(stop.id) {
                entry.address = stop.address
                entry.latitude = stop.coordinate?.latitude
                entry.longitude = stop.coordinate?.longitude
                entry.placeIdentifier = stop.placeIdentifier
            }
            if stop.kind == .restaurant {
                restaurants.append(entry)
            } else {
                places.append(entry)
            }
        }
        if places.isEmpty { places = [CommunityGuideEntry()] }
        if restaurants.isEmpty { restaurants = [CommunityGuideEntry()] }
    }
}

struct TripGuideSelectionView: View {
    @Environment(\.dismiss) private var dismiss
    let itinerary: Itinerary
    let onContinue: (CommunityDraftRecord) -> Void
    @State private var selected = Set<ItineraryStop.ID>()
    @State private var includesLocation = Set<ItineraryStop.ID>()

    private var stops: [ItineraryStop] { itinerary.days.flatMap(\.sortedStops) }
    private var selectedRestaurants: Int { stops.filter { $0.kind == .restaurant && selected.contains($0.id) }.count }
    private var selectedPlaces: Int { selected.count - selectedRestaurants }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Text("Choose the stops to share. You can write public notes and add a cover photo in the guide editor.")
                        .foregroundStyle(Theme.textSecondary)
                    Text("Map locations are optional. Include them only for places you want people to find.")
                        .foregroundStyle(Theme.textSecondary)
                }
                if stops.isEmpty {
                    ContentUnavailableView(
                        "No stops to share", systemImage: "mappin.slash",
                        description: Text("Add stops to the itinerary before creating a guide from it.")
                    )
                }
                ForEach(Array(itinerary.days.enumerated()), id: \.element.id) { index, day in
                    if !day.stops.isEmpty {
                        Section("Day \(index + 1)") {
                            ForEach(day.sortedStops) { stop in
                                stopRow(stop)
                            }
                        }
                    }
                }
                if selectedPlaces == 20 || selectedRestaurants == 20 {
                    Text("A guide can have up to 20 places and 20 restaurants.")
                        .foregroundStyle(Theme.textSecondary)
                }
            }
            .navigationTitle("Choose stops to share")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
            .safeAreaInset(edge: .bottom) {
                Button("Continue to guide") {
                    let draft = CommunityTripDraft(itinerary: itinerary, selected: selected, includeLocation: includesLocation)
                    onContinue(CommunityDraftRecord(draft: draft))
                }
                .buttonStyle(AppActionStyle())
                .disabled(selected.isEmpty)
                .padding(.horizontal, 20)
                .padding(.vertical, 10)
                .background(.regularMaterial)
            }
        }
    }

    private func stopRow(_ stop: ItineraryStop) -> some View {
        let included = selected.contains(stop.id)
        let canInclude = included || (stop.kind == .restaurant ? selectedRestaurants : selectedPlaces) < 20
        return VStack(alignment: .leading, spacing: 8) {
            Toggle(isOn: Binding(
                get: { selected.contains(stop.id) },
                set: { include in
                    if include { selected.insert(stop.id) }
                    else {
                        selected.remove(stop.id)
                        includesLocation.remove(stop.id)
                    }
                }
            )) {
                Label {
                    Text(verbatim: stop.name)
                } icon: {
                    Image(systemName: stop.kind.icon)
                }
            }
            .disabled(!canInclude)
            if included, stop.coordinate != nil || stop.placeIdentifier != nil || stop.address?.isEmpty == false {
                Toggle("Include map location", isOn: Binding(
                    get: { includesLocation.contains(stop.id) },
                    set: { include in
                        if include { includesLocation.insert(stop.id) }
                        else { includesLocation.remove(stop.id) }
                    }
                ))
                if includesLocation.contains(stop.id), let address = stop.address {
                    Text(verbatim: address).foregroundStyle(Theme.textSecondary)
                }
            }
        }
    }
}

struct CommunityPublicGuidePreview: View {
    let guide: CommunityTripGuide
    var cover: UIImage?

    var body: some View {
        List {
            Section {
                CommunityGuideCard(guide: guide, coverPhoto: cover)
                    .frame(maxWidth: .infinity)
                LabeledContent("Travel style") {
                    Text(LocalizedStringKey(guide.style))
                }
                if guide.budgetUSD > 0 {
                    LabeledContent("Estimated trip budget", value: guide.budgetUSD.formatted(.currency(code: "USD")))
                }
                Text("This guide and your display name will be visible to anyone in Explore.")
                    .foregroundStyle(Theme.textSecondary)
            }
            recommendations("Things to do", stops: guide.places)
            recommendations("Restaurants", stops: guide.restaurants)
            if !guide.bestBase.isEmpty || !guide.gettingAround.isEmpty || !guide.bookFirst.isEmpty || !guide.plannerNote.isEmpty {
                Section("Local tips") {
                    if !guide.bestBase.isEmpty { tip("Where to stay", text: guide.bestBase) }
                    if !guide.gettingAround.isEmpty { tip("Getting around", text: guide.gettingAround) }
                    if !guide.bookFirst.isEmpty { tip("What to book first", text: guide.bookFirst) }
                    if !guide.plannerNote.isEmpty { tip("Local note", text: guide.plannerNote) }
                }
            }
        }
        .accessibilityIdentifier("community-public-preview")
        .navigationTitle("Public preview")
        .navigationBarTitleDisplayMode(.inline)
    }

    @ViewBuilder
    private func recommendations(_ title: LocalizedStringKey, stops: [CommunityTripGuide.Stop]) -> some View {
        if !stops.isEmpty {
            Section(title) {
                ForEach(stops) { stop in
                    VStack(alignment: .leading, spacing: 4) {
                        Text(verbatim: stop.name).font(Theme.Typography.rowTitle)
                        if !stop.detail.isEmpty { Text(verbatim: stop.detail) }
                        if let address = stop.address, !address.isEmpty {
                            Text(verbatim: address).foregroundStyle(Theme.textSecondary)
                        } else if stop.latitude != nil || stop.placeIdentifier != nil {
                            Label("Map location included", systemImage: "mappin")
                                .foregroundStyle(Theme.textSecondary)
                        }
                        Text(LocalizedStringKey(stop.cost)).foregroundStyle(Theme.textSecondary)
                    }
                }
            }
        }
    }

    private func tip(_ title: LocalizedStringKey, text: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(Theme.Typography.rowTitle)
            Text(verbatim: text)
        }
    }
}

struct MyCommunityGuidesView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(AuthStore.self) private var auth
    @Environment(TripStore.self) private var store
    @Environment(CommunityTripsModel.self) private var model
    let ownerID: UUID

    @State private var drafts: [CommunityDraftRecord] = []
    @State private var catalog = CommunityGuideCatalog()
    @State private var editor: Editor?
    @State private var pendingRemoval: Editor?
    @State private var actionError: String?
    @State private var draftsUnavailable = false
    @State private var isRemoving = false
    @State private var refresh = UUID()

    private enum Editor: Identifiable {
        case draft(CommunityDraftRecord)
        case published(CommunityTripGuide)

        var id: UUID {
            switch self {
            case .draft(let record): record.id
            case .published(let guide): guide.id
            }
        }
    }

    private struct PublishedRequest: Equatable {
        let query: CommunityGuideCatalog.Request
        let refresh: UUID
    }

    private var library: CommunityDraftLibrary { .init(accountID: ownerID) }
    private var request: CommunityGuideCatalog.Request {
        .init(text: "", accessToken: auth.session?.accessToken, authorID: ownerID)
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    if draftsUnavailable {
                        Button("Retry loading drafts", action: loadDrafts)
                    } else if drafts.isEmpty {
                        Text("No drafts yet").foregroundStyle(Theme.textSecondary)
                    }
                    ForEach(drafts) { record in
                        Button {
                            editor = .draft(record)
                        } label: {
                            VStack(alignment: .leading, spacing: 4) {
                                if record.draft.trimmedTitle.isEmpty { Text("Untitled guide") }
                                else { Text(verbatim: record.draft.trimmedTitle) }
                                Text(record.modifiedAt, format: .dateTime.month(.abbreviated).day().hour().minute())
                                    .font(Theme.Typography.metadata)
                                    .foregroundStyle(Theme.textSecondary)
                            }
                            .frame(minHeight: 44)
                        }
                        .swipeActions(allowsFullSwipe: false) {
                            Button("Delete draft", role: .destructive) { pendingRemoval = .draft(record) }
                        }
                    }
                } header: {
                    Text("Private drafts")
                } footer: {
                    Text("Drafts are saved on this device. Signing out removes them.")
                }
                Section("Published") {
                    ForEach(catalog.guides) { guide in
                        Button {
                            model.remember(guide)
                            editor = .published(guide)
                        } label: {
                            CommunityGuideRow(guide: guide)
                        }
                        .swipeActions(allowsFullSwipe: false) {
                            Button("Delete guide", role: .destructive) { pendingRemoval = .published(guide) }
                        }
                    }
                    if catalog.isLoading || catalog.request == nil {
                        ProgressView("Loading your guides…")
                    } else if catalog.failed {
                        Button("Retry loading guides") { loadMore(more: catalog.hasMore) }
                    } else if catalog.hasMore {
                        Button("Load more guides") { loadMore(more: true) }
                    } else if catalog.guides.isEmpty {
                        Text("No published guides yet").foregroundStyle(Theme.textSecondary)
                    }
                }
            }
            .disabled(isRemoving)
            .navigationTitle("My Guides")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } }
                ToolbarItem(placement: .primaryAction) {
                    Button("New guide", systemImage: "plus") {
                        editor = .draft(.init(draft: .init()))
                    }
                }
            }
        }
        .onAppear(perform: loadDrafts)
        .task(id: PublishedRequest(query: request, refresh: refresh)) {
            guard auth.communityAuthorID == ownerID else { return }
            await catalog.load(request, using: store)
        }
        .onChange(of: auth.communityAuthorID) { _, id in
            if id != ownerID { dismiss() }
        }
        .sheet(item: $editor, onDismiss: loadDrafts) { item in
            switch item {
            case .draft(let record):
                let saved = drafts.contains { $0.id == record.id }
                CommunityTripSubmissionView(ownerID: ownerID, record: saved ? record : nil) { draft, cover in
                    try await model.publish(draft, coverJPEG: cover, authorID: ownerID, using: store)
                    refresh = UUID()
                }
            case .published(let guide):
                CommunityTripSubmissionView(ownerID: ownerID, guide: guide) { draft, cover in
                    try await model.update(draft, guideID: guide.id, coverJPEG: cover, using: store)
                    refresh = UUID()
                }
            }
        }
        .confirmationDialog("Delete this guide?", isPresented: Binding(
            get: { pendingRemoval != nil },
            set: { if !$0 { pendingRemoval = nil } }
        ), titleVisibility: .visible, presenting: pendingRemoval) { item in
            Button("Delete", role: .destructive) { remove(item) }
            Button("Cancel", role: .cancel) {}
        } message: { item in
            switch item {
            case .draft:
                Text("This removes the private draft from this device.")
            case .published:
                Text("This removes the guide from Explore. Travelers keep any itineraries they already copied.")
            }
        }
        .alert("Couldn’t delete the guide", isPresented: Binding(
            get: { actionError != nil },
            set: { if !$0 { actionError = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: { Text(verbatim: actionError ?? "") }
    }

    private func loadDrafts() {
        guard auth.communityAuthorID == ownerID else { return }
        do {
            drafts = try library.records()
            draftsUnavailable = false
        } catch {
            draftsUnavailable = true
        }
    }

    private func loadMore(more: Bool) {
        guard auth.communityAuthorID == ownerID else { return }
        let request = request
        Task { await catalog.load(request, using: store, more: more) }
    }

    private func remove(_ item: Editor) {
        guard !isRemoving, auth.communityAuthorID == ownerID else { return }
        isRemoving = true
        Task {
            defer { isRemoving = false }
            do {
                switch item {
                case .draft(let record):
                    try library.delete(record.id)
                    loadDrafts()
                case .published(let guide):
                    model.remember(guide)
                    try await model.delete(guide.id, using: store)
                    refresh = UUID()
                }
            } catch {
                actionError = (error as? AuthError)?.message ?? String(localized: "Please try again.")
            }
        }
    }
}
