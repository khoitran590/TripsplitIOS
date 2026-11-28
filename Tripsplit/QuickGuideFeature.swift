import SwiftUI

/// Targets shared by the manual guide and the returning-user refresher.
enum QuickGuideAction: Equatable {
    case createTrip, openTrip, addExpense, members, balances, practice
}

enum QuickGuideTopic: String, CaseIterable, Identifiable {
    case trips, expenses, balances, planning
    var id: String { rawValue }
    var title: LocalizedStringKey {
        switch self {
        case .trips: "Create or join a trip"
        case .expenses: "Add and split an expense"
        case .balances: "Understand balances and repay"
        case .planning: "Discover & plan itineraries"
        }
    }
    var icon: String {
        switch self {
        case .trips: "person.2"
        case .expenses: "doc.viewfinder"
        case .balances: "arrow.left.arrow.right"
        case .planning: "map"
        }
    }
    var navigationTitle: LocalizedStringKey {
        switch self {
        case .trips: "Trips"
        case .expenses: "Expenses"
        case .balances: "Balances"
        case .planning: "Planning"
        }
    }
}

struct QuickGuideView: View {
    var hasTrip = false
    var canCreateTrip = false
    var initialTopic: QuickGuideTopic? = nil
    var onAction: ((QuickGuideAction) -> Void)?
    @Environment(\.dismiss) private var dismiss
    @State private var path: [QuickGuideTopic]
    @State private var openedAt = Date()
    @State private var topicOpenedAt = Date()
    @State private var activeTopic: QuickGuideTopic?
    @State private var reviewedTopics: Set<QuickGuideTopic> = []
    @State private var didTakeAction = false

    init(
        hasTrip: Bool = false,
        canCreateTrip: Bool = false,
        initialTopic: QuickGuideTopic? = nil,
        onAction: ((QuickGuideAction) -> Void)? = nil
    ) {
        self.hasTrip = hasTrip
        self.canCreateTrip = canCreateTrip
        self.initialTopic = initialTopic
        self.onAction = onAction
        _path = State(initialValue: initialTopic.map { [$0] } ?? [])
    }

    var body: some View {
        NavigationStack(path: $path) {
            List {
                Section {
                    Text("Pick a task for a quick refresher. You can return to this guide anytime.")
                    ForEach(QuickGuideTopic.allCases) { topic in
                        NavigationLink(value: topic) {
                            Label(topic.title, systemImage: topic.icon)
                                .padding(.vertical, 6)
                        }
                    }
                }
                if let onAction {
                    Section {
                        Button("Try a practice trip") { recordAction(.practice); onAction(.practice) }
                            .frame(minHeight: 44)
                    } footer: {
                        Text("Practice uses sample data. It does not change your account or send payments.")
                    }
                }
            }
            .navigationTitle("Quick guide")
            .navigationDestination(for: QuickGuideTopic.self) { topic in
                topicPage(topic)
            }
            .toolbar { closeToolbar }
            .accessibilityIdentifier("quick-guide")
        }
        .onAppear {
            openedAt = Date()
            OnboardingAnalytics.shared.record(.guideOpened, source: .guide)
        }
        .onDisappear {
            if !didTakeAction { OnboardingAnalytics.shared.record(.guideDismissed, source: .guide, topic: activeTopic?.rawValue, elapsed: Date().timeIntervalSince(openedAt)) }
        }
    }

