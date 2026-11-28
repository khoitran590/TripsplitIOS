import SwiftUI

/// Value-only sandbox: no auth, repositories, persistence, global caches, or real
/// TripStore. Ending the presentation simply discards this independent value.
struct PracticeTrip {
    var trip: Trip
    var draft: ExpenseDraft

    init() {
        let people = [Person(name: "You", color: .blue), Person(name: "Jamie", color: .orange), Person(name: "Sam", color: .green)]
        trip = Trip(name: "Practice weekend", currencyCode: "USD", creatorID: people[0].id,
                    members: people, budgets: [:], allowMembersToPayForOthers: true)
        draft = ExpenseDraft(trip: trip, currentUserID: people[0].id, startWithFullSplit: true,
                             prefillTitle: "Dinner", prefillAmount: 60)
    }

    mutating func useSampleReceipt() {
        draft = ExpenseDraft(trip: trip, currentUserID: trip.creatorID, startWithFullSplit: true)
        draft.title = "Sample dinner receipt"
        draft.items = [ReceiptItem(name: "Noodles", price: 30), ReceiptItem(name: "Dumplings", price: 12), ReceiptItem(name: "Drinks", price: 9)]
        draft.taxText = "4.08"
        draft.tipText = "7.65"
    }

    @discardableResult mutating func saveExpense() -> Bool {
        guard let expense = draft.preparedExpense(for: trip, currentUserID: trip.creatorID) else { return false }
        trip.expenses.append(expense)
        draft = ExpenseDraft(trip: trip, currentUserID: trip.creatorID, startWithFullSplit: true)
        return true
    }

    mutating func confirmPracticePayment(_ settlement: Settlement) {
        let key = "\(settlement.from.id.uuidString)->\(settlement.to.id.uuidString)"
        trip.settlementRecords[key, default: []].append(
            SettlementRecord(amount: remaining(settlement), method: .cash, note: "Practice only", status: .confirmed, date: Date())
        )
    }

    func remaining(_ settlement: Settlement) -> Double {
        let key = "\(settlement.from.id.uuidString)->\(settlement.to.id.uuidString)"
        let paid = (trip.settlementRecords[key] ?? []).filter { $0.status == .confirmed }.reduce(0) { $0 + $1.amount }
        return max(0, SplitEngine.roundToTwo(settlement.amount - paid))
    }
}

struct PracticeTripView: View {
    var onCreateRealTrip: (() -> Void)? = nil
    var onPracticeCompleted: (() -> Void)? = nil
    @Environment(\.dismiss) private var dismiss
    @State private var practice = PracticeTrip()
    @State private var saved = false
    @State private var hasConfirmedRepayment = false

    private var allRepaymentsConfirmed: Bool {
        let settlements = practice.trip.settlements()
        return !settlements.isEmpty && settlements.allSatisfy { practice.remaining($0) == 0 }
    }

