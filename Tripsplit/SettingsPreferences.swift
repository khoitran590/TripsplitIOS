import SwiftUI

/// Advanced visual preferences live on one destination so the main Settings page
/// stays task-oriented. Every preview uses semantic foregrounds and caps dock
/// transparency at a level verified over map/photo content.
struct AppearanceSettingsView: View {
    @AppStorage("appearancePreference") private var appearance: AppearancePreference = .system
    @AppStorage("navbarTransparency") private var dockTransparency = 0.0
    @State private var themeManager = ThemeManager.shared
    @State private var fontManager = FontManager.shared
    @State private var showsFontPicker = false

    var body: some View {
        Form {
            Section("Color mode") {
                Picker("Appearance", selection: $appearance) {
                    ForEach(AppearancePreference.allCases) { option in
                        Label(option.label, systemImage: option.icon).tag(option)
                    }
                }
                .pickerStyle(.segmented)
            }

            Section("Theme") {
                ForEach(AppTheme.allCases) { theme in
                    Button {
                        withAnimation(.snappy) { themeManager.selection = theme }
                    } label: {
                        HStack(spacing: 12) {
                            Circle()
                                .fill(theme.accent)
                                .frame(width: 36, height: 36)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(verbatim: theme.label)
                                    .foregroundStyle(.primary)
                                if let detail = theme.detail {
                                    Text(detail)
                                        .font(.app(.caption))
                                        .foregroundStyle(Theme.textSecondary)
                                }
                            }
                            Spacer()
                            if themeManager.selection == theme {
                                Image(systemName: "checkmark.circle.fill")
                                    .foregroundStyle(Theme.accent)
                                    .accessibilityHidden(true)
                            }
                        }
                        .frame(minHeight: 44)
                        .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(themeManager.selection == theme ? .isSelected : [])
                }
            }

            Section {
                Button { showsFontPicker = true } label: {
                    HStack {
                        Label("Typeface", systemImage: "textformat")
                        Spacer()
                        Text(verbatim: fontManager.selection.label)
                            .foregroundStyle(Theme.textSecondary)
                        Image(systemName: "chevron.right")
                            .foregroundStyle(.tertiary)
                            .accessibilityHidden(true)
                    }
                    .foregroundStyle(.primary)
                    .frame(minHeight: 44)
                }
                .accessibilityLabel("Typeface")
                .accessibilityValue(Text(verbatim: fontManager.selection.label))
            } header: {
                Text("Text")
            } footer: {
                Text("Text follows the Dynamic Type size selected in iOS Settings.")
            }

            Section {
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Text("Dock background transparency")
                        Spacer()
                        Text("\(Int((dockTransparency * 100).rounded()))%")
                            .foregroundStyle(Theme.textSecondary)
                            .monospacedDigit()
                    }
                    Slider(value: $dockTransparency, in: 0...0.55, step: 0.05)
                        .accessibilityLabel("Dock background transparency")
                        .accessibilityValue("\(Int((dockTransparency * 100).rounded())) percent")
                }
                .padding(.vertical, 4)
            } header: {
                Text("Dock")
            } footer: {
                Text("Reduce Transparency and Increase Contrast automatically use a solid dock background.")
            }
        }
        .navigationTitle("Appearance")
        .navigationBarTitleDisplayMode(.inline)
        .sheet(isPresented: $showsFontPicker) { FontPickerView() }
    }
}

/// Pushed from Settings → Default payment method.
struct PaymentPreferencesView: View {
    @AppStorage("defaultPaymentMethod") private var defaultMethod = PaymentMethod.cash.rawValue

    var body: some View {
        List {
            Section {
                ForEach(PaymentMethod.allCases) { method in
                    Button { defaultMethod = method.rawValue } label: {
                        HStack {
                            Label(LocalizedStringKey(method.rawValue), systemImage: method.icon)
                            Spacer()
                            if defaultMethod == method.rawValue {
                                Image(systemName: "checkmark").foregroundStyle(Theme.accent)
                                    .accessibilityHidden(true)
                            }
                        }
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(defaultMethod == method.rawValue ? .isSelected : [])
                }
            } header: {
                Text("Default payment method")
            } footer: {
                Text("TripSplit records how a payment was made. It does not move money or connect to a payment account.")
            }
        }
        .navigationTitle("Payment method")
        .navigationBarTitleDisplayMode(.inline)
    }
}
/// Pushed from Settings → Profile visibility. The same switches as the profile editor's
/// "Shown on your shared profile" card, reachable where people look for privacy controls.
/// Changes save immediately; `profile_by_token` enforces them server-side.
struct ProfileVisibilitySettingsView: View {
    @Environment(TripStore.self) private var store