    private func topicPage(_ topic: QuickGuideTopic) -> some View {
        List {
            switch topic {
            case .trips:
                Section("Start a trip") {
                    Text("Pick a name and currency to start. You can add dates, a personal budget, and a cover photo anytime.")
                    if canCreateTrip { action("Create a trip", .createTrip) }
                }
                Section("Bring your tripmates") {
                    Text("Add names right away to split bills on your phone, or open Members & invitations to share an invite link so friends can join from their own accounts.")
                    if hasTrip { action("Open members & invitations", .members) }
                }
                Section("Join a friend's trip") {
                    Text("Open a friend's invite link, sign in or create an account, and tap Join Trip to sync live expenses and balances.")
                }
            case .expenses:
                Section("Who paid?") {
                    Text("Tap Add expense in your trip. Enter the amount, choose who paid the bill, and select Split with group to divide the cost among participants.")
                }
                Section("Scan and review") {
                    Text("Scan a paper receipt or pick a photo to extract every line item, tax, and tip automatically. You can use on-device scanning or cloud assistance when asked, then adjust any item before saving.")
                }
                Section("Choose who shares it") {
                    Text("Split equally, pick specific tripmates, enter exact amounts or percentages, or assign receipt items individually. Check the per-person share preview before saving.")
                    if hasTrip { action("Add an expense", .addExpense) }
                    else if canCreateTrip { action("Create a trip first", .createTrip) }
                }
            case .balances:
                Section("Read your balance") {
                    Text("You owe is what you need to pay back. Owed to you is what tripmates need to pay you. Because each trip tracks its own debts, both numbers can be above zero at the same time.")
                    Text("Your Trips dashboard converts totals into your home currency. Open any trip to view balances in that trip's native currency.")
                }
                Section("Record a repayment") {
                    Text("Tap a suggested transfer in Balances, pay your friend outside TripSplit, and record the amount and method. TripSplit tracks repayments; it does not transfer money.")
                    Text("Recorded payments stay pending until the recipient taps Confirm paid. Only confirmed payments reduce the remaining balance.")
                    if hasTrip { action("View balances", .balances) }
                }
            case .planning:
                Section("Explore & save guides") {
                    Text("Browse curated city guides and community itineraries on Explore. Save destinations you like or turn any guide into an editable trip plan with one tap.")
                }
                Section("Build days & view on Map") {
                    Text("Organize stops by day, optionally use AI itinerary planning when enabled, and inspect your stops, saved places, and spending locations on the Map tab.")
                    if canCreateTrip { action("Create a trip", .createTrip) }
                }
                Section("Share memories in Trip Feed") {
                    Text("Inside any trip, switch to Feed to post photos, run quick group polls, or share an expense summary with your tripmates.")
                }
            }
            Section {
                Button(reviewedTopics.contains(topic) ? "Task reviewed" : "I've reviewed this task") {
                    reviewedTopics.insert(topic)
                    OnboardingAnalytics.shared.record(.guideTopicCompleted, source: .guide, topic: topic.rawValue, elapsed: Date().timeIntervalSince(topicOpenedAt))
                }
                .disabled(reviewedTopics.contains(topic))
                .frame(minHeight: 44)
            }
        }
        .onAppear {
            activeTopic = topic
            topicOpenedAt = Date()
            OnboardingAnalytics.shared.record(.guideTopicOpened, source: .guide, topic: topic.rawValue)
        }
        .navigationTitle(topic.navigationTitle)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { closeToolbar }
    }

    @ToolbarContentBuilder private var closeToolbar: some ToolbarContent {
        ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
    }

    private func recordAction(_ action: QuickGuideAction) {
        didTakeAction = true
        OnboardingAnalytics.shared.record(.guideAction, source: .guide, topic: String(describing: action))
    }

    @ViewBuilder private func action(_ title: LocalizedStringKey, _ action: QuickGuideAction) -> some View {
        if let onAction {
            Button(title) { recordAction(action); onAction(action) }.frame(minHeight: 44)
        }
    }
}

/// Presents each action only after the guide has actually dismissed. Practice
/// owns value data only; the real store is never injected into that experience.
private struct QuickGuidePresentation: ViewModifier {
    @Binding var isPresented: Bool
    var tripID: Trip.ID?
    var initialTopic: QuickGuideTopic? = nil
    @Environment(TripStore.self) private var store
    @Environment(AuthStore.self) private var auth
    @Environment(OnboardingCoordinator.self) private var onboarding
    @State private var pendingAction: QuickGuideAction?
    @State private var showCreate = false
    @State private var showPractice = false
    @State private var destination: GuideTripDestination?
    @State private var createdTripID: Trip.ID?

