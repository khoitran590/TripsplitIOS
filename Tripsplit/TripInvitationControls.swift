import SwiftUI

/// Presentation state is independent of the wording or language of a message.
enum ActionFeedback: Equatable {
    case success(String)
    case failure(String)

    var message: String {
        switch self {
        case .success(let message), .failure(let message): message
        }
    }

    var isSuccess: Bool {
        if case .success = self { return true }
        return false
    }
}

struct ActionFeedbackView: View {
    let feedback: ActionFeedback

    var body: some View {
        Label(feedback.message, systemImage: feedback.isSuccess ? "checkmark.circle" : "exclamationmark.circle")
            .font(Theme.Typography.metadata)
            .foregroundStyle(feedback.isSuccess ? Theme.positive : Theme.negative)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

@MainActor @Observable
final class TripInvitationState {
    var email = ""
    var manualMemberName = ""
    private(set) var link: URL?
    private(set) var feedback: ActionFeedback?
    private(set) var isBusy = false

    var canInvite: Bool {
        !email.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !isBusy
    }

    @discardableResult
    func invite(using send: (String) async throws -> Void) async -> Bool {
        guard canInvite else { return false }
        isBusy = true
        feedback = nil
        let submittedEmail = email.trimmingCharacters(in: .whitespacesAndNewlines)
        defer { isBusy = false }
        do {
            try await send(submittedEmail)
            email = ""
            feedback = .success(String(localized: "Invite sent! They'll sync with this trip as soon as they accept."))
            return true
        } catch {
            feedback = .failure((error as? AuthError)?.message ?? error.localizedDescription)
            return false
        }
    }

    @discardableResult
    func generateLink(using generate: () async throws -> URL) async -> Bool {
        guard !isBusy else { return false }
        isBusy = true
        feedback = nil
        defer { isBusy = false }
        do {
            link = try await generate()
            feedback = .success(String(localized: "Invitation link ready to share."))
            return true
        } catch {
            feedback = .failure((error as? AuthError)?.message ?? error.localizedDescription)
            return false
        }
    }

    func didCopyLink() {
        guard link != nil else { return }
        feedback = .success(String(localized: "Invitation link copied."))
    }
}

/// Used by trip details and itinerary tripmates. The parent retains disclosure state
/// and can refresh its pending-invitations list after a successful request.
struct TripInvitationControls: View {
    @Environment(TripStore.self) private var store
    let tripID: Trip.ID
    @Bindable var state: TripInvitationState
    var onChanged: () async -> Void = {}

    var body: some View {
        VStack(spacing: Theme.Space.content) {
            HStack(spacing: Theme.Space.compact) {
                TextField("Add name-only guest", text: $state.manualMemberName)
                    .font(Theme.Typography.secondary)
                    .padding(.horizontal, 14).padding(.vertical, 10)
                    .fieldFill()
                Button {
                    store.addManualMember(name: state.manualMemberName, to: tripID)
                    state.manualMemberName = ""
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 17, weight: .bold))
                        .foregroundStyle(Theme.onAccent)
                        .frame(width: 44, height: 44)
                }
                .buttonStyle(.plain)
                .actionFill(tint: Theme.accent, in: .circle)
                .disabled(state.manualMemberName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                .accessibilityLabel("Add manual member")
            }

            TextField("Invite by email", text: $state.email)
                .textInputAutocapitalization(.never)
                .keyboardType(.emailAddress)
                .autocorrectionDisabled()
                .font(Theme.Typography.secondary)
                .padding(.horizontal, 14).padding(.vertical, 10)
                .fieldFill()
                .disabled(state.isBusy)

            Button {
                Task {
                    if await state.invite(using: { email in
                        try await store.inviteMember(email: email, displayName: nil, to: tripID)
                    }) { await onChanged() }
                }
            } label: {
                Label("Invite Member", systemImage: "person.badge.plus")
            }
            .buttonStyle(AppActionStyle())
            .disabled(!state.canInvite)

           Divider()

            Button {
                Task {
                    if await state.generateLink(using: {
                        try await store.createInvitationLink(for: tripID)
                    }) { await onChanged() }
                }
            } label: {
                Label("Generate Invitation Link", systemImage: "link")
            }
            .buttonStyle(AppActionStyle())
            .disabled(state.isBusy)

            if state.isBusy { ProgressView().accessibilityLabel("Creating invitation") }

            if let link = state.link {
                HStack(spacing: Theme.Space.compact) {
                    Text(verbatim: link.absoluteString)
                        .font(Theme.Typography.metadata)
                        .foregroundStyle(Theme.textSecondary)
                        .lineLimit(1).truncationMode(.middle)
                    Button {
                        UIPasteboard.general.string = link.absoluteString
                        state.didCopyLink()
                    } label: {
                        Image(systemName: "doc.on.doc").frame(width: 44, height: 44)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Copy invitation link")
                    ShareLink(item: link) {
                        Image(systemName: "square.and.arrow.up").frame(width: 44, height: 44)
                    }
                    .accessibilityLabel("Share invitation link")
                }
                .padding(.horizontal, Theme.Space.content)
                .fieldFill()
            }

            if let feedback = state.feedback { ActionFeedbackView(feedback: feedback) }
        }
    }
}

/// Preview sheet shown before accepting or declining a trip invitation link.
/// When a brand-new account joins via invite, captures their display name inline
/// so tripmates immediately recognize them on the shared trip.
struct InvitationPreviewSheet: View {
    let preview: TripsRepository.InvitationPreview
    let needsDisplayName: Bool
    let isBusy: Bool
    var onJoin: (String?) -> Void
    var onDecline: () -> Void
    var onCancel: () -> Void

    @State private var displayName: String

    init(
        preview: TripsRepository.InvitationPreview,
        needsDisplayName: Bool,
        initialDisplayName: String = "",
        isBusy: Bool,
        onJoin: @escaping (String?) -> Void,
        onDecline: @escaping () -> Void,
        onCancel: @escaping () -> Void
    ) {
        self.preview = preview
        self.needsDisplayName = needsDisplayName
        self.isBusy = isBusy
        self.onJoin = onJoin
        self.onDecline = onDecline
        self.onCancel = onCancel
        _displayName = State(initialValue: initialDisplayName)
    }

    private var trimmedName: String {
        displayName.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var body: some View {
        NavigationStack {
            ZStack {
                AppBackground()
                ScrollView {
                    VStack(spacing: 20) {
                        ZStack {
                            Circle()
                                .fill(Theme.accent.opacity(0.14))
                                .frame(width: 72, height: 72)
                            Image(systemName: "person.2.badge.plus.fill")
                                .font(.app(.title, .semibold))
                                .foregroundStyle(Theme.accent)
                                .accessibilityHidden(true)
                        }
                        .padding(.top, 8)

                        VStack(spacing: 8) {
                            Text("Join \(preview.tripName)?")
                                .font(.app(.title2, .bold))
                                .multilineTextAlignment(.center)
                            Text("Invited by \(preview.inviterName). This invitation expires \(preview.expiresAt.formatted(.relative(presentation: .named))).")
                                .font(.app(.subheadline))
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.center)
                        }

                        if needsDisplayName {
                            VStack(alignment: .leading, spacing: 8) {
                                Text("How should tripmates see you?")
                                    .font(.app(.subheadline, .semibold))
                                TextField("Your name", text: $displayName)
                                    .textContentType(.name)
                                    .font(.app(.body))
                                    .padding(.horizontal, 14)
                                    .padding(.vertical, 12)
                                    .fieldFill()
                                Text("You can add a photo or change this anytime in Profile.")
                                    .font(.app(.caption))
                                    .foregroundStyle(.secondary)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(16)
                            .homePanel(cornerRadius: Theme.cardRadius)
                        }

                        VStack(spacing: 10) {
                            Button {
                                onJoin(trimmedName.isEmpty ? nil : trimmedName)
                            } label: {
                                HStack(spacing: 8) {
                                    if isBusy { ProgressView().tint(Theme.onAccent) }
                                    Text("Join Trip")
                                }
                            }
                            .buttonStyle(AppActionStyle())
                            .disabled(isBusy)

                            Button(role: .destructive) {
                                onDecline()
                            } label: {
                                Text("Decline Invitation")
                                    .font(.app(.subheadline, .semibold))
                                    .frame(maxWidth: .infinity, minHeight: 44)
                            }
                            .disabled(isBusy)
                        }
                    }
                    .padding(24)
                }
            }
            .navigationTitle("Trip invitation")
            .navigationBarTitleDisplayMode(.inline)
            .interactiveDismissDisabled(isBusy)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", action: onCancel)
                        .disabled(isBusy)
                }
            }
        }
    }
}

/// Allows users who installed the app before tapping an invite link to paste
/// their invitation URL directly and enter the standard join flow.
struct JoinByLinkSheet: View {
    var onValidURL: (URL) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var rawLink = ""
    @State private var errorMessage: String?

