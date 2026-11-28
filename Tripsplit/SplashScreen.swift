import SwiftUI

/// Shows the TripSplit splash screen on launch, then transitions into the app.
struct RootView: View {
    @State private var isActive = false
    @State private var localization = LocalizationManager.shared
    @State private var themeManager = ThemeManager.shared
    @State private var fontManager = FontManager.shared
    @AppStorage("appearancePreference") private var appearance: AppearancePreference = .system
    @AppStorage("hasSeenWelcome") private var hasSeenWelcome = false
    /// Whether an account was already signed in when the app launched. The welcome
    /// flow is for people arriving at the app, not for a session that's already live —
    /// and the Keychain session survives reinstalls, where `hasSeenWelcome` doesn't.
    /// Loaded once here and handed to `ContentView` → `AuthStore` so Keychain IPC
    /// (`SecItemCopyMatching`) runs once at launch rather than twice.
    @State private var launchSession: AuthSession? = AuthSessionStore.load()
    private var isSignedInAtLaunch: Bool { launchSession != nil }
    /// Set when the welcome flow ends on "Get started" or "I already have an account",
    /// so `ContentView` opens the auth sheet in the matching mode.
    @State private var initialAuthMode: AuthView.Mode? = nil
    @State private var incomingLink = PendingInvitationStore().load().map { IncomingAppLink(url: $0) }

    /// Launch-argument overrides are launch state. SwiftUI re-creates `RootView` whenever
    /// state it observed changes — including the theme set just below — so re-applying
    /// them on every init snapped each theme, font and onboarding change straight back.
    private static var appliedLaunchOverrides = false

    init() {
        guard !Self.appliedLaunchOverrides else { return }
        Self.appliedLaunchOverrides = true
        DefaultCurrency.seedIfNeeded()

        let arguments = ProcessInfo.processInfo.arguments
        #if DEBUG
        if arguments.contains("-ui-test-clear-invitation") {
            PendingInvitationStore().delete()
            _incomingLink = State(initialValue: nil)
        }
        #endif
        let isUITest = arguments.contains("-ui-test-reset-onboarding")
            || arguments.contains("-ui-test-skip-onboarding")

        // Accessibility audits must be repeatable on a clean CI runner and on a
        // developer Simulator that may have unrelated personal appearance settings.
        if isUITest {
            let requestedAppearance = arguments.firstIndex(of: "-ui-test-appearance").flatMap { index in
                arguments.indices.contains(index + 1) ? AppearancePreference(rawValue: arguments[index + 1]) : nil
            } ?? .light
            UserDefaults.standard.set(requestedAppearance.rawValue, forKey: "appearancePreference")
            UserDefaults.standard.set(0.0, forKey: "navbarTransparency")
            let requestedTheme = arguments.firstIndex(of: "-ui-test-theme").flatMap { index in
                arguments.indices.contains(index + 1) ? AppTheme(rawValue: arguments[index + 1]) : nil
            } ?? .classic
            UserDefaults.standard.set(requestedTheme.rawValue, forKey: "appTheme")
            UserDefaults.standard.set(AppFontChoice.system.rawValue, forKey: "appFont")
            ThemeManager.shared.selection = requestedTheme
            FontManager.shared.selection = .system
        }

        if AppStoreDemoData.isEnabled {
            #if DEBUG
            let prefix = "tripsplit.onboarding.v1.\(AppStoreDemoData.userID.uuidString.lowercased())."
            if arguments.contains("-ui-test-reset-setup") {
                for key in UserDefaults.standard.dictionaryRepresentation().keys where key.hasPrefix(prefix) {
                    UserDefaults.standard.removeObject(forKey: key)
                }
            }
            if arguments.contains("-ui-test-returning-user") {
                UserDefaults.standard.set(Date().addingTimeInterval(-31 * 24 * 60 * 60), forKey: prefix + "lastActivity")
            }
            #endif
            UserDefaults.standard.set(true, forKey: "hasSeenWelcome")
        } else if arguments.contains("-ui-test-reset-onboarding") {
            UserDefaults.standard.removeObject(forKey: "hasSeenWelcome")
        } else if arguments.contains("-ui-test-skip-onboarding") {
            UserDefaults.standard.set(true, forKey: "hasSeenWelcome")
        }
        #if DEBUG
        if let index = arguments.firstIndex(of: "-ui-test-invite-url"), arguments.indices.contains(index + 1),
           let url = URL(string: arguments[index + 1]) {
            _incomingLink = State(initialValue: IncomingAppLink(url: url))
            UserDefaults.standard.set(true, forKey: "hasSeenWelcome")
        }
        #endif
    }