    func body(content: Content) -> some View {
        content
            .onChange(of: isPresented) { _, presented in if presented { onboarding.guideOpened() } }
            .sheet(isPresented: $isPresented, onDismiss: routeAction) {
                QuickGuideView(
                    hasTrip: tripID != nil || !store.myTrips.isEmpty,
                    canCreateTrip: auth.isAuthenticated,
                    initialTopic: initialTopic,
                    onAction: { action in pendingAction = action; isPresented = false }
                )
            }
            .sheet(isPresented: $showPractice) {
                PracticeTripView(
                    onCreateRealTrip: auth.isAuthenticated ? { showCreate = true } : nil,
                    onPracticeCompleted: {
                        OnboardingAnalytics.shared.record(.practiceCompleted, source: .guide)
                    }
                )
            }
            .sheet(isPresented: $showCreate, onDismiss: {
                if let id = createdTripID {
                    createdTripID = nil
                    destination = GuideTripDestination(id: id, action: .openTrip)
                }
            }) {
                AddTripView { createdTripID = $0.id }
            }
            .sheet(item: $destination) { target in
                if target.action == .addExpense { AddExpenseView(tripID: target.id) }
                else { TripDetailView(tripID: target.id, initialGuideAction: target.action) }
            }
    }

    private func routeAction() {
        guard let action = pendingAction else { return }
        pendingAction = nil
        switch action {
        case .practice: showPractice = true
        case .createTrip: showCreate = auth.isAuthenticated
        default:
            if let id = tripID ?? store.recommendedTrip?.id {
                destination = GuideTripDestination(id: id, action: action)
            }
        }
    }
}

struct GuideTripDestination: Identifiable {
    let id: Trip.ID
    var action: QuickGuideAction = .openTrip
}

extension View {
    func quickGuide(isPresented: Binding<Bool>, tripID: Trip.ID? = nil, initialTopic: QuickGuideTopic? = nil) -> some View {
        modifier(QuickGuidePresentation(isPresented: isPresented, tripID: tripID, initialTopic: initialTopic))
    }
}

struct FirstTripChecklist: View {
    let trip: Trip
    let userID: Person.ID
    var isCreator: Bool = true
    var needsDisplayName: Bool = false
    var onMembers: () -> Void
    var onExpense: () -> Void
    var onBalances: () -> Void
    var onSetName: (() -> Void)? = nil
    @AppStorage private var visible: Bool

    static func key(userID: Person.ID, tripID: Trip.ID) -> String {
        "tripsplit.firstExpense.\(userID.uuidString.lowercased()).\(tripID.uuidString.lowercased())"
    }

    init(trip: Trip, userID: Person.ID, isCreator: Bool = true, needsDisplayName: Bool = false,
         onMembers: @escaping () -> Void, onExpense: @escaping () -> Void,
         onBalances: @escaping () -> Void, onSetName: (() -> Void)? = nil) {
        self.trip = trip
        self.userID = userID
        self.isCreator = isCreator
        self.needsDisplayName = needsDisplayName
        self.onMembers = onMembers
        self.onExpense = onExpense
        self.onBalances = onBalances
        self.onSetName = onSetName
        _visible = AppStorage(wrappedValue: false, Self.key(userID: userID, tripID: trip.id))
    }

    private var completedSteps: Int {
        (trip.members.count > 1 ? 1 : 0) + (trip.expenses.isEmpty ? 0 : 1)
    }

    /// Member-facing balance summary computed strictly via `SplitEngine` (`trip.settlements()`).
    private var memberBalanceSummary: LocalizedStringKey {
        guard !trip.expenses.isEmpty else {
            return "No expenses logged yet. Add one anytime or check back as your group spends."
        }
        let settlements = trip.settlements()
        let owed = SplitEngine.roundToTwo(
            settlements.filter { $0.from.id == userID }.reduce(0) { $0 + $1.amount }
        )
        let credit = SplitEngine.roundToTwo(
            settlements.filter { $0.to.id == userID }.reduce(0) { $0 + $1.amount }
        )
        if owed >= 0.005 {
            return "Your current balance: you owe \(money(owed, trip.currencyCode))."
        } else if credit >= 0.005 {
            return "Your current balance: you're owed \(money(credit, trip.currencyCode))."
        }
        return "You're all settled up in this trip so far."
    }

