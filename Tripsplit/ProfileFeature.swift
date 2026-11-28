import SwiftUI
import MapKit

// MARK: - Profile tab

/// Root of the Profile dock tab: hosts the profile page in its own navigation
/// stack, or a sign-in prompt while signed out (mirroring the Explore tab lock).
struct ProfileScreen: View {
    @Environment(AuthStore.self) private var auth
    @State private var showSignIn = false
    /// Switches the dock to the Trips tab, where balances live.
    var onOpenTrips: (() -> Void)? = nil

    var body: some View {
        NavigationStack {
            if auth.isAuthenticated {
                ProfileDetailView(onOpenTrips: onOpenTrips)
            } else {
                ZStack {
                    AppBackground()
                    VStack(spacing: 16) {
                        Image(systemName: "person.crop.circle.badge.questionmark")
                            .font(.app(size: 40))
                            .foregroundStyle(.secondary)
                        Text("Your profile lives here")
                            .font(.app(.title3, .semibold))
                        Text("Sign in to set up your photo, bio, and the places you've been.")
                            .font(.app(.subheadline))
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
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
                    .padding(.horizontal, 32)
                }
                .sheet(isPresented: $showSignIn) {
                    AuthenticationSheet(reason: "Sign in to create your profile and share trips with friends.")
                }
            }
        }
    }
}

// MARK: - Profile page ("Show profile")

/// The user's own profile: the same showcase friends see (cover, identity, travel notes,
/// places, badges, trips) plus the owner-only parts — setup checklist, stats, friends,
/// saved places and balances. "Viewing as Friends" swaps in exactly the friends' page.
struct ProfileDetailView: View {
    @Environment(TripStore.self) private var store
    @Environment(FriendsStore.self) private var friends
    @Environment(ExploreMapModel.self) private var mapModel

    @State private var editorTarget: EditProfileTarget?
    @State private var showSettings = false
    @State private var selectedTrip: Trip?
    @State private var selectedDestination: Destination?
    @State private var showSavedPlaces = false
    @State private var checklistDismissed = false
    /// A friend's profile opened from the Friends rail.
    @State private var viewingProfile: SharedProfileLink?
    /// Set when "Share card" is picked; the sheet renders the picture from it.
    @State private var shareCard: ShareCardItem?
    @State private var showCoverPicker = false
    /// The passport cover share cards are printed on, shared with `ProfileShareSheet`.
    @AppStorage("shareCardCover") private var shareCardCover: ShareCardCover = .federal
    @State private var audience: ProfileAudience = .me
    @State private var showMomentsPicker = false
    @AppStorage("displayCurrency") private var displayCurrency = "USD"
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.colorScheme) private var colorScheme
    @State private var tripFilter: ProfileTripFilter = .all
    /// Opens the Trips tab from the private balances row. Nil where the profile is pushed
    /// from Settings rather than hosted by the dock, which hides the row.
    var onOpenTrips: (() -> Void)? = nil

    private var visitedPlaces: [VisitedPlace] { store.profileVisitedPlaces }

    /// Every trip the user is on — organized or joined — newest first: the profile's
    /// trips rail, and the one set both the "Trips" and "Days away" stats count, so the
    /// two can't disagree. Archived trips are excluded (via `store.myTrips`) so the rail
    /// matches the Trips tab. Friends still see only trips the user created
    /// (`profile_by_token`), until the shared profile gains joined trips too.
    private var myTrips: [Trip] {
        store.myTrips
            .sorted { ($0.startDate ?? .distantPast) > ($1.startDate ?? .distantPast) }
    }

    private func organizedTrips(in trips: [Trip]) -> [Trip] {
        trips.filter { $0.creatorID == store.currentUser.id }
    }

    private func joinedTrips(in trips: [Trip]) -> [Trip] {
        trips.filter { $0.creatorID != store.currentUser.id }
    }

    private func filteredTrips(in trips: [Trip]) -> [Trip] {
        switch tripFilter {
        case .all: trips
        case .organized: organizedTrips(in: trips)
        case .joined: joinedTrips(in: trips)
        }
    }

    /// The numbers behind the stats card, computed from a single snapshot of places and trips.
    private func computeStats(places: [VisitedPlace], regions: Set<String>, trips: [Trip]) -> ProfileStats {
        var stats = ProfileStats()
        stats.places = places.count
        stats.countries = regions.count
        stats.trips = trips.count
        stats.days = ProfileStats.daysAway(in: trips)
        return stats
    }