    private var parsedURL: URL? {
        let trimmed = rawLink.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed), PendingInvitationStore.accepts(url) else { return nil }
        return url
    }

    var body: some View {
        NavigationStack {
            ZStack {
                AppBackground()
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        Text("Paste a TripSplit invite link from a friend to preview and join their trip.")
                            .font(.app(.subheadline))
                            .foregroundStyle(.secondary)

                        HStack(spacing: 8) {
                            TextField("tripsplit://invite?token=…", text: $rawLink)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                                .keyboardType(.URL)
                                .font(.app(.body))
                                .padding(.horizontal, 14)
                                .padding(.vertical, 12)
                                .fieldFill()

                            Button {
                                if let pasted = UIPasteboard.general.string {
                                    rawLink = pasted.trimmingCharacters(in: .whitespacesAndNewlines)
                                    errorMessage = nil
                                }
                            } label: {
                                Label("Paste", systemImage: "doc.on.clipboard")
                                    .font(.app(.subheadline, .semibold))
                                    .padding(.horizontal, 12)
                                    .frame(minHeight: 44)
                            }
                            .buttonStyle(.bordered)
                        }

                        if let errorMessage {
                            Text(verbatim: errorMessage)
                                .font(.app(.footnote))
                                .foregroundStyle(Theme.negative)
                        }

                        Button {
                            if let url = parsedURL {
                                dismiss()
                                onValidURL(url)
                            } else {
                                errorMessage = String(localized: "That doesn't look like a valid TripSplit invitation link.")
                            }
                        } label: {
                            Text("Continue")
                        }
                        .buttonStyle(AppActionStyle())
                        .disabled(rawLink.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                    .padding(24)
                }
            }
            .navigationTitle("Join with a link")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
        }
    }
}