    var body: some View {
        if visible {
            if isCreator {
                organizerChecklist
            } else {
                memberOrientationCard
            }
        }
    }

    private var organizerChecklist: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Quick setup")
                        .font(.app(.headline)).accessibilityAddTraits(.isHeader)
                    Text("\(completedSteps) of 3 steps complete")
                        .font(Theme.Typography.metadata)
                        .foregroundStyle(Theme.textSecondary)
                }
                Spacer()
                Button { visible = false } label: {
                    Image(systemName: "xmark").frame(width: 44, height: 44)
                }
                .accessibilityLabel("Dismiss setup checklist")
            }
            Button(action: onMembers) {
                checklistBentoTile(
                    done: trip.members.count > 1,
                    title: trip.members.count > 1 ? "Tripmates added — send invite link" : "Add or invite tripmates",
                    icon: trip.members.count > 1 ? "checkmark.circle.fill" : "person.badge.plus"
                )
            }
            .buttonStyle(.plain)
            Button(action: onExpense) {
                checklistBentoTile(
                    done: !trip.expenses.isEmpty,
                    title: trip.expenses.isEmpty ? "Add your first expense" : "Expense saved — add another",
                    icon: trip.expenses.isEmpty ? "plus.circle.fill" : "checkmark.circle.fill"
                )
            }
            .buttonStyle(.plain)
            if !trip.expenses.isEmpty {
                Button {
                    visible = false
                    OnboardingAnalytics.shared.record(.checklistCompleted, source: .trip, userID: userID)
                    onBalances()
                } label: {
                    checklistBentoTile(
                        done: false,
                        title: "See who owes what",
                        icon: "arrow.left.arrow.right.circle.fill"
                    )
                }
                .buttonStyle(.plain)
            }
        }
        .font(.app(.subheadline))
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .homePanel(cornerRadius: Theme.cardRadius)
        .accessibilityIdentifier("first-expense-checklist")
    }

    private var memberOrientationCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("You joined \(trip.name)")
                        .font(.app(.headline))
                        .accessibilityAddTraits(.isHeader)
                    Text(memberBalanceSummary)
                        .font(Theme.Typography.metadata)
                        .foregroundStyle(Theme.textSecondary)
                }
                Spacer(minLength: 8)
                Button { visible = false } label: {
                    Image(systemName: "xmark").frame(width: 44, height: 44)
                }
                .accessibilityLabel("Dismiss trip welcome card")
            }
            if needsDisplayName, let onSetName {
                Button(action: onSetName) {
                    checklistBentoTile(
                        done: false,
                        title: "Set your display name",
                        icon: "person.crop.circle.badge.plus"
                    )
                }
                .buttonStyle(.plain)
            }
            Button(action: onExpense) {
                checklistBentoTile(
                    done: false,
                    title: "Add an expense you paid",
                    icon: "plus.circle.fill"
                )
            }
            .buttonStyle(.plain)
            Button {
                visible = false
                onBalances()
            } label: {
                checklistBentoTile(
                    done: false,
                    title: "See trip balances",
                    icon: "arrow.left.arrow.right.circle.fill"
                )
            }
            .buttonStyle(.plain)
        }
        .font(.app(.subheadline))
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .homePanel(cornerRadius: Theme.cardRadius)
        .accessibilityIdentifier("member-orientation-card")
    }

    private func checklistBentoTile(done: Bool, title: LocalizedStringKey, icon: String) -> some View {
        HStack(spacing: 10) {
            Image(systemName: icon)
                .foregroundStyle(done ? Theme.positive : Theme.accent)
            Text(title)
                .font(Theme.Typography.rowTitle)
                .foregroundStyle(Theme.ink)
            Spacer(minLength: 4)
            Image(systemName: "chevron.right")
                .font(.app(.caption2, .bold))
                .foregroundStyle(Theme.textSecondary)
        }
        .padding(.horizontal, 12)
        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
        .background(done ? Theme.positive.opacity(0.1) : Theme.fieldBackground, in: .rect(cornerRadius: 12))
        .contentShape(.rect)
    }
}