    var body: some View {
        List {
            Section {
                toggle("Bio and travel notes", \.bio)
                toggle("Home base, languages and travel style", \.details)
                toggle("Where I've been and favorite place", \.places)
                toggle("Badges", \.badges)
                toggle("Moments", \.moments)
                toggle("Bucket list", \.bucketList)
                toggle("Trips", \.trips)
                toggle("Birthday (month and day only)", \.birthday)
            } header: {
                Text("Shown on your shared profile")
            } footer: {
                Text("You always see everything on your own profile. These control what other people see when they open your link.")
            }
        }
        .tint(Theme.accent)
        .navigationTitle("Profile visibility")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func toggle(_ title: LocalizedStringKey,
                        _ keyPath: WritableKeyPath<ProfileVisibility, Bool>) -> some View {
        Toggle(title, isOn: Binding(
            get: { store.userProfile.visibility[keyPath: keyPath] },
            set: { value in store.updateVisibility { $0[keyPath: keyPath] = value } }
        ))
    }
}

/// Pushed from Settings → Login & security.
struct LoginSecurityView: View {
    @Environment(AuthStore.self) private var auth
    @State private var showChangeEmail = false
    @State private var showChangePassword = false

    var body: some View {
        List {
            Section {
                LabeledContent("Email") { Text(verbatim: auth.email ?? "") }
                Button("Change email") { showChangeEmail = true }
            } header: {
                Text("Sign-in email")
            }
            Section {
                Button("Change password") { showChangePassword = true }
            } header: {
                Text("Password")
            } footer: {
                Text("Signing out of TripSplit on this device also signs you out on your other devices.")
            }
        }
        .navigationTitle("Login & security")
        .navigationBarTitleDisplayMode(.inline)
        .sheet(isPresented: $showChangeEmail) { ChangeEmailView() }
        .sheet(isPresented: $showChangePassword) { ChangePasswordView() }
    }
}

/// Typeface chooser. Each row previews itself in its own font, and the sample card
/// shows the selection at the sizes the app actually uses, so the readability of a
/// choice is visible before it is applied.
struct FontPickerView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var fontManager = FontManager.shared

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(AppFontChoice.allCases) { choice in
                        Button {
                            withAnimation(.snappy) { fontManager.selection = choice }
                        } label: {
                            HStack(spacing: 14) {
                                VStack(alignment: .leading, spacing: 3) {
                                    // Typeface names are proper nouns — never localized.
                                    Text(verbatim: choice.label)
                                        .font(previewFont(choice, size: 17, weight: .semibold))
                                        .foregroundStyle(.primary)
                                    Text(choice.detail)
                                        .font(.app(.caption))
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                if choice == fontManager.selection {
                                    Image(systemName: "checkmark")
                                        .font(.app(.body, .semibold))
                                        .foregroundStyle(.tint)
                                        .accessibilityHidden(true)
                                }
                            }
                            .contentShape(.rect)
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(choice == fontManager.selection ? .isSelected : [])
                    }
                } header: {
                    Text("Font")
                } footer: {
                    Text("Applies across the app. Text still follows your device's Dynamic Type size, so larger text settings keep working.")
                }

                Section {
                    sample
                } header: {
                    Text("Preview")
                }
            }
            .navigationTitle("Change fonts")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
    }

    /// A miniature of the real UI: a title, a total, a row subtitle, and a caption —
    /// the four sizes that carry most of the app's text.
    private var sample: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(verbatim: "Tokyo Trip")
                .font(.app(.title2, .bold))
            Text(verbatim: "$1,284.50")
                .font(.app(.title3, .semibold))
                .foregroundStyle(Theme.accent)
            Text(verbatim: "Dinner at Ichiran — split 4 ways")
                .font(.app(.subheadline))
            Text(verbatim: "Paid by Alex · Jul 20")
                .font(.app(.caption))
                .foregroundStyle(.secondary)
        }
        .padding(.vertical, 6)
    }

    /// The font for a choice the user hasn't selected yet, so each row can render
    /// its own name in its own typeface.
    private func previewFont(_ choice: AppFontChoice, size: CGFloat, weight: Font.Weight) -> Font {
        guard let name = choice.previewFontName else {
            return .system(size: size, weight: weight)
        }
        return .custom(name, size: size)
    }
}