    var body: some View {
        NavigationStack {
            ZStack {
                AppBackground()
                ScrollView {
                    VStack(alignment: .leading, spacing: Theme.Space.section) {
                        practiceHeaderCard
                        expenseStepCard
                        sharesStepCard
                        if !practice.trip.expenses.isEmpty {
                            balancesStepCard
                        }
                        if hasConfirmedRepayment || allRepaymentsConfirmed {
                            completionHandoffCard
                        }
                    }
                    .padding(.horizontal, Theme.contentInset)
                    .padding(.vertical, 16)
                    .padding(.bottom, 24)
                }
            }
            .navigationTitle("Practice trip")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Exit practice") { dismiss() } }
            }
            .accessibilityIdentifier("practice-trip")
        }
    }

    private var practiceHeaderCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Image(systemName: "sparkles.rectangle.stack.fill")
                    .font(.app(.title3, .semibold))
                    .foregroundStyle(Theme.accent)
                    .frame(width: 40, height: 40)
                    .background(Theme.accent.opacity(0.14), in: .circle)
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: practice.trip.name)
                        .font(.app(.headline, .bold))
                    Text("Sample data only. Changes stay in this practice trip and are discarded when you exit.")
                        .font(.app(.caption))
                        .foregroundStyle(.secondary)
                }
            }
            HStack(spacing: 8) {
                ForEach(practice.trip.members) { person in
                    HStack(spacing: 6) {
                        Circle()
                            .fill(person.color)
                            .frame(width: 10, height: 10)
                        Text(verbatim: person.name)
                            .font(.app(.caption, .semibold))
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(person.color.opacity(0.12), in: .capsule)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .homePanel(cornerRadius: Theme.cardRadius)
    }

    private var expenseStepCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("1. Add a shared expense")
                .font(.app(.headline))
                .accessibilityAddTraits(.isHeader)

            TextField("Expense name", text: $practice.draft.title)
                .font(.app(.body))
                .padding(.horizontal, 14)
                .padding(.vertical, 12)
                .fieldFill()

            if practice.draft.items.isEmpty {
                TextField("Amount in USD", text: $practice.draft.amountText)
                    .keyboardType(.decimalPad)
                    .font(.app(.body, .semibold))
                    .padding(.horizontal, 14)
                    .padding(.vertical, 12)
                    .fieldFill()
            }

            HStack {
                Text("Who paid?")
                    .font(.app(.subheadline, .medium))
                    .foregroundStyle(.secondary)
                Spacer()
                Picker("Who paid?", selection: $practice.draft.selectedPayerID) {
                    ForEach(practice.trip.members) { person in
                        Text(verbatim: person.name).tag(Optional(person.id))
                    }
                }
                .labelsHidden()
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 6)
            .fieldFill()

            Button {
                practice.useSampleReceipt()
                saved = false
            } label: {
                Label("Load sample receipt", systemImage: "doc.viewfinder")
                    .font(.app(.subheadline, .semibold))
                    .foregroundStyle(Theme.accent)
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .background(Theme.accent.opacity(0.12), in: .rect(cornerRadius: 12))
            }
            .buttonStyle(.plain)

            if !practice.draft.items.isEmpty {
                Text("Review the sample items. Choose who shares each one.")
                    .font(.app(.footnote))
                    .foregroundStyle(.secondary)

                ForEach(practice.draft.items.indices, id: \.self) { index in
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text(verbatim: practice.draft.items[index].name)
                                .font(.app(.subheadline, .semibold))
                            Spacer()
                            Text(verbatim: money(practice.draft.items[index].price, "USD"))
                                .font(.app(.subheadline, .bold))
                                .monospacedDigit()
                        }
                        HStack {
                            Text("Shared by")
                                .font(.app(.caption))
                                .foregroundStyle(.secondary)
                            Spacer()
                            Picker("Shared by", selection: Binding(
                                get: { practice.draft.items[index].soloPayerID },
                                set: { id in
                                    practice.draft.items[index].soloPayerID = id
                                    practice.draft.items[index].splitMethod = id == nil ? .equalAll : .noSplit
                                }
                            )) {
                                Text("Everyone").tag(Optional<Person.ID>.none)
                                ForEach(practice.trip.members) { person in
                                    Text(verbatim: person.name).tag(Optional(person.id))
                                }
                            }
                            .labelsHidden()
                        }
                    }
                    .padding(12)
                    .fieldFill()
                }

                HStack(spacing: 10) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Tax").font(.app(.caption, .semibold)).foregroundStyle(.secondary)
                        TextField("Tax", text: $practice.draft.taxText)
                            .keyboardType(.decimalPad)
                            .padding(.horizontal, 12).padding(.vertical, 10)
                            .fieldFill()
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Tip").font(.app(.caption, .semibold)).foregroundStyle(.secondary)
                        TextField("Tip", text: $practice.draft.tipText)
                            .keyboardType(.decimalPad)
                            .padding(.horizontal, 12).padding(.vertical, 10)
                            .fieldFill()
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .homePanel(cornerRadius: Theme.cardRadius)
    }

    private var sharesStepCard: some View {
        let shares = practice.draft.items.isEmpty
            ? practice.draft.result(for: practice.trip, currentUserID: practice.trip.creatorID).owed
            : practice.draft.allocatedShares(practice.trip, currentUserID: practice.trip.creatorID).shares
        return VStack(alignment: .leading, spacing: 12) {
            Text("2. Check each person's share")
                .font(.app(.headline))
                .accessibilityAddTraits(.isHeader)

            VStack(spacing: 8) {
                ForEach(practice.trip.members) { person in
                    HStack {
                        Circle().fill(person.color).frame(width: 10, height: 10)
                        Text(verbatim: person.name)
                            .font(.app(.subheadline, .medium))
                        Spacer()
                        Text(verbatim: money(shares[person.id] ?? 0, "USD"))
                            .font(.app(.subheadline, .bold))
                            .monospacedDigit()
                    }
                    .padding(.vertical, 4)
                }
            }

            Button {
                saved = practice.saveExpense()
            } label: {
                Text("Save practice expense")
            }
            .buttonStyle(AppActionStyle())
            .disabled(!practice.draft.canSave(practice.trip, currentUserID: practice.trip.creatorID))

            if saved {
                Label("Expense saved. See who owes whom below.", systemImage: "checkmark.circle.fill")
                    .font(.app(.footnote, .semibold))
                    .foregroundStyle(Theme.positive)
                    .accessibilityIdentifier("practice-expense-saved")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .homePanel(cornerRadius: Theme.cardRadius)
    }

    private var balancesStepCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("3. See balances and record a repayment")
                .font(.app(.headline))
                .accessibilityAddTraits(.isHeader)
            Text("These suggested payments are practice only. TripSplit records repayments made outside the app.")
                .font(.app(.footnote))
                .foregroundStyle(.secondary)

            ForEach(practice.trip.settlements()) { settlement in
                let remaining = practice.remaining(settlement)
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("\(settlement.from.name) owes \(settlement.to.name)")
                                .font(.app(.subheadline, .semibold))
                            Text(verbatim: money(remaining, "USD"))
                                .font(.app(.headline, .bold))
                                .foregroundStyle(remaining > 0 ? Theme.accent : Theme.positive)
                                .monospacedDigit()
                        }
                        Spacer()
                    }
                    if remaining > 0 {
                        Button {
                            practice.confirmPracticePayment(settlement)
                            if !hasConfirmedRepayment {
                                hasConfirmedRepayment = true
                                onPracticeCompleted?()
                            }
                        } label: {
                            Text("Confirm practice repayment")
                        }
                        .buttonStyle(AppActionStyle())
                    } else {
                        Label("Practice repayment confirmed", systemImage: "checkmark.seal.fill")
                            .font(.app(.subheadline, .semibold))
                            .foregroundStyle(Theme.positive)
                    }
                }
                .padding(12)
                .fieldFill()
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .homePanel(cornerRadius: Theme.cardRadius)
    }

    private var completionHandoffCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("You've got the hang of it!", systemImage: "checkmark.seal.fill")
                .font(.app(.headline, .bold))
                .foregroundStyle(Theme.positive)
            Text("Ready to plan and split expenses for a real trip with friends?")
                .font(.app(.subheadline))
                .foregroundStyle(.secondary)
            if let onCreateRealTrip {
                Button {
                    dismiss()
                    onCreateRealTrip()
                } label: {
                    Label("Create your first real trip", systemImage: "plus.circle.fill")
                }
                .buttonStyle(AppActionStyle())
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .homePanel(cornerRadius: Theme.cardRadius)
    }
}