    var body: some View {
        ZStack {
            if hasSeenWelcome || isSignedInAtLaunch || incomingLink != nil {
                ContentView(
                    initialAuthMode: initialAuthMode,
                    incomingLink: incomingLink,
                    initialSession: launchSession
                )
            } else if isActive {
                WelcomeView { intent in
                    withAnimation(.easeInOut(duration: 0.35)) {
                        switch intent {
                        case .signUp: initialAuthMode = .signUp
                        case .signIn: initialAuthMode = .signIn
                        case .browse: initialAuthMode = nil
                        }
                        hasSeenWelcome = true
                    }
                }
                .transition(.opacity)
            }

            if !isActive {
                SplashScreen()
                    .transition(.opacity)
                    .zIndex(1)
            }
        }
        // In-app language selection: expose the manager and drive SwiftUI's locale so
        // every `Text` re-renders in the chosen language without an app restart. Reading
        // `localization.locale` here re-runs this body when the user picks a new language.
        // Tapping empty space anywhere in the app hides the keyboard.
        .onOpenURL { url in
            // Capture links even while the splash/welcome is visible. A new event
            // identity lets reopening the same invitation work after cancellation.
            incomingLink = IncomingAppLink(url: url)
            PendingInvitationStore().save(url)
            initialAuthMode = nil
            hasSeenWelcome = true
        }
        .background(KeyboardDismissInstaller())
        .environment(localization)
        .environment(\.locale, localization.locale)
        .preferredColorScheme(appearance.colorScheme)
        // Default font for text that doesn't set one explicitly, so the chosen
        // typeface reaches those labels too. Left nil for `.system` so the default
        // selection behaves exactly as it did before fonts became selectable.
        .environment(\.font, fontManager.selection == .independence ? .app(.body) : nil)
        // App-wide control tint follows the user's chosen theme (see `ThemeManager`).
        .tint(themeManager.selection.accent)
        .task {
            // Brief hold so the logo animation reads, then hand off to the app. Kept short —
            // every extra tenth of a second here is pure added launch latency.
            try? await Task.sleep(for: .seconds(0.45))
            withAnimation(.easeInOut(duration: 0.35)) {
                isActive = true
            }
        }
    }
}

/// The launch screen featuring the TripSplit logo.
struct SplashScreen: View {
    @State private var appeared = false

    var body: some View {
        ZStack {
            Color(.systemBackground)
                .ignoresSafeArea()

            VStack(spacing: 24) {
                Image("SplashLogo")
                    .resizable()
                    .scaledToFit()
                    .frame(width: 128, height: 128)
                    .clipShape(.rect(cornerRadius: 30, style: .continuous))
                    .shadow(color: Color(hex: 0x14213D).opacity(0.35), radius: 18, y: 8)
                    .scaleEffect(appeared ? 1 : 0.6)
                    .opacity(appeared ? 1 : 0)

                VStack(spacing: 6) {
                    Text("TripSplit")
                        .font(.app(size: 34, weight: .bold))
                        // The logo's own palette. Adaptive rather than fixed hex: the
                        // mark's light tones (cream, mango) wash out against a white
                        // background, so light mode runs the deeper half of the ramp.
                        .foregroundStyle(
                            LinearGradient(
                                colors: [Color(light: 0x14213D, dark: 0xFFF8EC),
                                         Color(light: 0xB86E00, dark: 0xFCA311)],
                                startPoint: .leading, endPoint: .trailing
                            )
                        )
                    Text("Discover trips. Split fairly.")
                        .font(.app(.subheadline))
                        .foregroundStyle(.secondary)
                }
                .opacity(appeared ? 1 : 0)
                .offset(y: appeared ? 0 : 12)
            }
        }
        .onAppear {
            withAnimation(.spring(response: 0.7, dampingFraction: 0.6)) {
                appeared = true
            }
        }
    }
}

#Preview {
    SplashScreen()
}
