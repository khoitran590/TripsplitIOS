import SwiftUI

// MARK: - Expense Detail

struct ExpenseDetailView: View {
    @Environment(TripStore.self) private var store
    let tripID: Trip.ID
    let expense: Expense

    @State private var commentText = ""
    @State private var editingExpense: Expense?
    @State private var isSharingToFeed = false
    @State private var sharedToFeedFeedback: ActionFeedback?
    @FocusState private var commentFieldFocused: Bool

    private var trip: Trip? { store.trip(tripID) }

    private var currentExpense: Expense? {
        trip?.expenses.first { $0.id == expense.id }
    }

    private var comments: [ExpenseComment] {
        trip?.comments[expense.id.uuidString] ?? []
    }

    private var canModify: Bool {
        guard let trip else { return false }
        return store.isCreator(of: trip) || expense.payerID == store.currentUser.id
    }

    var body: some View {
        ZStack {
            LinearGradient(
                colors: Theme.sheetGradient,
                startPoint: .top, endPoint: .bottom
            )
            .ignoresSafeArea()

            ScrollView {
                VStack(spacing: Theme.Space.section) {
                    summaryCard
                    receiptItemsCard
                    if let trip { participantsCard(trip) }
                    commentsCard
                }
                .padding()
                .padding(.bottom, 24)
            }
        }
        .navigationTitle(expense.title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if canModify {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Edit") { editingExpense = currentExpense ?? expense }
                }
            }
        }
        .sheet(item: $editingExpense) { exp in
            AddExpenseView(tripID: tripID, editing: exp)
        }
    }

    private var summaryCard: some View {
        let exp = currentExpense ?? expense
        let payer = trip?.members.first { $0.id == exp.payerID }
        let me = store.currentUser.id

        return TripCard(title: "Details", icon: "info.circle.fill") {
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text(money(exp.amount, trip?.currencyCode ?? "USD"))
                        .font(Theme.Typography.amount)
                    Text(exp.date.formatted(date: .long, time: .omitted))
                        .font(Theme.Typography.secondary)
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }

            Divider()

            HStack(spacing: 10) {
                if let payer {
                    avatar(payer, size: 30)
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text("Paid by").font(Theme.Typography.metadata).foregroundStyle(.secondary)
                    Text(LocalizedStringKey(payer.map { $0.id == me ? "You" : $0.name } ?? "—"))
                        .font(Theme.Typography.rowTitle)
                }
                Spacer()
            }

            if exp.receiptURL != nil || !exp.items.isEmpty {
                HStack(spacing: 6) {
                    Image(systemName: "doc.text.viewfinder")
                    Text(exp.items.isEmpty ? "Receipt attached" : "Receipt • \(exp.items.count) item\(exp.items.count == 1 ? "" : "s")")
                }
                .font(.app(.caption, .medium))
                .foregroundStyle(.secondary)
            }

            if let location = exp.location {
                Label(location.address ?? location.name, systemImage: "mappin.and.ellipse")
                    .font(.app(.caption, .medium))
                    .foregroundStyle(.secondary)
            }

            Divider()

            HStack(spacing: 10) {
                Button {
                    Task { await shareExpenseToFeed(exp) }
                } label: {
                    HStack(spacing: 6) {
                        if isSharingToFeed {
                            ProgressView().controlSize(.small)
                        } else {
                            Image(systemName: "photo.on.rectangle.angled")
                        }
                        Text("Share to Trip Feed")
                    }
                    .font(Theme.Typography.rowTitle)
                    .foregroundStyle(Theme.accent)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(Theme.accent.opacity(0.12), in: .capsule)
                }
                .buttonStyle(.plain)
                .disabled(isSharingToFeed)

                Spacer(minLength: 0)
            }

            if let sharedToFeedFeedback {
                ActionFeedbackView(feedback: sharedToFeedFeedback)
            }
        }
    }

    private func shareExpenseToFeed(_ exp: Expense) async {
        guard !isSharingToFeed else { return }
        isSharingToFeed = true
        sharedToFeedFeedback = nil
        defer { isSharingToFeed = false }
        do {
            try await store.shareExpenseToFeed(exp, in: tripID)
            sharedToFeedFeedback = .success(String(localized: "Shared to Trip Feed."))
        } catch {
            sharedToFeedFeedback = .failure((error as? AuthError)?.message ?? String(localized: "Couldn't share to Trip Feed."))
        }
    }

    /// The scanned/entered line items with their prices, plus tax/tip and a total, so the
    /// breakdown behind an itemized expense is visible instead of just an item count.
    @ViewBuilder
    private var receiptItemsCard: some View {
        let exp = currentExpense ?? expense
        let currency = trip?.currencyCode ?? "USD"
        if !exp.items.isEmpty {
            TripCard(title: "Receipt Items", icon: "list.bullet.rectangle.fill") {
                ForEach(exp.items) { item in
                    HStack(spacing: 10) {
                        Text(item.name)
                            .font(Theme.Typography.secondary)
                            .lineLimit(1)
                        Spacer(minLength: 8)
                        Text(money(item.price, currency))
                            .font(.app(.subheadline, .medium))
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    }
                }

                if exp.tax > 0 || exp.tip > 0 {
                    Divider()
                    if exp.tax > 0 { receiptTotalRow(label: "Tax", value: money(exp.tax, currency)) }
                    if exp.tip > 0 { receiptTotalRow(label: "Tip", value: money(exp.tip, currency)) }
                }

                Divider()
                receiptTotalRow(label: "Total", value: money(exp.amount, currency), emphasized: true)
            }
        }
    }

    private func receiptTotalRow(label: LocalizedStringKey, value: String, emphasized: Bool = false) -> some View {
        HStack {
            Text(label)
                .font(.app(.subheadline, emphasized ? .semibold : .regular))
                .foregroundStyle(emphasized ? .primary : .secondary)
            Spacer()
            Text(value)
                .font(.app(.subheadline, emphasized ? .bold : .medium))
                .foregroundStyle(emphasized ? .primary : .secondary)
                .monospacedDigit()
        }
    }

    private func participantsCard(_ trip: Trip) -> some View {
        let exp = currentExpense ?? expense
        let me = store.currentUser.id

        return TripCard(title: "Split", icon: "person.2.fill") {
            ForEach(trip.members) { member in
                let share = trip.share(for: member.id, in: exp)
                if share > 0.005 {
                    HStack(spacing: 10) {
                        avatar(member, size: 30)
                        Text(LocalizedStringKey(member.id == me ? "You" : member.name))
                            .font(.app(.subheadline, .medium))
                        Spacer()
                        Text(money(share, trip.currencyCode))
                            .font(Theme.Typography.rowTitle)
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
    }

    private var commentsCard: some View {
        TripCard(title: "Comments (\(comments.count))", icon: "bubble.left.and.bubble.right.fill") {
            if comments.isEmpty {
                Text("No comments yet")
                    .font(Theme.Typography.secondary)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.vertical, 8)
            } else {
                ForEach(comments) { comment in
                    commentRow(comment)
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
                    addComment()
                } label: {
                    Image(systemName: "arrow.up.circle.fill")
                        .font(.app(size: 32))
                        .foregroundStyle(Theme.accent)
                }
                .buttonStyle(.plain)
                .disabled(commentText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                .opacity(commentText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? 0.4 : 1)
            }
        }
    }

    private func commentRow(_ comment: ExpenseComment) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                let member = trip?.members.first { $0.id == comment.authorID }
                if let member {
                    avatar(member, size: 24)
                }
                Text(LocalizedStringKey(comment.authorID == store.currentUser.id ? "You" : comment.authorName))
                    .font(.app(.caption, .semibold))
                Spacer()
                Text(comment.date.formatted(date: .abbreviated, time: .shortened))
                    .font(.app(.caption2))
                    .foregroundStyle(.tertiary)

                if comment.authorID == store.currentUser.id || (trip.map { store.isCreator(of: $0) } ?? false) {
                    Button {
                        store.deleteComment(comment.id, from: expense.id, in: tripID)
                    } label: {
                        Image(systemName: "trash")
                            .font(.app(.caption2))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }
            }

            Text(comment.text)
                .font(Theme.Typography.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.vertical, 4)
    }

    private func addComment() {
        let text = commentText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        store.addComment(text, to: expense.id, in: tripID)
        commentText = ""
        commentFieldFocused = false
    }
}