    /// Every number the passport card can headline, keyed by the stat the owner can pick.
    private func computePassportStatValues(
        stats: ProfileStats,
        regions: Set<String>,
        trips: [Trip]
    ) -> [PassportStat: Int] {
        let companions = Set(trips.flatMap { $0.members.map(\.id) }).subtracting([store.currentUser.id])
        return [
            .countries: stats.countries, .trips: stats.trips, .days: stats.days, .places: stats.places,
            .continents: PassportStat.continentCount(forRegionCodes: regions),
            .travelFriends: companions.count,
            .longestTrip: trips.map { ProfileStats.daysAway(in: [$0]) }.max() ?? 0,
            .bucketList: store.userProfile.showcase.bucketList.count,
        ]
    }

    /// Curated guides the user saved on Explore, resolved back to their catalog entries.
    private var savedDestinations: [Destination] {
        store.userProfile.savedDestinationIDs.reversed().compactMap { id in
            Destination.all.first { $0.id == id }
        }
    }

    var body: some View {
        ScrollView {
            // Photo, name, bio, the counts and the money are one hero unit rather than
            // four separately-boxed cards with 24pt between them — the old layout put
            // 16pt of card padding on either side of every gap, which read as windows
            // stacked inside windows.
            VStack(spacing: 22) {
                switch audience {
                case .friends:
                    ProfileShowcaseContent(profile: friendsPreview) {
                        friendsPreviewBanner
                    }
                case .me:
                    let places = visitedPlaces
                    let sortedTrips = myTrips
                    let regions = Set(places.compactMap { PlaceRegion.isoCode(forRegionIn: $0.name) })
                    let currentStats = computeStats(places: places, regions: regions, trips: sortedTrips)

                    ProfileHeader(person: store.currentUser, imageData: store.profileImageData,
                                  name: displayName, showcase: store.userProfile.showcase,
                                  bio: store.userProfile.bio,
                                  birthday: store.userProfile.dateOfBirth.map {
                                      MonthDay(date: $0, calendar: UserProfile.dobCalendar)
                                  },
                                  onEditPhoto: { editorTarget = EditProfileTarget(section: .photo) },
                                  onEditCover: { showCoverPicker = true })

                    profileActions(stats: currentStats, places: places, regions: regions, trips: sortedTrips)

                    if !currentStats.isEmpty {
                        statsCard(currentStats)
                    }

                    IncomingFriendRequestsSection()

                    setupChecklist(placesCount: places.count)

                    placesSection(places)

                    tripsSection(sortedTrips)

                    FriendsSection(showsIncomingRequests: false) { token in
                        viewingProfile = SharedProfileLink(token: token)
                    }

                    let notes = store.userProfile.showcase.answeredPrompts
                    if !notes.isEmpty {
                        TravelNotesSection(notes: notes)
                    }

                    momentsSection

                    bucketListSection

                    badgesSection(currentStats)

                    privateSection(hasTrips: !sortedTrips.isEmpty)
                }
            }
            .padding()
            .padding(.bottom, 80) // Clearance for the floating dock.
        }
        .background { AppBackground() }
        .navigationTitle("Profile")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            // Settings used to be reachable only from the Explore tab, which left the
            // Profile tab with no route to sign-out, currency, appearance or language.
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    showSettings = true
                } label: {
                    Image(systemName: "gearshape")
                }
                .accessibilityLabel("Settings")
            }
        }
        .refreshable {
            await store.loadProfileFromCloud()
            await store.loadFromCloud(forceRefresh: true)
            await friends.refresh()
        }
        .task { await friends.refresh() }
        // Rates back the converted figure on the balances row.
        .task { await store.refreshRates() }
        .task(id: store.currentUser.id) {
            checklistDismissed = UserDefaults.standard.bool(forKey: checklistDismissedKey)
        }
        // The profile's cover is the share card's cover too. `ProfileShareSheet` reads the
        // device setting, so it follows the profile; a cover picked on this device before
        // covers were saved to the profile is carried up once.
        .onChange(of: store.userProfile.showcase.cover, initial: true) { _, cover in
            if cover != nil {
                shareCardCover = store.userProfile.showcase.passportCover
            } else if shareCardCover != .federal {
                store.updateShowcase { $0.cover = shareCardCover.rawValue }
            }
        }
        .sheet(item: $editorTarget) { target in
            EditProfileView(initialSection: target.section)
        }
        // `showsProfileLink: false` — the profile page is already on screen behind this
        // sheet, so Settings must not offer to push another copy of it.
        .sheet(isPresented: $showSettings) {
            SettingsScreen(showsProfileLink: false)
                // Mirrors this screen's colour mode so the Appearance picker applies live
                // (see the matching sheet in `RecScreen`).
                .preferredColorScheme(colorScheme)
        }
        .sheet(item: $selectedTrip) { trip in
            TripDetailView(tripID: trip.id)
        }
        .sheet(item: $selectedDestination) { destination in
            NavigationStack {
                DestinationDetailView(
                    destination: destination,
                    isSaved: store.userProfile.savedDestinationIDs.contains(destination.id),
                    onToggleSave: { toggleSavedDestination(destination) }
                )
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done") { selectedDestination = nil }
                    }
                }
            }
        }
        .sheet(item: $viewingProfile) { link in
            NavigationStack {
                SharedProfileView(token: link.token)
            }
        }
        .sheet(isPresented: $showMomentsPicker) {
            MomentsPicker()
        }
        .sheet(item: $shareCard) { card in
            ProfileShareSheet(card: card)
        }
        .sheet(isPresented: $showCoverPicker) {
            ShareCardCoverPicker(cover: coverBinding)
                .presentationDetents([.height(320)])
        }
        .sheet(isPresented: $showSavedPlaces) {
            ProfileSavedPlacesSheet(
                destinations: savedDestinations,
                mapPlaces: store.userProfile.savedMapPlaces,
                onSelectDestination: { destination in
                    showSavedPlaces = false
                    selectedDestination = destination
                },
                onSelectMapPlace: { place in
                    showSavedPlaces = false
                    mapModel.showSavedPlace(place)
                }
            )
        }
    }

    /// Sharing a profile two ways: the deep link (only useful to someone who has the
    /// app) and a rendered card that reads as a picture anywhere it's posted.
    @ViewBuilder
    private func shareMenu(
        stats: ProfileStats,
        places: [VisitedPlace],
        regions: Set<String>,
        trips: [Trip]
    ) -> some View {
        Menu {
            // The old "Preview shared profile" fetched the owner's own link, which the
            // server answers unfiltered for its owner — it showed hidden sections.
            Button {
                audience = .friends
            } label: {
                Label("See what friends see", systemImage: "eye")
            }
            if let url = friends.shareURL() {
                ShareLink(item: url, subject: Text(verbatim: store.currentUser.name),
                          message: Text(profileInvite)) {
                    Label("Share Link", systemImage: "link")
                }
            }
            Button {
                shareCard = ShareCardItem(
                    name: store.currentUser.name.isEmpty ? "TripSplit User" : store.currentUser.name,
                    imageData: store.profileImageData,
                    avatarPath: store.currentUser.avatarURL,
                    statValues: computePassportStatValues(stats: stats, regions: regions, trips: trips),
                    places: places,
                    shareURL: friends.shareURL()
                )
            } label: {
                Label("Share Card", systemImage: "photo")
            }
        } label: {
            Label("Share", systemImage: "square.and.arrow.up")
                .font(.app(.subheadline, .semibold))
                .foregroundStyle(Theme.accent)
                .frame(maxWidth: .infinity, minHeight: 44)
        }
        .controlSurface(in: .capsule)
        .accessibilityLabel("Share profile")
    }

    /// Labeled Edit and Share, under the identity. They replaced two unlabeled toolbar
    /// glyphs that sat beside Settings.
    private func profileActions(
        stats: ProfileStats,
        places: [VisitedPlace],
        regions: Set<String>,
        trips: [Trip]
    ) -> some View {
        let layout = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(spacing: 10))
            : AnyLayout(HStackLayout(spacing: 10))
        return layout {
            Button { editorTarget = EditProfileTarget(section: nil) } label: {
                Text("Edit profile")
                    .font(.app(.subheadline, .semibold))
                    .foregroundStyle(Theme.onAccent)
                    .frame(maxWidth: .infinity, minHeight: 44)
            }
            .buttonStyle(.plain)
            .actionFill(tint: Theme.accent)

            shareMenu(stats: stats, places: places, regions: regions, trips: trips)
        }
    }

    private var checklistDismissedKey: String {
        "profileChecklistDismissed_\(store.currentUser.id.uuidString.lowercased())"
    }

    private func toggleSavedDestination(_ destination: Destination) {
        var ids = store.userProfile.savedDestinationIDs
        if let index = ids.firstIndex(of: destination.id) {
            ids.remove(at: index)
        } else {
            ids.append(destination.id)
        }
        store.updateSavedPlaces(destinationIDs: ids)
    }

    /// Steps a new profile is still missing, shown until every one is done or dismissed so
    /// a fresh account gets a to-do list instead of a page of zeros.
    @ViewBuilder
    private func setupChecklist(placesCount: Int) -> some View {
        let steps: [(title: LocalizedStringKey, done: Bool, section: EditProfileSection)] = [
            ("Add a photo", store.profileImageData != nil || store.currentUser.avatarURL != nil, .photo),
            ("Pick your travel style", !store.userProfile.showcase.knownStyles.isEmpty, .styles),
            ("Answer a travel prompt", !store.userProfile.showcase.answeredPrompts.isEmpty, .notes),
            ("Add 3 places you've been", placesCount >= 3, .places),
        ]
        let hasFriend = !friends.friends.isEmpty
        let doneCount = steps.filter(\.done).count + (hasFriend ? 1 : 0)
        let total = steps.count + 1
        if !checklistDismissed, doneCount < total {
            VStack(alignment: .leading, spacing: 14) {
                HStack(alignment: .top, spacing: 8) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Make it yours")
                            .font(.app(.title3, .bold))
                            .foregroundStyle(Theme.ink)
                        Text("Friends see this page when you share your link.")
                            .font(.app(.subheadline))
                            .foregroundStyle(Theme.textSecondary)
                    }
                    Spacer(minLength: 0)
                    Button {
                        withAnimation(.snappy) {
                            checklistDismissed = true
                            UserDefaults.standard.set(true, forKey: checklistDismissedKey)
                        }
                    } label: {
                        Image(systemName: "xmark")
                            .font(.app(.footnote, .bold))
                            .foregroundStyle(.secondary)
                            .frame(width: 28, height: 28)
                            .background(Theme.fieldBackground, in: .circle)
                            .frame(minWidth: 44, minHeight: 44)
                            .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                    .padding(-8)
                    .accessibilityLabel("Dismiss setup checklist")
                }
                HStack(spacing: 10) {
                    ProgressView(value: Double(doneCount), total: Double(total))
                        .tint(Theme.accent)
                    Text("\(doneCount) of \(total)")
                        .font(.app(.footnote, .semibold))
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
                VStack(spacing: 0) {
                    ForEach(Array(steps.enumerated()), id: \.offset) { _, step in
                        Button { editorTarget = EditProfileTarget(section: step.section) } label: {
                            checklistRow(step.title, done: step.done)
                        }
                        .buttonStyle(.plain)
                        .disabled(step.done)
                        Divider()
                    }
                    if let url = friends.shareURL(), !hasFriend {
                        ShareLink(item: url, subject: Text(verbatim: store.currentUser.name),
                                  message: Text(profileInvite)) {
                            checklistRow("Add a friend", done: false)
                        }
                        .buttonStyle(.plain)
                    } else {
                        checklistRow("Add a friend", done: hasFriend)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .panelPadding(horizontal: 16, vertical: 16)
            .homePanel(cornerRadius: Theme.cardRadius)
        }
    }

    private func checklistRow(_ title: LocalizedStringKey, done: Bool) -> some View {
        HStack(spacing: 12) {
            Image(systemName: done ? "checkmark.circle.fill" : "circle")
                .font(.app(.title3))
                .foregroundStyle(done ? Theme.positive : Color.secondary)
            Text(title)
                .font(.app(.body, done ? .regular : .semibold))
                .foregroundStyle(done ? Theme.textSecondary : Theme.ink)
                .strikethrough(done)
            Spacer(minLength: 0)
            if !done {
                Image(systemName: "chevron.right")
                    .font(.app(.footnote, .bold))
                    .foregroundStyle(.tertiary)
            }
        }
        .frame(minHeight: 48)
        .contentShape(.rect)
        .accessibilityElement(children: .combine)
        .accessibilityValue(done ? Text("Done") : Text(""))
    }

    private var displayName: String {
        store.currentUser.name.isEmpty ? String(localized: "TripSplit User") : store.currentUser.name
    }

    /// This profile exactly as `profile_by_token` would hand it to a friend.
    private var friendsPreview: PublicProfile {
        PublicProfile.preview(of: store.userProfile, user: store.currentUser, trips: store.trips)
    }

    private var friendsPreviewBanner: some View {
        HStack(spacing: 12) {
            Image(systemName: "eye.fill")
                .font(.app(.subheadline, .semibold))
                .foregroundStyle(Theme.accent)
                .accessibilityHidden(true)
            Text("Viewing as friends. Balances, friends and saved places stay private.")
                .font(.app(.footnote))
                .foregroundStyle(Theme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 4)
            Button {
                withAnimation(.snappy) { audience = .me }
            } label: {
                Text("Done")
                    .font(.app(.footnote, .semibold))
                    .foregroundStyle(Theme.onAccent)
                    .padding(.horizontal, 14)
                    .frame(minHeight: 34)
                    .background(Theme.accent, in: .capsule)
                    .frame(minHeight: 44)
                    .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Exit friends preview")
        }
        .panelPadding(horizontal: 14, vertical: 10)
        .homePanel(cornerRadius: Theme.cardRadius)
    }

    /// Picking a cover saves it to the profile (friends see it on the banner) and to the
    /// device setting the share card is printed from.
    private var coverBinding: Binding<ShareCardCover> {
        Binding {
            store.userProfile.showcase.passportCover
        } set: { cover in
            shareCardCover = cover
            store.updateShowcase { $0.cover = cover.rawValue }
        }
    }

    /// Picked trip-feed photos, shown once the owner has chosen moments.
    @ViewBuilder
    private var momentsSection: some View {
        let moments = store.userProfile.showcase.moments
        if !moments.isEmpty {
            MomentsSection(moments: moments) {
                Button("Edit") { showMomentsPicker = true }
                    .font(.app(.subheadline, .semibold))
                    .frame(minHeight: 44)
            }
        }
    }

    /// Places the user wants to go, with a one-tap switch for whether friends see it
    /// (hidden by default).
    @ViewBuilder
    private var bucketListSection: some View {
        let places = store.userProfile.showcase.bucketList
        if !places.isEmpty {
            let shared = store.userProfile.visibility.bucketList
            BucketListSection(places: places) {
                Button {
                    store.updateVisibility { $0.bucketList.toggle() }
                } label: {
                    Label(shared ? "Friends can see" : "Only you",
                          systemImage: shared ? "eye.fill" : "eye.slash.fill")
                        .font(.app(.caption, .semibold))
                        .foregroundStyle(shared ? Theme.accent : Theme.textSecondary)
                        .padding(.horizontal, 10)
                        .frame(minHeight: 32)
                        .background(Theme.fieldBackground, in: .capsule)
                        .frame(minHeight: 44)
                        .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Bucket list visibility")
                .accessibilityValue(shared ? Text("Friends can see") : Text("Only you"))
                .accessibilityHint(shared ? Text("Hides it from friends") : Text("Shows it to friends"))
            }
        }
    }

    /// Every earned badge, the one closest to done, and pins for what friends see.
    @ViewBuilder
    private func badgesSection(_ stats: ProfileStats) -> some View {
        let earned = ProfileBadge.earned(for: stats)
        let next = ProfileBadge.nextUp(for: stats).map { badge in
            let progress = badge.progress(stats)
            return (badge: badge, current: progress.current, target: progress.target)
        }
        if !earned.isEmpty {
            BadgesSection(badges: earned, pinned: store.userProfile.showcase.pinned, next: next) { badge in
                store.updateShowcase { showcase in
                    if let index = showcase.pinnedBadges.firstIndex(of: badge.rawValue) {
                        showcase.pinnedBadges.remove(at: index)
                    } else if showcase.pinnedBadges.count < ProfileBadge.pinLimit {
                        showcase.pinnedBadges.append(badge.rawValue)
                    }
                }
            }
        }
    }

    /// The four counts as icon tiles in one card.
    private func statsCard(_ stats: ProfileStats) -> some View {
        let layout = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(spacing: 16))
            : AnyLayout(HStackLayout(spacing: 0))
        return layout {
            statTile(icon: "globe.americas.fill", value: stats.countries, label: "Countries")
            statTile(icon: "mappin.and.ellipse", value: stats.places, label: "Places")
            statTile(icon: "suitcase.fill", value: stats.trips, label: "Trips")
            statTile(icon: "calendar", value: stats.days, label: "Days away")
        }
        .frame(maxWidth: .infinity)
        .panelPadding(horizontal: 12, vertical: 16)
        .homePanel(cornerRadius: Theme.cardRadius)
    }

    private func statTile(icon: String, value: Int, label: LocalizedStringKey) -> some View {
        VStack(spacing: 6) {
            Image(systemName: icon)
                .font(.app(.subheadline, .semibold))
                .foregroundStyle(Theme.accent)
                .frame(width: 36, height: 36)
                .background(Theme.accent.opacity(0.12), in: .circle)
            Text(verbatim: "\(value)")
                .font(.app(.title2, .bold))
                .foregroundStyle(Theme.ink)
                .monospacedDigit()
            Text(label)
                .font(.app(.caption2, .semibold))
                .foregroundStyle(Theme.textSecondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .combine)
    }

    /// Owner-only rows grouped under one quiet "Only you see this" footer: Balances
    /// (linking to the Trips tab) and Saved places (opening the saved bookmarks sheet).
    @ViewBuilder
    private func privateSection(hasTrips: Bool) -> some View {
        let hasBalances = onOpenTrips != nil && hasTrips
        let savedCount = store.userProfile.savedMapPlaces.count + savedDestinations.count
        let hasSaved = savedCount > 0
        if hasBalances || hasSaved {
            VStack(alignment: .leading, spacing: 8) {
                Label("Only you see this", systemImage: "lock.fill")
                    .font(.app(.footnote, .semibold))
                    .foregroundStyle(.secondary)
                VStack(spacing: 0) {
                    if let onOpenTrips, hasTrips {
                        let totals = store.homeTotals(in: displayCurrency)
                        Button(action: onOpenTrips) {
                            HStack(spacing: 12) {
                                Text("Balances")
                                    .font(.app(.body))
                                    .foregroundStyle(Theme.ink)
                                Spacer(minLength: 8)
                                Group {
                                    if totals.youOwe > 0 {
                                        Text("You owe \(formattedMoney(totals.youOwe, displayCurrency))")
                                            .foregroundStyle(Theme.negative)
                                    } else if totals.owedToYou > 0 {
                                        Text("Owed to you \(formattedMoney(totals.owedToYou, displayCurrency))")
                                            .foregroundStyle(Theme.positive)
                                    } else {
                                        Text("Settled up")
                                            .foregroundStyle(.secondary)
                                    }
                                }
                                .font(.app(.subheadline, .semibold))
                                .monospacedDigit()
                                Image(systemName: "chevron.right")
                                    .font(.app(.footnote, .bold))
                                    .foregroundStyle(.tertiary)
                            }
                            .frame(minHeight: 52)
                            .padding(.horizontal, 16)
                            .contentShape(.rect)
                        }
                        .buttonStyle(.plain)
                        .accessibilityHint("Opens the Trips tab")
                    }
                    if hasBalances && hasSaved {
                        Divider().padding(.leading, 16)
                    }
                    if hasSaved {
                        Button { showSavedPlaces = true } label: {
                            HStack(spacing: 12) {
                                Text("Saved places")
                                    .font(.app(.body))
                                    .foregroundStyle(Theme.ink)
                                Spacer(minLength: 8)
                                Text(verbatim: "\(savedCount)")
                                    .font(.app(.subheadline, .semibold))
                                    .foregroundStyle(.secondary)
                                    .monospacedDigit()
                                Image(systemName: "chevron.right")
                                    .font(.app(.footnote, .bold))
                                    .foregroundStyle(.tertiary)
                            }
                            .frame(minHeight: 52)
                            .padding(.horizontal, 16)
                            .contentShape(.rect)
                        }
                        .buttonStyle(.plain)
                        .accessibilityHint("Shows your saved guides and map bookmarks")
                    }
                }
                .homePanel(cornerRadius: Theme.cardRadius)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    /// Section heading: title, a quiet count, and an optional trailing control.
    private func sectionHeading(_ title: LocalizedStringKey, count: Int,
                                @ViewBuilder trailing: () -> some View = { EmptyView() }) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(title)
                .font(.app(.title3, .bold))
                .foregroundStyle(Theme.ink)
            if count > 0 {
                Text(verbatim: "\(count)")
                    .font(.app(.footnote, .semibold))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
            Spacer()
            trailing()
        }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
    }

    private func headingDisc(_ icon: String) -> some View {
        Image(systemName: icon)
            .font(.app(.footnote, .bold))
            .foregroundStyle(.primary)
            .frame(width: 30, height: 30)
            .background(Theme.fieldBackground, in: .circle)
            .frame(minWidth: 44, minHeight: 44)
            .contentShape(.rect)
    }

    private func formattedMoney(_ value: Double, _ code: String) -> String {
        value.formatted(.currency(code: code).precision(.fractionLength(value < 1000 ? 2 : 0)))
    }

    @ViewBuilder
    private func placesSection(_ places: [VisitedPlace]) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            PlacesShowcaseSection(title: "Where I've been", places: places,
                                  favorite: store.userProfile.showcase.favoritePlace,
                                  memory: store.userProfile.showcase.favoriteMemory) {
                Button { editorTarget = EditProfileTarget(section: .places) } label: { headingDisc("plus") }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Add visited places")
            }

            if places.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Add places you've visited or set a location on your trips.")
                        .font(.app(.subheadline))
                        .foregroundStyle(Theme.textSecondary)
                    Button("Add visited places") { editorTarget = EditProfileTarget(section: .places) }
                        .font(.app(.subheadline, .semibold))
                        .frame(minHeight: 44)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private func tripsSection(_ trips: [Trip]) -> some View {
        let organized = organizedTrips(in: trips)
        let joined = joinedTrips(in: trips)
        VStack(alignment: .leading, spacing: 12) {
            sectionHeading("Trips", count: trips.count)

            // The section used to vanish entirely when empty, unlike Places and Friends
            // above it, so a new account's profile just stopped mid-page.
            if trips.isEmpty {
                Text("Trips you create or join show up here. Start one from the Trips tab.")
                    .font(.app(.subheadline))
                    .foregroundStyle(.secondary)
            } else {
                // Only worth offering when there's something to tell apart.
                if !organized.isEmpty && !joined.isEmpty {
                    tripFilterChips(allCount: trips.count, organizedCount: organized.count, joinedCount: joined.count)
                }
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 12) {
                        ForEach(filteredTrips(in: trips)) { trip in
                            Button { selectedTrip = trip } label: {
                                ProfileTripCard(trip: trip)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, 16)
                }
                .padding(.horizontal, -16)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func tripFilterChips(allCount: Int, organizedCount: Int, joinedCount: Int) -> some View {
        HStack(spacing: 8) {
            ForEach(ProfileTripFilter.allCases) { filter in
                let selected = tripFilter == filter
                let count = switch filter {
                case .all: allCount
                case .organized: organizedCount
                case .joined: joinedCount
                }
                Button { tripFilter = filter } label: {
                    HStack(spacing: 5) {
                        Text(filter.label)
                        if filter != .all {
                            Text(verbatim: "\(count)").monospacedDigit()
                        }
                    }
                    .font(.app(.footnote, .semibold))
                    .foregroundStyle(selected ? Theme.onAccent : Theme.ink)
                    .padding(.horizontal, 14)
                    .frame(minHeight: 36)
                }
                .buttonStyle(.plain)
                .background {
                    if selected {
                        Capsule().fill(Theme.accent)
                    } else {
                        Capsule().fill(Theme.fieldBackground)
                    }
                }
                .contentShape(.capsule)
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
    }
}

/// Which of the user's trips the profile's trips rail shows.
enum ProfileTripFilter: CaseIterable, Identifiable {
    case all, organized, joined

    var id: Self { self }

    var label: LocalizedStringKey {
        switch self {
        case .all: "All"
        case .organized: "Organized"
        case .joined: "Joined"
        }
    }
}

/// Whose eyes the Profile tab shows the page through.
enum ProfileAudience: Hashable {
    case me, friends
}

private struct EditProfileTarget: Identifiable {
    let id = UUID()
    let section: EditProfileSection?
}

/// Sheet presenting the user's private bookmarks from Explore and Map, tucked behind the
/// "Saved places" row in the Profile tab's "Only you see this" footer.
private struct ProfileSavedPlacesSheet: View {
    @Environment(TripStore.self) private var store
    @Environment(\.dismiss) private var dismiss

    let destinations: [Destination]
    let mapPlaces: [SavedMapPlace]
    let onSelectDestination: (Destination) -> Void
    let onSelectMapPlace: (SavedMapPlace) -> Void

    private let columns = [GridItem(.adaptive(minimum: 120), spacing: 14, alignment: .top)]

    var body: some View {
        NavigationStack {
            Group {
                if destinations.isEmpty && mapPlaces.isEmpty {
                    ContentUnavailableView("No saved places", systemImage: "bookmark",
                                           description: Text("Guides you save on Explore and places you bookmark on the Map show up here."))
                } else {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 24) {
                            if !destinations.isEmpty {
                                VStack(alignment: .leading, spacing: 12) {
                                    Text("Saved guides")
                                        .font(.app(.title3, .bold))
                                        .foregroundStyle(Theme.ink)
                                        .accessibilityAddTraits(.isHeader)
                                    LazyVGrid(columns: columns, alignment: .leading, spacing: 16) {
                                        ForEach(destinations) { destination in
                                            Button { onSelectDestination(destination) } label: {
                                                SavedDestinationCard(destination: destination)
                                            }
                                            .buttonStyle(.plain)
                                            .contextMenu {
                                                Button("Add to bucket list") {
                                                    addToBucketList("\(destination.city), \(destination.country)")
                                                }
                                                Button("Remove", role: .destructive) {
                                                    store.updateSavedPlaces(
                                                        destinationIDs: store.userProfile.savedDestinationIDs
                                                            .filter { $0 != destination.id }
                                                    )
                                                }
                                            }
                                        }
                                    }
                                }
                            }
                            if !mapPlaces.isEmpty {
                                VStack(alignment: .leading, spacing: 12) {
                                    Text("Map bookmarks")
                                        .font(.app(.title3, .bold))
                                        .foregroundStyle(Theme.ink)
                                        .accessibilityAddTraits(.isHeader)
                                    LazyVGrid(columns: columns, alignment: .leading, spacing: 16) {
                                        ForEach(mapPlaces) { place in
                                            Button { onSelectMapPlace(place) } label: {
                                                SavedMapPlaceCard(place: place)
                                            }
                                            .buttonStyle(.plain)
                                            .contextMenu {
                                                Button("Remove", role: .destructive) {
                                                    store.updateSavedPlaces(
                                                        mapKeys: store.userProfile.savedPlaceKeys.filter { $0 != place.key },
                                                        mapPlaces: mapPlaces.filter { $0.key != place.key }
                                                    )
                                                }
                                            }
                                        }
                                    }
                                }
                            }
                        }
                        .padding()
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background { AppBackground() }
            .navigationTitle("Saved places")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }

    private func addToBucketList(_ name: String) {
        store.updateShowcase { showcase in
            guard showcase.bucketList.count < ProfileShowcase.bucketLimit,
                  !showcase.bucketList.contains(where: { $0.caseInsensitiveCompare(name) == .orderedSame })
            else { return }
            showcase.bucketList.append(name)
        }
    }
}

/// Picks up to `ProfileShowcase.momentLimit` of the user's own trip-feed photos for the
/// profile. Only the owner's photos are offered — never someone else's from a shared
/// trip — and only the picked ones become visible outside their trip.
struct MomentsPicker: View {
    @Environment(TripStore.self) private var store
    @Environment(\.dismiss) private var dismiss

    @State private var candidates: [ProfileMoment] = []
    /// Picked paths, in pick order (the order the profile shows them).
    @State private var picked: [String] = []
    @State private var isLoading = true
    @State private var loadError: String?

    private let columns = Array(repeating: GridItem(.flexible(), spacing: 4), count: 3)

    var body: some View {
        NavigationStack {
            Group {
                if isLoading {
                    ProgressView()
                } else if let loadError {
                    ContentUnavailableView {
                        Label("Couldn't load your photos", systemImage: "exclamationmark.triangle")
                    } description: {
                        Text(verbatim: loadError)
                    } actions: {
                        Button("Try Again") { Task { await load() } }
                    }
                } else if candidates.isEmpty {
                    ContentUnavailableView("No photos yet", systemImage: "photo.on.rectangle",
                                           description: Text("Photos you post in your trip feeds show up here."))
                } else {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 12) {
                            Text("Pick up to \(ProfileShowcase.momentLimit). Friends see only the photos you pick, even from trips they weren't on.")
                                .font(.app(.footnote))
                                .foregroundStyle(Theme.textSecondary)
                            LazyVGrid(columns: columns, spacing: 4) {
                                ForEach(candidates, id: \.path) { moment in
                                    tile(moment)
                                }
                            }
                        }
                        .padding()
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background { AppBackground() }
            .navigationTitle("Moments")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") { save() }
                        .disabled(isLoading || loadError != nil)
                }
            }
            .task { await load() }
        }
    }

    private func tile(_ moment: ProfileMoment) -> some View {
        let index = picked.firstIndex(of: moment.path)
        let isFull = picked.count >= ProfileShowcase.momentLimit
        return Button {
            if let index {
                picked.remove(at: index)
            } else if !isFull {
                picked.append(moment.path)
            }
        } label: {
            MomentTile(moment: moment)
                .overlay(alignment: .topTrailing) {
                    ZStack {
                        Circle().fill(index == nil ? Color.black.opacity(0.3) : Theme.accent)
                        Circle().stroke(.white, lineWidth: 1.5)
                        if let index {
                            Text(verbatim: "\(index + 1)")
                                .font(.app(.caption, .bold))
                                .foregroundStyle(Theme.onAccent)
                        }
                    }
                    .frame(width: 26, height: 26)
                    .padding(6)
                }
                .opacity(index == nil && isFull ? 0.5 : 1)
        }
        .buttonStyle(.plain)
        .disabled(index == nil && isFull)
        .accessibilityAddTraits(index == nil ? [] : .isSelected)
    }

    private func load() async {
        isLoading = true
        loadError = nil
        do {
            candidates = try await store.myFeedPhotos()
            // Keep earlier picks that still exist; a deleted post's photo drops out.
            let available = Set(candidates.map(\.path))
            picked = store.userProfile.showcase.moments.map(\.path).filter(available.contains)
        } catch {
            loadError = (error as? AuthError)?.message ?? String(localized: "Check your connection and try again.")
        }
        isLoading = false
    }

    private func save() {
        let chosen = picked.compactMap { path in candidates.first { $0.path == path } }
        store.updateShowcase { $0.moments = chosen }
        dismiss()
    }
}
